# MWLM · 迷你世界 UGC 3.0 小参数中文对话模型

> 目标：在迷你世界引擎里跑一个**能通顺回答问题**的小参数模型。
> 权重不再走二维表，改由 **worker 脚本经广播分片** 灌给 core 脚本。
> 可选支持工具调用。

---

## 一、为什么换掉二维表

| 维度 | 二维表（旧 MiniMind2） | 广播分片（MWLM） |
|---|---|---|
| 导入上限 | **2000 行 + 500KB** | 无（按条发送） |
| 线上可用 | 只能首启导入 | 运行时组播，可热更新 |
| 分片粒度 | 受行数限制，需 pack 合并 | 任意字节切片 |
| 与引擎关系 | 依赖 Data.Table 四套 API | 只依赖一条预设广播 ID |
| 失败重传 | 整表重导 | 按片补发 |

旧方案 70 张表 32MB 只能靠"导出无内存限制"勉强塞进一行，改一个字节要重导整表。
新方案把权重当成**字节流**，worker 切片、core 拼装，天然支持断点续传。

---

## 二、模型规格（MiniYuanYuan LMP4 19.71M）

```
输入 token
  → Embedding (8302 × 384)，与 lm_head 共享
  → 12 × Block [ RMSNorm → GQA(12Q / 2KV, hd=32, QK-Norm) → 残差
                  → RMSNorm → 共享 BiCrossGateFFN → 残差 ]
  → RMSNorm → tied lm_head
```

| 项 | 值 |
|---|---|
| 隐藏维 | 384 |
| 层数 | 12（每 2 层共享 1 组 FFN，共 6 组） |
| 注意力 | 12 头 / 2 KV（GQA 6:1），head_dim 32，RoPE theta=1e6 |
| FFN | BiCrossGate（q:384→768，gate:768→1152，up:384→1152，down:1152→384） |
| 词表 | 8302（字词混合，最长匹配分词，无 BPE） |
| 上下文 | 1088 |
| 唯一参数 | 19.71M |

**BiCrossGateFFN** 与 SwiGLU 的差别在门控怎么来：

```lua
q1, q2 = split(q(x))              -- 384 → 768，拆两半
a = gelu(q1 * x)                  -- 逐元素交叉
c = silu(q2 * x)
gate = gate_proj(cat(a, c))       -- 768 → 1152
y = down_proj(gate * up(x))       -- 1152 → 384
```

---

## 三、权重格式 MWLM1

固定 28 字节头 + 122 个张量，顺序固定，**Lua 端仅凭 cfg 就能算出所有偏移**，不需要额外索引表。

```
偏移  长度  内容
0     5     "MWLM1"
5     1     ver
6     2     u16 d          = 384
8     2     u16 nL         = 12
10    1     u8  nh         = 12
11    1     u8  nkv        = 2
12    2     u16 hd         = 32
14    2     u16 i          = 1152
16    2     u16 V          = 8302
18    2     u16 mp         = 1088
20    4     f32 eps        = 1e-6
24    4     f32 rope_theta = 1e6
28    ……    张量区
```

张量区排列（与 `MW.buildIndex` 一一对应）：

```
embed              int8  [8302 × 384]   + scale f32[8302]
fnorm              f32   [384]
for L = 0..11:
  L.an  f32[384] · L.wq int8[384×384] · L.wk int8[64×384] · L.wv int8[64×384]
  L.wo  int8[384×384] · L.qnorm f32[32] · L.knorm f32[32] · L.fn f32[384]
for g = 0..5:
  G.q int8[768×384] · G.gate int8[1152×768] · G.up int8[1152×384] · G.down int8[384×1152]
```

**int8 布局**：`[scale f32 × rows][uint8 (w+128) × rows × cols]`
反量化 `w = (byte - 128) × scale`，每行一个 scale。

体积：19,903,700 字节（18.98 MB），比 fp16 的 45.8 MB 小 56%。

---

## 四、广播协议

一条预设广播 ID，路由字符串区分用途，**载荷只占一个字符串参数（param1）**——
这样云服广播的第三参数还能留给定向房间 ID。

```
信封：  MW=<seq>|<body>|E
body：  <路由>|<参数...>

MWLM/CH|总字节|词表字节          通道声明，收到即重置缓存
MWLM/HDR|<base85 28字节>         头部
MWLM/VOC|<base85 词表分片>       词表（可多片）
MWLM/PKG|序号|原始字节|编  权重分片
MWLM/EOT|分片总数                结束，触发拼装
```

- base85 字符集取 ASCII 33..117，落在引擎广播/KV 安全区间，且 5→4 字节膨胀比 1.25。
- 每片独立编码，末片按 `原始字节` 精确截断，**不会出现末字节错位**。
- `MW.unpackBody` 对非 `MW=` 开头或非 `|E` 结尾的包直接丢弃，脏包不会污染缓存。

**实测**：19.9 MB → 617 包（608 权重片 + 词表 + 头 + 控制），32KB/片。

---

## 五、脚本分工

### `mwlm_worker.lua`（权重源）
- `buildPackets(blob, vocabText, chunk)` → 全部分片 body 列表
- `pushAll(self, blob, vocabText)` → 用 `self:DoPeriodicTask` 按 `gapMs` 限速逐片 `PushCustomEvent`
- 属性：`busId` / `autoPush` / `chunkKB` / `gapMs`

### `mwlm_core.lua`（推理核）
- 收片：`AddCustomEvent` → `unpackBody` → `onPacket` → `finishRecv`
- 推理：`forwardStep(ids, kv)` 带 KV cache，列块在外/行在内的 matvec
- 生成：`generate(text, opt)`，流式与终稿同源
- 收尾：`FIN.decide` 每 token 判定一次
- 工具：`TOOL.matchIntent` / `parseCalc` / `run`

属性：`busId` / `userSay` / `maxNew` / `temperature` / `topK` / `autoReply` / `enableTool` / `debug`

---

## 六、性能

本机实测（LuaJIT 2.1，等同引擎同构环境）：

| 项 | 数值 |
|---|---|
| prefill（6 token） | 0.13 s |
| 增量解码 | **22 ms/token** |
| 一句 40 token 回答 | ≈ 0.9 s |
| 权重灌入（617 包） | 2.8 s |
| 纯解释器（无 JIT） | ≈ 285 ms/token |

**优化判据**（来自仓库踩坑记录，实测有效）：
- ✅ 列块在外、行在内，`x[j]` 的 table 访问从 2580 万降到 512
- ✅ 一次 `string.byte` 取 32 字节，调用次数降 32 倍
- ✅ int8 直接乘原始字节，行末减一次 `128·sumX`，省掉 2900 万次查表
- ❌ 权重条带 repack：**负收益**，逐字节 `string.char` 是卡顿根因
- ❌ 推测解码 / batch GEMM：纯 Lua 下只有 1.17~1.24x

---

## 七、收尾决策器 FIN

旧版（v18~v23）是五个补丁叠加互相打架，表现为"先播一遍跑飞再变回干净答案"。
MWLM 回到单一入口：

```
FIN.decide(text, ntok) -> (text, stop, why)

wait8  半个汉字        → 不显示也不停，等下一个 token
drift  问：答：AI：等   → 截断（标记前是汉字不算，防"我回答："）
loop   末尾 3 份重复且段≥6字节且总长≥24 → 砍到 60%
min    字数 < minChars → 继续
sent   达句数且停在句末标点 → 停
limit  超 maxChars     → 退到最近自然边界
```

**不变式**：流式每帧推 `text`，`finish` 用它，写缓存也用它 —— 三者同源，结构上不可能再"播完又变回去"。

两个必须记住的坑：
1. `[%s\194\160\227\128\128]` 会吃掉中文首字节（`\227\128\128` 是三个独立字节）。
   **按字符处理**，用 `FIN.chars` 拆字后逐字符比对。
2. 旧 loop 判据"末尾 2 份且总长≥8"会误伤英文单词（`Einstein` 里的 `in`）。
   新判据要求重复 ≥3 份、循环段 ≥6 字节、总长 ≥24。

---

## 八、工具调用

19.71M 模型自发生成结构化工具调用**不可靠**（实测倾向是闲聊），所以走双通道：

**通道 A：模型自发** — 输出以 `【工具】` 开头则解析
```
【工具】calc(3*7)   → name=calc, arg=3*7
【工具】time()      → name=time
```

**通道 B：确定性意图前置** — 关键词命中直接走工具，不依赖模型
```lua
calc    = { "算", "等于", "乘", "加", "减", "除", "多少" }
time    = { "几点", "时间", "日期", "今天几号" }
weather = { "天气", "下雨", "气温" }
```
配合 `parseCalc` 从自然语言抠算式（"12 乘以 8" → `12*8`）。

**闭环**：工具结果拼回 prompt 再生成一次，得到自然语言回答。

---

## 九、验收结果

| 项 | 结果 |
|---|---|
| Lua 前向 vs numpy 参考 | argmax 一致，logit maxdiff 0.204（纯 int8 量化误差） |
| numpy 参考 vs 官方 torch | maxdiff 8.8e-4，argmax 一致 |
| int8 vs fp16 argparse | 一致，概率 L1 = 0.029 |
| 广播往返 | 617 包 → 19,903,700 字节逐字节正确 |
| 分词往返 | `decode(encode(x)) == x` |
| 问答通顺度 | 12 题中 10 题通顺可读 |

**能做的**：自我介绍、天气类寒暄、情绪陪伴、简单常识、简短叙事。
**做不到的**：精确事实（日期/数值/人名）、多步推理、复杂指令。
这是 19.71M 参数的容量上限，不是实现问题——官方 `docs/results.md` 里 30M 版本
闭卷逐字复现只有 4.0%，"会读资料，不会背知识"。

---

## 十、已知限制（诚实边界）

1. **权重 19.9 MB 必须有个来源**：worker 里内嵌不现实，实际用 `Mini.CustomData`
   或从 KV 表按片读取再转发。仓库里给的是分片与协议，**没有内置权重数据**。
2. **广播有频率限制**：`gapMs` 太快会挤爆消息队列，实测 100~200ms 稳妥；
   617 包全量灌入约 1~2 分钟（受真实总线限速影响，比本机模拟慢）。
3. **单房间推理**：每次 prefill 需要完整上下文，长对话会撞 `maxCtx=1088`。
4. **纯解释器慢**：无 JIT 时 ≈285 ms/token，一句 40 token 要 11 秒以上。
   引擎是否开 JIT 决定体验，交付里按 BLK=32 保守值配置。
5. **工具调用靠关键词**，不是模型原生 function call。

---

## 十一、文件清单

```
lua/mwlm_core.lua        推理核 + 收片 + FIN + 工具（单文件可直接导入组件）
lua/mwlm_worker.lua      权重分片广播器
tools/export_mwlm.py     .pt → MWLM1 二进制（int8 per-row）
tools/pack_chunks.py     二进制 + 词表 → 广播分片 JSON
tools/ptload.py          无 torch 读 .pt（纯 numpy）
vocab_v2.json            8302 词表
```

生成流程：

```bash
python3 tools/export_mwlm.py m12l_d384_ep2_fp16.pt model.mwlm
python3 tools/pack_chunks.py model.mwlm vocab_v2.json chunks.json 32
```
