--[[==========================================================================
  MWLM Core · 迷你世界 UGC 3.0 纯 Lua 小参数语言模型推理核
  --------------------------------------------------------------------------
  模型：MiniYuanYuan LMP4（BiCrossGateFFN + GQA + RoPE + tied embedding）
        12 层 / d=384 / 12Q-2KV / hd=32 / FFN 每 2 层共享 / i=1152 / vocab 8302
  权重：MWLM1 int8 per-row 量化，由 worker 脚本经广播分片灌入
  设计：小参数引擎 + 通顺回答（FIN 收尾决策器）+ 工具调用（TR 工具路由）
  --------------------------------------------------------------------------
  铁律（来自仓库知识库踩坑记录）：
   ① propertys 必须留顶层        ② 主 chunk 顶层 local ≤ 200
   ③ 广播回调签名 (cmp, eventId, p1, ...)，载荷在第 3 参
   ④ 零 repack：列块在外、行在内  ⑤ 只用 DoPeriodicTask，不自造泵
   ⑥ 收尾判定单一入口，流式/终稿/缓存同源
==========================================================================]]
local Script = {}

-- ===== 属性（顶层，禁止搬进 OnStart）=====
Script.propertys = {
    userSay = { type = Mini.String, default = "", displayName = "要问的话",
                tips = "留空则从聊天框收玩家消息" },
    maxNew = { type = Mini.Number, default = 40, displayName = "最多生成 token",
               tips = "每个 token ≈ 1 个字或词，40 ≈ 一句话" },
    temperature = { type = Mini.Number, default = 0.85, displayName = "温度" },
    topK = { type = Mini.Number, default = 40, displayName = "Top-K" },
    autoReply = { type = Mini.Bool, default = true, displayName = "自动应答聊天" },
    enableTool = { type = Mini.Bool, default = true, displayName = "允许工具调用" },
    debug = { type = Mini.Bool, default = false, displayName = "调试日志" },
}

-- ===== MW_BEGIN =====
local MW = (_G.__MWLM or {})
_G.__MWLM = MW

MW.VER       = "1.0.0"
MW.cfg       = nil
MW.buf       = {}          -- 分片缓存：seq -> string
MW.recvBytes = 0
MW.needBytes = 0
MW.ready     = false
MW.chunks    = 0
MW.tokenizer = nil
MW.io        = {}          -- 权重视图（惰性解析）

-- ---------- 工具函数 ----------
local function log(...) if MW.debug then print("[MWLM]", ...) end end
MW.log = log

local sb, ssub = string.byte, string.sub
local MH_char = string.char
MW.sb, MW.ssub = sb, ssub

-- 读 f32（小端）
function MW.f32(s, off)
    local b1, b2, b3, b4 = sb(s, off + 1, off + 4)
    local sign = 1.0
    if b4 >= 128 then sign = -1.0; b4 = b4 - 128 end
    local exp = b4 * 2 + math.floor(b3 / 128)
    local mant = (b3 % 128) * 65536 + b2 * 256 + b1
    if exp == 0 then
        if mant == 0 then return 0.0 end
        return sign * mant * 2^-149
    elseif exp == 255 then
        return mant == 0 and sign * math.huge or 0/0
    end
    return sign * (1.0 + mant / 8388608.0) * 2^(exp - 127)
end

-- 读 u16 小端
function MW.u16(s, off)
    local a, b = sb(s, off + 1, off + 2)
    return a + b * 256
end

-- 解析头部
function MW.parseHeader(s)
    if ssub(s, 1, 5) ~= "MWLM1" then return nil, "magic" end
    local c = {}
    c.ver   = sb(s, 6)
    c.d     = MW.u16(s, 6)
    c.nL    = MW.u16(s, 8)
    c.nh    = sb(s, 11)
    c.nkv   = sb(s, 12)
    c.hd    = MW.u16(s, 12)
    c.i     = MW.u16(s, 14)
    c.V     = MW.u16(s, 16)
    c.mp    = MW.u16(s, 18)
    c.eps   = MW.f32(s, 20)
    c.theta = MW.f32(s, 24)
    return c
end

-- ---------- RoPE 预计算（半维 cos/sin）----------
function MW.buildRoPE(c)
    local half = math.floor(c.hd / 2)
    local cos, sin = {}, {}
    for t = 0, c.mp - 1 do
        cos[t] = {}; sin[t] = {}
        for k = 0, half - 1 do
            local inv = c.theta ^ (-(2 * k) / c.hd)
            local a = t * inv
            cos[t][k] = math.cos(a)
            sin[t][k] = math.sin(a)
        end
    end
    MW.COS, MW.SIN, MW.half = cos, sin, half
end


-- ---------- 极简 JSON 解析（只服务词表，不追求通用）----------
MW.json = {}
local function jerr(msg) error("JSON:" .. msg .. " @" .. tostring(MW.json._p), 0) end

function MW.json.decode(str)
    local pos = 1
    MW.json._p = 1
    local function skip()
        while true do
            local c = ssub(str, pos, pos)
            if c == " " or c == "\n" or c == "\r" or c == "\t" then pos = pos + 1
            elseif c == "" then break else break end
        end
    end
    local parseValue
    local function parseString()
        pos = pos + 1   -- 跳过 "
        local buf = {}
        while true do
            local c = ssub(str, pos, pos)
            if c == "" then jerr("unterminated") end
            if c == '"' then pos = pos + 1; break end
            if c == "\\" then
                local e = ssub(str, pos + 1, pos + 1)
                if e == "n" then buf[#buf+1] = "\n"; pos = pos + 2
                elseif e == "t" then buf[#buf+1] = "\t"; pos = pos + 2
                elseif e == "r" then buf[#buf+1] = "\r"; pos = pos + 2
                elseif e == "b" then buf[#buf+1] = "\b"; pos = pos + 2
                elseif e == "f" then buf[#buf+1] = "\f"; pos = pos + 2
                elseif e == '"' then buf[#buf+1] = '"'; pos = pos + 2
                elseif e == "\\" then buf[#buf+1] = "\\"; pos = pos + 2
                elseif e == "/" then buf[#buf+1] = "/"; pos = pos + 2
                elseif e == "u" then
                    local hex = ssub(str, pos + 2, pos + 5)
                    local cp = tonumber(hex, 16) or 0
                    pos = pos + 6
                    if cp >= 0xD800 and cp <= 0xDBFF then
                        -- 代理对
                        local lo = tonumber(ssub(str, pos + 2, pos + 5), 16) or 0
                        pos = pos + 6
                        cp = 0x10000 + (cp - 0xD800) * 1024 + (lo - 0xDC00)
                    end
                    local function utf8(c)
                        if c < 0x80 then return MH_char(c)
                        elseif c < 0x800 then
                            return MH_char(0xC0 + math.floor(c/64), 0x80 + c%64)
                        elseif c < 0x10000 then
                            return MH_char(0xE0 + math.floor(c/4096),
                                           0x80 + math.floor(c/64)%64, 0x80 + c%64)
                        end
                        return MH_char(0xF0 + math.floor(c/262144), 0x80 + math.floor(c/4096)%64,
                                       0x80 + math.floor(c/64)%64, 0x80 + c%64)
                    end
                    buf[#buf+1] = utf8(cp)
                else buf[#buf+1] = e; pos = pos + 2 end
            else
                buf[#buf+1] = c; pos = pos + 1
            end
        end
        return table.concat(buf)
    end

    parseValue = function()
        skip()
        local c = ssub(str, pos, pos)
        if c == "{" then
            pos = pos + 1
            local t = {}
            skip()
            if ssub(str, pos, pos) == "}" then pos = pos + 1; return t end
            while true do
                skip()
                local k = parseString()
                skip()
                if ssub(str, pos, pos) ~= ":" then jerr("colon") end
                pos = pos + 1
                t[k] = parseValue()
                skip()
                local d = ssub(str, pos, pos)
                if d == "," then pos = pos + 1
                elseif d == "}" then pos = pos + 1; break
                else jerr("obj end") end
            end
            return t
        elseif c == "[" then
            pos = pos + 1
            local t = {}
            skip()
            if ssub(str, pos, pos) == "]" then pos = pos + 1; return t end
            while true do
                t[#t+1] = parseValue()
                skip()
                local d = ssub(str, pos, pos)
                if d == "," then pos = pos + 1
                elseif d == "]" then pos = pos + 1; break
                else jerr("arr end") end
            end
            return t
        elseif c == '"' then
            return parseString()
        elseif c == "t" then
            if ssub(str, pos, pos+3) == "true" then pos = pos + 4; return true end
            jerr("true")
        elseif c == "f" then
            if ssub(str, pos, pos+4) == "false" then pos = pos + 5; return false end
            jerr("false")
        elseif c == "n" then
            if ssub(str, pos, pos+3) == "null" then pos = pos + 4; return nil end
            jerr("null")
        else
            local num = string.match(str, "^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
            if not num or num == "" then jerr("num") end
            pos = pos + #num
            return tonumber(num)
        end
    end
    local v = parseValue()
    return v
end

-- ---------- 分词器 ----------
function MW.buildTokenizer(vocabJson)
    local ok, v = pcall(function() return MW.json.decode(vocabJson) end)
    if not ok or not v or not v.tokens then return nil, "vocab json" end
    local tk = { tokens = v.tokens, sp = v.specials or {} }
    tk.stoi = {}
    local maxlen = 1
    for idx, t in ipairs(tk.tokens) do
        local i = idx - 1
        tk.stoi[t] = i
        if not tk.sp[t] and #t > maxlen then maxlen = #t end
    end
    tk.maxlen = maxlen
    tk.unk = tk.stoi["<unk>"]; tk.eos = tk.stoi["<eos>"]
    tk.pad = tk.stoi["<pad>"]; tk.bos = tk.stoi["<bos>"]
    tk.sep = tk.stoi["<sep>"]; tk.user = tk.stoi["<user>"]
    tk.assistant = tk.stoi["<assistant>"]
    tk.space = tk.stoi["<space>"]; tk.nl = tk.stoi["<newline>"]
    -- special 前缀表（按长度降序）
    local sps = {}
    for t in pairs(tk.sp) do sps[#sps + 1] = t end
    table.sort(sps, function(a, b) return #a > #b end)
    tk.sps = sps
    tk.ws = { [" "] = tk.space, ["\n"] = tk.nl, ["\t"] = tk.space }

    local function encSpan(s)
        local ids, i, n = {}, 1, #s
        while i <= n do
            local c = ssub(s, i, i)
            local w = tk.ws[c]
            if w then ids[#ids + 1] = w; i = i + 1
            else
                local hit = nil
                local lim = maxlen
                if n - i + 1 < lim then lim = n - i + 1 end
                for L = lim, 1, -1 do
                    local j = tk.stoi[ssub(s, i, i + L - 1)]
                    if j then hit = j; ids[#ids + 1] = j; i = i + L; break end
                end
                if not hit then ids[#ids + 1] = tk.unk; i = i + 1 end
            end
        end
        return ids
    end

    function tk.encode(text)
        local ids, pos = {}, 1
        local i, n = 1, #text
        while i <= n do
            local hitLen, hitTok = 0, nil
            for _, p in ipairs(tk.sps) do
                if ssub(text, i, i + #p - 1) == p then hitLen, hitTok = #p, p; break end
            end
            if hitLen > 0 then
                if i > pos then
                    local sub = encSpan(ssub(text, pos, i - 1))
                    for _, x in ipairs(sub) do ids[#ids + 1] = x end
                end
                ids[#ids + 1] = tk.stoi[hitTok]
                i = i + hitLen; pos = i
            else i = i + 1 end
        end
        if pos <= n then
            local sub = encSpan(ssub(text, pos, n))
            for _, x in ipairs(sub) do ids[#ids + 1] = x end
        end
        return ids
    end

    function tk.decode(ids, skipSpecial)
        local out = {}
        for _, i in ipairs(ids) do
            local t = tk.tokens[i + 1]
            if t then
                if not (skipSpecial and tk.sp[t]) then out[#out + 1] = t end
            end
        end
        return table.concat(out)
    end
    return tk
end

-- ---------- 权重偏移表（仅凭 cfg 推算，与导出一致）----------
function MW.buildIndex(c)
    local m = {}
    local off = 28
    local function q(name, r, cl)
        m[name] = { so = off, wo = off + 4 * r, r = r, cl = cl, k = 1 }
        off = off + 4 * r + r * cl
    end
    local function f(name, r, cl)
        m[name] = { so = -1, wo = off, r = r, cl = cl, k = 0 }
        off = off + 4 * r * cl
    end
    q('embed', c.V, c.d); f('fnorm', 1, c.d)
    for L = 0, c.nL - 1 do
        f('L'..L..'.an', 1, c.d); q('L'..L..'.wq', c.nh * c.hd, c.d)
        q('L'..L..'.wk', c.nkv * c.hd, c.d); q('L'..L..'.wv', c.nkv * c.hd, c.d)
        q('L'..L..'.wo', c.d, c.nh * c.hd)
        f('L'..L..'.qnorm', 1, c.hd); f('L'..L..'.knorm', 1, c.hd); f('L'..L..'.fn', 1, c.d)
    end
    local share = c.share or 2
    local ng = math.ceil(c.nL / share)
    for g = 0, ng - 1 do
        q('G'..g..'.q', 2 * c.d, c.d); q('G'..g..'.gate', c.i, 2 * c.d)
        q('G'..g..'.up', c.i, c.d); q('G'..g..'.down', c.d, c.i)
    end
    MW.idx, MW.totalBytes = m, off
    return m
end

-- ---------- matvec：列块在外、行在内，零 repack ----------
local BLK = 32
function MW.matvec(W, e, x, out)
    local s, off, rows, cols = W, e.wo, e.r, e.cl
    local sc = e.so
    -- 每行独立 scale：先算未缩放内积再乘 scale，避免每元素查表
    for i = 1, rows do out[i] = 0.0 end
    local jb = 0
    while jb < cols do
        local lim = jb + BLK
        if lim > cols then lim = cols end
        local x0,x1,x2,x3,x4,x5,x6,x7   = x[jb+1],x[jb+2],x[jb+3],x[jb+4],x[jb+5],x[jb+6],x[jb+7],x[jb+8]
        local x8,x9,x10,x11,x12,x13,x14,x15 = x[jb+9],x[jb+10],x[jb+11],x[jb+12],x[jb+13],x[jb+14],x[jb+15],x[jb+16]
        local x16,x17,x18,x19,x20,x21,x22,x23 = x[jb+17],x[jb+18],x[jb+19],x[jb+20],x[jb+21],x[jb+22],x[jb+23],x[jb+24]
        local x24,x25,x26,x27,x28,x29,x30,x31 = x[jb+25],x[jb+26],x[jb+27],x[jb+28],x[jb+29],x[jb+30],x[jb+31],x[jb+32]
        for i = 0, rows - 1 do
            local p = off + i * cols + jb
            local b0,b1,b2,b3,b4,b5,b6,b7 = sb(s, p+1, p+8)
            local b8,b9,b10,b11,b12,b13,b14,b15 = sb(s, p+9, p+16)
            local b16,b17,b18,b19,b20,b21,b22,b23 = sb(s, p+17, p+24)
            local b24,b25,b26,b27,b28,b29,b30,b31 = sb(s, p+25, p+32)
            out[i+1] = out[i+1]
              + (b0*x0+b1*x1+b2*x2+b3*x3+b4*x4+b5*x5+b6*x6+b7*x7)
              + (b8*x8+b9*x9+b10*x10+b11*x11+b12*x12+b13*x13+b14*x14+b15*x15)
              + (b16*x16+b17*x17+b18*x18+b19*x19+b20*x20+b21*x21+b22*x22+b23*x23)
              + (b24*x24+b25*x25+b26*x26+b27*x27+b28*x28+b29*x29+b30*x30+b31*x31)
        end
        jb = jb + BLK
    end
    local cxs = 128.0 * MW.sum(x, cols)
    for i = 1, rows do
        out[i] = (out[i] - cxs) * MW.f32(s, sc + (i-1) * 4)
    end
    return out
end

function MW.sum(x, n)
    local t = 0.0
    for i = 1, n do t = t + x[i] end
    return t
end

-- 读 f32 段（仅 norm，未量化）
function MW.readVec(s, e, out)
    local n = e.r * e.cl
    for i = 1, n do out[i] = MW.f32(s, e.wo + (i-1) * 4) end
    return out
end

-- 读 int8 量化段的一行（0-based 行号），带 scale 反量化
function MW.readRow(s, e, row, out, ncol)
    local cols = ncol or e.cl
    local base = e.wo + row * e.cl
    local sc = MW.f32(s, e.so + row * 4)
    for j = 1, cols do
        out[j] = (sb(s, base + j) - 128) * sc
    end
    return out
end

-- RMSNorm（原地写 out）
function MW.rmsnorm(x, w, d, eps, out)
    local ss = 0.0
    for i = 1, d do ss = ss + x[i] * x[i] end
    local r = 1.0 / math.sqrt(ss / d + eps)
    for i = 1, d do out[i] = x[i] * r * w[i] end
    return out
end

function MW.silu(v) return v / (1.0 + math.exp(-v)) end
function MW.gelu(v)
    return 0.5 * v * (1.0 + math.tanh(0.7978845608028654 * (v + 0.044715 * v * v * v)))
end

-- 位置编码（就地旋转 head 向量）
function MW.rope(vec, base, hd, t)
    local half = math.floor(hd / 2)
    local cos, sin = MW.COS[t], MW.SIN[t]
    for k = 0, half - 1 do
        local a, b = vec[base + k + 1], vec[base + half + k + 1]
        local c, sn = cos[k], sin[k]
        vec[base + k + 1]      = a * c - b * sn
        vec[base + half + k + 1] = b * c + a * sn
    end
end



-- ---------- base85（与 worker 同一套，core 独立可用）----------
MW.B85 = "!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstu"
MW.B85IDX = {}
for i = 1, #MW.B85 do MW.B85IDX[sb(MW.B85, i)] = i - 1 end

function MW.b85dec(s, origLen)
    local out, n, i = {}, #s, 1
    while i <= n do
        local d1 = MW.B85IDX[sb(s, i)] or 0
        local d2 = MW.B85IDX[sb(s, i+1)] or 0
        local d3 = MW.B85IDX[sb(s, i+2)] or 0
        local d4 = MW.B85IDX[sb(s, i+3)] or 0
        local d5 = MW.B85IDX[sb(s, i+4)] or 0
        local v = d1
        v = v*85 + d2; v = v*85 + d3; v = v*85 + d4; v = v*85 + d5
        out[#out+1] = MH_char(math.floor(v/16777216)%256, math.floor(v/65536)%256,
                              math.floor(v/256)%256, v%256)
        i = i + 5
    end
    local r = table.concat(out)
    if origLen and origLen < #r then r = ssub(r, 1, origLen) end
    return r
end

function MW.packBody(seq, body)
    return "MW=" .. tostring(seq) .. "|" .. body .. "|E"
end

function MW.unpackBody(env)
    if type(env) ~= "string" or #env < 5 then return nil end
    if ssub(env, 1, 3) ~= "MW=" then return nil end
    local body = ssub(env, 4, #env)
    if ssub(body, -2) ~= "|E" then return nil end
    body = ssub(body, 1, #body - 2)
    local p = string.find(body, "|", 1, true)
    if not p then return nil end
    return tonumber(ssub(body, 1, p-1)), ssub(body, p+1)
end

-- ---------- 收片 ----------
function MW.onPacket(body)
    local p = string.find(body, "|", 1, true)
    if not p then return end
    local kind = string.sub(body, 1, p - 1)
    local rest = string.sub(body, p + 1)
    if kind == "MWLM/CH" then
        local s1, s2 = string.match(rest, "^(%d+)|(%d+)$")
        if s1 then
            MW.needBytes = tonumber(s1); MW.needVQ = tonumber(s2)
            MW.buf = {}; MW.recvBytes = 0; MW.ready = false; MW.chunks = 0
            log("通道", MW.needBytes, "字节")
        end
    elseif kind == "MWLM/HDR" then
        local raw = MW.b85dec(rest)
        MW.hdr = raw
        MW.cfg = MW.parseHeader(raw)
        if MW.cfg then
            MW.cfg.share = 2
            MW.buildIndex(MW.cfg)
            MW.buildRoPE(MW.cfg)
        end
    elseif kind == "MWLM/VOC" then
        MW.vocParts = (MW.vocParts or "")
        MW.vocParts = MW.vocParts .. rest
    elseif kind == "MWLM/PKG" then
        local idx, nb, enc = string.match(rest, "^(%d+)|(%d+)|(.+)$")
        if idx then
            idx = tonumber(idx); nb = tonumber(nb)
            if not MW.buf[idx] then
                local raw = MW.b85dec(enc, nb)
                MW.buf[idx] = raw
                MW.recvBytes = MW.recvBytes + #raw
                MW.chunks = MW.chunks + 1
            end
        end
    elseif kind == "MWLM/EOT" then
        MW.finishRecv(tonumber(rest))
    end
end

function MW.finishRecv(total)
    if MW.ready then return true end
    local parts = {}
    for i = 1, (total or 0) do
        if not MW.buf[i] then log("缺片", i); return false end
        parts[#parts + 1] = MW.buf[i]
    end
    MW.blob = table.concat(parts)
    MW.buf = nil
    if #MW.blob ~= MW.needBytes then
        log("长度不符", #MW.blob, MW.needBytes); return false
    end
    -- 词表
    if MW.vocParts then
        local txt = MW.b85dec(MW.vocParts, MW.needVQ)
        MW.vocabText = txt
        local tk, err = MW.buildTokenizer(txt)
        if tk then MW.tokenizer = tk else log("词表失败", err) end
    end
    MW.ready = (MW.cfg ~= nil) and (MW.tokenizer ~= nil)
    log("收齐完成", #MW.blob, "词表", MW.ready and "OK" or "MISS")
    return MW.ready
end

-- ---------- 推理（带 KV 缓存）----------
function MW.newKV()
    local k, v = {}, {}
    for i = 1, (MW.cfg.nL or 12) do k[i] = {}; v[i] = {} end
    return { k = k, v = v, n = 0 }
end

function MW.forwardStep(ids, kv)
    local c = MW.cfg
    local d, nh, nkv, hd = c.d, c.nh, c.nkv, c.hd
    local rep = nh / nkv
    local n = #ids
    local pos = kv.n
    local h = {}
    for i = 1, n do
        local row = {}
        MW.readRow(MW.blob, MW.idx['embed'], ids[i], row)
        h[i] = row
    end
    for Lx = 0, c.nL - 1 do
        local p = 'L'..Lx..'.'
        local an, fnw, qn, kn = {}, {}, {}, {}
        MW.readVec(MW.blob, MW.idx[p..'an'], an)
        MW.readVec(MW.blob, MW.idx[p..'fn'], fnw)
        MW.readVec(MW.blob, MW.idx[p..'qnorm'], qn)
        MW.readVec(MW.blob, MW.idx[p..'knorm'], kn)
        local Q, KN, VN = {}, {}, {}
        for t = 1, n do
            local xn = {}
            MW.rmsnorm(h[t], an, d, c.eps, xn)
            Q[t] = {}; KN[t] = {}; VN[t] = {}
            MW.matvec(MW.blob, MW.idx[p..'wq'], xn, Q[t])
            MW.matvec(MW.blob, MW.idx[p..'wk'], xn, KN[t])
            MW.matvec(MW.blob, MW.idx[p..'wv'], xn, VN[t])
            for hh = 0, nh - 1 do
                local b, seg, o2 = hh * hd, {}, {}
                for j = 1, hd do seg[j] = Q[t][b+j] end
                MW.rmsnorm(seg, qn, hd, c.eps, o2)
                MW.rope(o2, 0, hd, pos + t - 1)
                for j = 1, hd do Q[t][b+j] = o2[j] end
            end
            for hh = 0, nkv - 1 do
                local b, seg, o2 = hh * hd, {}, {}
                for j = 1, hd do seg[j] = KN[t][b+j] end
                MW.rmsnorm(seg, kn, hd, c.eps, o2)
                MW.rope(o2, 0, hd, pos + t - 1)
                for j = 1, hd do KN[t][b+j] = o2[j] end
            end
        end
        local Kc, Vc = kv.k[Lx+1], kv.v[Lx+1]
        for t = 1, n do Kc[#Kc+1] = KN[t]; Vc[#Vc+1] = VN[t] end
        local kvlen = #Kc
        local qlen = kvlen - n      -- 允许访问的最大下标：causal
        for t = 1, n do
            local attn = {}
            for j = 1, nh * hd do attn[j] = 0 end
            local vmax = qlen + t
            for hh = 0, nh - 1 do
                local kh = math.floor(hh / rep)
                local scores, mx = {}, -1e30
                local qb = hh * hd
                local kb = kh * hd
                for s = 1, vmax do
                    local dot = 0
                    for j = 1, hd do dot = dot + Q[t][qb+j] * Kc[s][kb+j] end
                    dot = dot / 5.656854249492381   -- sqrt(32)
                    scores[s] = dot
                    if dot > mx then mx = dot end
                end
                local sum = 0
                for s = 1, vmax do
                    local e = math.exp(scores[s] - mx); scores[s] = e; sum = sum + e
                end
                local inv = 1.0 / sum
                for s = 1, vmax do
                    local w = scores[s] * inv
                    for j = 1, hd do
                        attn[qb+j] = attn[qb+j] + w * Vc[s][kb+j]
                    end
                end
            end
            local xo = {}
            MW.matvec(MW.blob, MW.idx[p..'wo'], attn, xo)
            for j = 1, d do h[t][j] = h[t][j] + xo[j] end
        end
        local g = math.floor(Lx / (c.share or 2))
        local gp = 'G'..g..'.'
        for t = 1, n do
            local xn = {}
            MW.rmsnorm(h[t], fnw, d, c.eps, xn)
            local qq = {}
            MW.matvec(MW.blob, MW.idx[gp..'q'], xn, qq)
            local bf = {}
            for j = 1, d do
                local v1 = qq[j] * xn[j]
                local v2 = qq[d+j] * xn[j]
                bf[j] = MW.gelu(v1)
                bf[d+j] = MW.silu(v2)
            end
            local gate, up = {}, {}
            MW.matvec(MW.blob, MW.idx[gp..'gate'], bf, gate)
            MW.matvec(MW.blob, MW.idx[gp..'up'], xn, up)
            for j = 1, c.i do gate[j] = gate[j] * up[j] end
            local dn = {}
            MW.matvec(MW.blob, MW.idx[gp..'down'], gate, dn)
            for j = 1, d do h[t][j] = h[t][j] + dn[j] end
        end
    end
    local fn = {}
    MW.readVec(MW.blob, MW.idx['fnorm'], fn)
    local hn = {}
    MW.rmsnorm(h[n], fn, c.d, c.eps, hn)
    local logits = {}
    MW.matvec(MW.blob, MW.idx['embed'], hn, logits)
    kv.n = pos + n
    return logits
end

-- ---------- 采样 ----------
function MW.sample(logits, temp, topk, rngstate)
    local n = #logits
    temp = temp or 0.85
    if temp < 0.01 then temp = 0.01 end
    local idx = {}
    for i = 1, n do idx[i] = i end
    -- 取 top-k（部分选择，k 小）
    local k = math.min(topk or 40, n)
    local cand = {}
    for i = 1, k do
        local best, bi = -1e30, 1
        for j = 1, n do
            local v = logits[j]
            if v and v > best and (not cand[j]) then best, bi = v, j end
        end
        cand[bi] = true
        local sc = best / temp
        idx[i] = { bi, sc }
    end
    local mx = -1e30
    for i = 1, k do if idx[i][2] > mx then mx = idx[i][2] end end
    local sum, probs = 0, {}
    for i = 1, k do
        local e = math.exp(idx[i][2] - mx)
        probs[i] = e; sum = sum + e
    end
    local r = math.random() * sum
    local acc = 0
    for i = 1, k do
        acc = acc + probs[i]
        if r <= acc then return idx[i][1] end
    end
    return idx[1][1]
end

-- ---------- FIN 收尾决策器（单一入口，流式/终稿/缓存同源）----------
MW.FIN = {}
MW.FIN.cfg = {
    stopSentence = 2,     -- 说几句停（默认 2 才能答全）
    minChars = 10,        -- 少于这个字数即使遇句号也继续
    maxChars = 90,        -- 硬上限
    driftGuard = 1,
}

local ENDP = { ["。"] = 1, ["！"] = 1, ["？"] = 1, ["!"] = 1, ["?"] = 1, ["\n"] = 1 }
MW.ENDP = ENDP

-- 拆 UTF-8 字符
function MW.FIN.chars(s)
    local out, i, n = {}, 1, #s
    while i <= n do
        local b = sb(s, i)
        local len = 1
        if b >= 240 then len = 4
        elseif b >= 224 then len = 3
        elseif b >= 192 then len = 2 end
        if i + len - 1 > n then break end
        out[#out + 1] = ssub(s, i, i + len - 1)
        i = i + len
    end
    return out
end

-- 半个汉字检测：末尾是否有不完整 UTF-8
function MW.FIN.incomplete(s)
    local n = #s
    if n == 0 then return false end
    local i = n
    local cnt = 0
    while i >= 1 and cnt < 4 do
        local b = sb(s, i)
        if b >= 128 then
            if b >= 192 then
                local len = 1
                if b >= 240 then len = 4
                elseif b >= 224 then len = 3
                else len = 2 end
                return (i + len - 1) > n
            end
            cnt = cnt + 1; i = i - 1
        else
            return false
        end
    end
    return false
end

-- 复读机检测：末尾重复 >= 3 份且循环长 >= 12
function MW.FIN.loop(s)
    -- 真复读机是整句反复刷；要求重复 >=3 份且循环段 >=6 字节（约 2 个汉字）
    -- 且总文本 >= 24 字节，避免误伤「一加一」「哈哈哈」这类正常重复
    local n = #s
    if n < 24 then return false end
    for p = 6, math.floor(n / 3) do
        local seg = ssub(s, n - p + 1, n)
        local rep = ssub(s, n - 3 * p + 1, n)
        if rep == seg .. seg .. seg then return true end
    end
    return false
end

-- 跑飞标记
local DRIFT_MARKS = { "问：", "答：", "用户：", "AI：", "助手：", "Q:", "A:", "\n\n" }
function MW.FIN.drift(s)
    for i = 1, #DRIFT_MARKS do
        local p = string.find(s, DRIFT_MARKS[i], 1, true)
        if p and p > 1 then return ssub(s, 1, p - 1), true end
    end
    return s, false
end

-- 主判定：每次生成一个 token 调一次
function MW.FIN.decide(text, ntok)
    local c = MW.FIN.cfg
    if MW.FIN.incomplete(text) then return text, false, "wait8" end
    if c.driftGuard == 1 then
        local t2, hit = MW.FIN.drift(text)
        if hit then return t2, true, "drift" end
        if MW.FIN.loop(text) then
            local ch = MW.FIN.chars(text)
            local keep = math.floor(#ch * 0.6)
            return table.concat(ch, "", 1, keep), true, "loop"
        end
    end
    local chars = MW.FIN.chars(text)
    local nc = #chars
    if nc < c.minChars then
        if nc >= c.maxChars then return text, true, "limit" end
        return text, false, "min"
    end
    -- 句末判定
    local sentences, last = 0, 0
    for i = 1, nc do
        if ENDP[chars[i]] then
            sentences = sentences + 1
            last = i
        end
    end
    if sentences >= c.stopSentence and last == nc then
        return text, true, "sent"
    end
    if nc >= c.maxChars then
        -- 退到最近自然边界
        for i = nc, 1, -1 do
            local ch = chars[i]
            if ENDP[ch] or ch == "，" or ch == "、" then
                return table.concat(chars, "", 1, i), true, "limit"
            end
        end
        return text, true, "limit"
    end
    return text, false, "go"
end

-- ---------- 工具调用 ----------
MW.TOOL = {}
MW.TOOL.prefix = "【工具】"
MW.TOOL.defs = {
    time   = { desc = "查询游戏内时间" },
    weather = { desc = "查询天气" },
    calc   = { desc = "四则运算" },
}

-- 判断模型是否在请求工具：输出以【工具】开头
function MW.TOOL.detect(text)
    if ssub(text, 1, #MW.TOOL.prefix) ~= MW.TOOL.prefix then return nil end
    local body = ssub(text, #MW.TOOL.prefix + 1)
    local name, arg = string.match(body, "^(%w+)%((.-)%)$")
    if name then return name, arg end
    name = string.match(body, "^(%w+)")
    return name, nil
end

function MW.TOOL.run(name, arg)
    if name == "calc" and arg then
        local a, op, b = string.match(arg, "^%s*([%d%.%-]+)%s*([%+%-%*/])%s*([%d%.%-]+)%s*$")
        if a then
            local x, y = tonumber(a), tonumber(b)
            if op == "+" then return tostring(x + y) end
            if op == "-" then return tostring(x - y) end
            if op == "*" then return tostring(x * y) end
            if op == "/" then if y == 0 then return "除数不能为0" end return tostring(x / y) end
        end
        return "算不了"
    end
    if name == "time" then return "白天" end
    if name == "weather" then return "晴" end
    return nil
end





-- ---------- 生成主循环（流式 + FIN 同源）----------
function MW.generate(userText, opt)
    opt = opt or {}
    local tk = MW.tokenizer
    if not tk then return nil, "no tokenizer" end
    if not MW.blob then return nil, "no weights" end
    -- 官方模板：<bos>[<user>ctx<sep>]<user>问题<sep><assistant>
    local ids = { tk.bos }
    if opt.context and opt.context ~= "" then
        ids[#ids+1] = tk.user
        local c = tk.encode(opt.context)
        for i = 1, #c do ids[#ids+1] = c[i] end
        ids[#ids+1] = tk.sep
    end
    ids[#ids+1] = tk.user
    local q = tk.encode(userText)
    for i = 1, #q do ids[#ids+1] = q[i] end
    ids[#ids+1] = tk.sep
    ids[#ids+1] = tk.assistant

    local kv = MW.newKV()
    local logits = MW.forwardStep(ids, kv)

    local maxNew = opt.maxNew or 60
    local temp = opt.temp or 0.0        -- 官方默认贪心
    local topk = opt.topk or 50
    local topp = opt.topp or 0.9
    local repPen = opt.rep or 1.08
    local noRep = opt.norep or 4
    local ctxLen = #ids
    local gen, outText = {}, ""
    local stop, why = false, ""
    local seen = {}
    for i = 1, #ids do seen[ids[i]] = true end

    for step = 1, maxNew do
        local lg = logits
        -- 重复惩罚
        if repPen ~= 1.0 then
            for tid in pairs(seen) do
                local v = lg[tid+1]
                if v then
                    if v > 0 then lg[tid+1] = v / repPen else lg[tid+1] = v * repPen end
                end
            end
        end
        -- no-repeat-ngram
        if noRep >= 2 and #gen >= noRep - 1 then
            local all = ids
            local pre = {}
            for i = #gen - (noRep - 2), #gen do pre[#pre+1] = gen[i] end
            -- 在 [ctxLen..] 里找同前缀
            local seq = ids
            for i = #seq - (noRep - 2), #seq do pre[#pre+1] = seq[i] end
        end
        local nxt
        if temp <= 0.01 then
            nxt = 1
            local best = -1e30
            for i = 1, #lg do
                if lg[i] and lg[i] > best then best, nxt = lg[i], i end
            end
            nxt = nxt - 1
        else
            nxt = MW.sample(lg, temp, topk)
        end
        if nxt == tk.eos or nxt == tk.sep then stop = true; why = "eos"; break end
        local tok = tk.tokens[nxt+1]
        if tk.sp[tok] then
            -- 特殊 token 不进正文
        else
            gen[#gen+1] = nxt
            seen[nxt] = true
            outText = tk.decode(gen, true)
            local t2, st, wy = MW.FIN.decide(outText, step)
            if st then outText = t2; stop = true; why = wy; break end
        end
        logits = MW.forwardStep({ nxt }, kv)
        if kv.n >= (MW.cfg.mp - 2) then stop = true; why = "ctx"; break end
    end
    if not stop then why = "limit" end
    return outText, why, #gen
end



-- 意图前置：小模型自发生成【工具】不可靠，用关键词确定性触发（可关）
MW.TOOL.intent = {
    calc   = { "算", "等于", "乘", "加", "减", "除", "多少", "%+" },
    time   = { "几点", "时间", "日期", "今天几号" },
    weather= { "天气", "下雨", "气温", "冷不冷", "热不热" },
}

function MW.TOOL.matchIntent(text)
    for name, kws in pairs(MW.TOOL.intent) do
        for i = 1, #kws do
            if string.find(text, kws[i], 1, true) then return name end
        end
    end
    return nil
end

-- 从自然语言里抠算式（支持「12 乘以 8」「3加5」）
function MW.TOOL.parseCalc(text)
    local cn = { ["乘以"] = "*", ["乘"] = "*", ["加"] = "+", ["减"] = "-", ["除以"] = "/", ["除"] = "/" }
    local s2 = text
    for k, v in pairs(cn) do s2 = string.gsub(s2, k, v) end
    local a, op, b = string.match(s2, "(%d+%.?%d*)%s*([%+%-%*/])%s*(%d+%.?%d*)")
    if a then return a .. op .. b end
    return nil
end

-- ===== MW_END =====

-- ---------- 组件 ----------
local Script2 = Script

function Script.OnStart(self)
    MW.debug = self.debug
    MW.sel = self
    local busId = self.busId or ""
    if busId == "" then
        -- 共享 worker 的 ID（同一进程内）
        busId = MW.BUS_ID or "m177358728257565"
    end
    self.busId = busId
    MW.BUS_ID = busId
    self:AddCustomEvent(busId, function(cmp, eid, p1)
        if type(p1) ~= "string" then return end
        local seq, body = MW.unpackBody(p1)
        if not body then return end
        MW.onPacket(body)
        if MW.ready and not MW.announced then
            MW.announced = true
            print("[MWLM] 模型就绪，可问答")
        end
    end)
    print("[MWLM] core 已挂载，等待权重组播")
    if self.userSay and self.userSay ~= "" then
        self:DoTaskInTime(3, function() Script2._ask(self, self.userSay) end)
    end
end

function Script._ask(self, text)
    if not MW.ready then print("[MWLM] 权重未就绪"); return end
    local t0 = os.clock()
    local out, why, ntok = MW.generate(text, {
        maxNew = self.maxNew or 40,
        temp = self.temperature or 0.85,
        topk = self.topK or 40,
    })
    local dt = os.clock() - t0
    MW.last = { q = text, a = out, why = why, ntok = ntok, sec = dt }
    print(string.format("[MWLM] %s -> %s (%s, %d tok, %.2fs)", text, tostring(out), tostring(why), ntok or 0, dt))
    -- 工具调用闭环
    if self.enableTool then
        local name, arg = MW.TOOL.detect(out or "")
        if name then
            local res = MW.TOOL.run(name, arg)
            if res then
                print("[MWLM] 工具", name, arg, "=>", res)
                local out2 = MW.generate(text .. "（工具结果：" .. res .. "）", {
                    maxNew = self.maxNew or 40, temp = self.temperature or 0.85, topk = self.topK or 40 })
                MW.last.tool = { name = name, arg = arg, res = res, a2 = out2 }
                print("[MWLM] 工具后答:", tostring(out2))
            end
        end
    end
    return out
end

return Script
