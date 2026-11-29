--[[==========================================================================
  MWLM Worker · 权重分片广播器（迷你世界 UGC 3.0 组件）
  --------------------------------------------------------------------------
  职责：把 MWLM1 权重切成 ≤MAXCHUNK 的分片，按路由广播给 core；
        core 收齐后自动 ready。不再用二维表（2000 行 / 500KB 导入上限）。
  协议（一条预设广播 ID，路由字符串区分，载荷只有一个字符串参数）：
        "MWLM/CH|序号|总数|字节数"            ← 通道声明
        "MWLM/HDR|<28字节头部原文>"          ← 头部
        "MWLM/VOC|<由内联 JSON 的 key|>     ← 词表分片
        "MWLM/PKG|<序号>|<分片原文>"         ← 权重分片
        "MWLM/EOT|<总数>"                    ← 结束标志
  包头："MW=" .. seq .. "|" .. data .. "|E"   （纯 ASCII，可直接进广播）
  说明：迷你世界 broadcast 参数支持 table，但为了跨版本稳妥与可日志化，
        统一走单字符串 + ASCII 安全编码（base85）。
==========================================================================]]
local Script = {}

Script.propertys = {
    busId = { type = Mini.String, default = "", displayName = "广播消息ID",
              tips = "触发器里新建一条广播消息，把 ID 填这里（与 core 共用同一条）" },
    autoPush = { type = Mini.Bool, default = true, displayName = "启动即推送" },
    chunkKB = { type = Mini.Number, default = 32, displayName = "分片大小(KB)" },
    gapMs = { type = Mini.Number, default = 120, displayName = "分片间隔(毫秒)",
              tips = "太快会挤爆引擎消息队列，建议 100~200" },
    debug = { type = Mini.Bool, default = false, displayName = "调试日志" },
}

-- ===== MW_BEGIN =====
local MW = (_G.__MWLM or {})
_G.__MWLM = MW

local Script2 = {}
local sb, schar = string.byte, string.char
MW.sb2, MW.schar = sb, schar

-- base85（只用 33..117，落在 KV/广播安全区间）
MW.B85 = "!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstu"
MW.B85IDX = {}
for i = 1, #MW.B85 do MW.B85IDX[sb(MW.B85, i)] = i - 1 end

function MW.b85enc(s)
    local out, n = {}, #s
    local i = 1
    while i <= n do
        local b1, b2, b3, b4 = sb(s, i, i + 3)
        b1 = b1 or 0; b2 = b2 or 0; b3 = b3 or 0; b4 = b4 or 0
        local v = b1 * 16777216 + b2 * 65536 + b3 * 256 + b4
        local c5 = v % 85; v = math.floor(v / 85)
        local c4 = v % 85; v = math.floor(v / 85)
        local c3 = v % 85; v = math.floor(v / 85)
        local c2 = v % 85; v = math.floor(v / 85)
        local c1 = v % 85
        local r1 = string.sub(MW.B85, c1 + 1, c1 + 1)
        local r2 = string.sub(MW.B85, c2 + 1, c2 + 1)
        local r3 = string.sub(MW.B85, c3 + 1, c3 + 1)
        local r4 = string.sub(MW.B85, c4 + 1, c4 + 1)
        local r5 = string.sub(MW.B85, c5 + 1, c5 + 1)
        out[#out + 1] = r1 .. r2 .. r3 .. r4 .. r5
        i = i + 4
    end
    return table.concat(out), n
end

-- 解 base85：返回原文（按原字节数截断，末组补零不截断隐患）
function MW.b85dec(s, origLen)
    local out = {}
    local n = #s
    local i = 1
    while i <= n do
        local d1 = MW.B85IDX[sb(s, i)] or 0
        local d2 = MW.B85IDX[sb(s, i + 1)] or 0
        local d3 = MW.B85IDX[sb(s, i + 2)] or 0
        local d4 = MW.B85IDX[sb(s, i + 3)] or 0
        local d5 = MW.B85IDX[sb(s, i + 4)] or 0
        local v = d1
        v = v * 85 + d2; v = v * 85 + d3; v = v * 85 + d4; v = v * 85 + d5
        local b1 = math.floor(v / 16777216) % 256
        local b2 = math.floor(v / 65536) % 256
        local b3 = math.floor(v / 256) % 256
        local b4 = v % 256
        out[#out + 1] = schar(b1, b2, b3, b4)
        i = i + 5
    end
    local r = table.concat(out)
    if origLen and origLen < #r then r = string.sub(r, 1, origLen) end
    return r
end

-- 信封：MW=<seq>|<body>|E   （纯 ASCII，不含 | 冲突则丢弃）
function MW.packBody(seq, body)
    return "MW=" .. tostring(seq) .. "|" .. body .. "|E"
end

function MW.unpackBody(env)
    if type(env) ~= "string" or #env < 5 then return nil end
    if string.sub(env, 1, 3) ~= "MW=" then return nil end
    local body = string.sub(env, 4, #env)
    if string.sub(body, -2) ~= "|E" then return nil end
    body = string.sub(body, 1, #body - 2)
    local p = string.find(body, "|", 1, true)
    if not p then return nil end
    local seq = tonumber(string.sub(body, 1, p - 1))
    return seq, string.sub(body, p + 1)
end
-- ===== 组件主体 =====
local MWD = MW          -- 别名，避免顶层 local 过多

MWD.state = { seq = 0, total = 0, sent = 0, src = nil, timer = nil }

function MWD.log(...) if MWD.debugOn then print("[MWLM-W]", ...) end end

-- 把整包权重切成 body 列表（路由 + 分片）
function MWD.buildPackets(blob, vocabText, chunk)
    local hdr = string.sub(blob, 1, 28)
    local pk = {}
    pk[#pk + 1] = "MWLM/CH|" .. #blob .. "|" .. #vocabText
    local eh = MWD.b85enc(hdr)
    pk[#pk + 1] = "MWLM/HDR|" .. eh
    -- 词表分片（base85，按 chunk 切）
    local vb, vlen = MWD.b85enc(vocabText)
    local vs = 1
    while vs <= #vb do
        local ve = vs + chunk - 1
        if ve > #vb then ve = #vb end
        pk[#pk + 1] = "MWLM/VOC|" .. string.sub(vb, vs, ve)
        vs = ve + 1
    end
    -- 权重分片：按原始字节切，再各自编码（保证 origLen 精确）
    local pos = 1
    local total = #blob
    local idx = 0
    while pos <= total do
        local stop = pos + chunk - 1
        if stop > total then stop = total end
        local raw = string.sub(blob, pos, stop)
        local enc = MWD.b85enc(raw)
        idx = idx + 1
        pk[#pk + 1] = "MWLM/PKG|" .. idx .. "|" .. #raw .. "|" .. enc
        pos = stop + 1
    end
    pk[#pk + 1] = "MWLM/EOT|" .. idx
    return pk, idx
end

function MWD.pushAll(self, blob, vocabText)
    local chunk = math.floor((self.chunkKB or 32) * 1024)
    if chunk < 4096 then chunk = 4096 end
    local pk, np = MWD.buildPackets(blob, vocabText, chunk)
    MWD.state.total = #pk
    MWD.state.sent = 0
    MWD.log("分片总数", #pk, "权重分片", np)
    local i = 0
    -- 用引擎自带 DoPeriodicTask 限速，避免挤爆消息队列
    local gap = (self.gapMs or 120) / 1000
    -- 一次任务发一片，发完自动停
    MWD.state.timer = self:DoPeriodicTask(function()
        i = i + 1
        if i > #pk then
            MWD.log("推送完成", i - 1)
            if MWD.state.timer then MWD.state.timer:Stop() end
            return
        end
        self:PushCustomEvent(self.busId, MWD.packBody(i, pk[i]))
        MWD.state.sent = i
    end, gap)
    return #pk
end

-- ===== MW_END =====

return Script
