# ClipKit · macOS 原生切片工作台：架构与分期

> 界面设计稿：https://claude.ai/artifact/Naev2GAWeJLG1rK5JgBVH7（侦察 / 割点 / 字幕 / Agent 四屏，用真实场次数据绘制）
> 已定的决定（2026-11-22）：最终剪辑在达芬奇里做，ClipKit 负责到「割点表 → FCPXML 时间线 + 校对好的 SRT」为止；只做 macOS；Swift 编排 + Python 边车；CLI、MCP、内嵌 agent 面板三层接口都做；只做 ASR + 对齐，不做 TTS。

## 目标

把现在的 Python 脚本（scout / asr_full / merge_view / fetch / transcribe）整合成一个原生 app：
导入 cookie → 侦察（字幕、弹幕、热度）→ 整场转写 → 滚窗嵌入看话题变化 → 和 agent 一起挑高光 → 下载片段 → ASR + 对齐 → 校对、翻译 → 导出给达芬奇。

## 结构

```
ClipKit/                      Swift Package + Xcode app 工程
├── Sources/ClipCore/         纯 Swift 库：模型、信号计算、导出、ToolRegistry（不依赖 UI）
├── Sources/clipkit/          CLI（swift-argument-parser）；`clipkit mcp` 启动 MCP 服务（stdio）
├── App/                      SwiftUI app（macOS 14+）：侦察 / 割点 / 字幕 / Agent
└── Sidecar/                  Python 边车：yt-dlp、mlx-qwen3-asr（沿用现有 .venv 和脚本，加 JSON 进度输出）
```

**一个 ToolRegistry，三个入口**：每个能力（`get_digest`、`get_signals`、`get_window`、`search`、`propose_cut`、`run_job`……）在 ClipCore 里定义一次，自带 JSON Schema。CLI 子命令、MCP 工具、内嵌面板的工具调用都由它生成，行为一致。

## 数据：沿用 `streams/<视频ID>/`

app 直接读写现在的文件夹结构，Python 时期的数据不用迁移。新增的文件：

| 文件 | 内容 |
|---|---|
| `signals.json` | 每分钟各轨数值（台词密度、弹幕、反应、热度、漂移） |
| `embeddings.f16` + `embeddings.json` | 滚窗嵌入向量（float16 平铺）及窗口索引 |
| `cut.json` / `cut.md` | 割点表（机器读 / 人读） |
| `agent.log.md` | 内嵌面板的对话和工具调用记录 |

## 性能要点

- **信号计算**：Accelerate（vDSP）。整场 400 分钟的数据量很小，瓶颈在解析 live_chat.json（几十 MB），用流式 JSON 逐行解析。
- **时间轴绘制**：SwiftUI `Canvas`；波形用 `AVAssetReader` 流式读取，按 10 ms 取峰值，不把整段音频放进内存；频谱用 `vDSP.FFT`，只算可见范围并缓存成 `CGImage`。
- **ASR**：边车子进程，逐行输出 JSON 进度，app 解析后显示在任务队列里；以后可以换成 MLX Swift，接口不变。
- **嵌入**：先用 Apple `NLContextualEmbedding`（系统自带、离线、支持日语，不需要 Python），按「窗口 5 分钟、步长 1 分钟」滚动计算。之后可以在边车里加 multilingual-e5 之类的模型做对比。

## 嵌入能做的事（数据 nerd 区）

- **话题漂移曲线**：`1 − cos(v_t, v_{t−5})`，峰值就是换话题、换场景的地方。设计稿里暂用字符二元组 TF-IDF 代替，已经能看出 0:44、3:10 前后的断点。
- **话题分段**：在漂移曲线上做 TextTiling 式的切分，自动给出「章节」，可以作为合集的结构参考。
- **语义搜索**：`clipkit search <ID> "马跑掉了"`，在没有关键词的情况下也能找到相关时段。
- **与反应的关系**：漂移和弹幕高峰之间的时间差，也就是「换话题后多久出现笑点」，可以作为 data-driven clipping 课题的第一个分析。

## Agent 友好的规则

1. 每个 CLI 命令都支持 `--json`；默认输出给人看，加上参数就输出给 agent 解析的格式。不弹交互式提问。
2. **分层摘要**：L0 场次卡片（≤200 tok）→ L1 分段概览（≤3k tok）→ L2 按需窗口（≤1.5k tok/次）→ L3 全文只留在本地。
3. 时间统一用整场秒数，ID 统一用视频 ID 和片段字母，这样对话里引用「8Me2smZujGY M」就能定位到具体片段。
4. 写操作只生成**提案**（`propose_cut`、`run_job`），你在 app 里确认后才执行。
5. 凭据（cookie、Claude API key）存在钥匙串，不写进项目文件，也不进任何导出。

## 分期（每期都能单独用）

| 期 | 内容 | 验收 |
|---|---|---|
| P0 ✅ | Swift Package 骨架；ClipCore 读现有 `streams/`；`clipkit list` / `digest` / `window` / `peaks` | 对两场已有数据输出 L0/L1 摘要，token 数在预算内（2026-11-22 完成：7 个测试通过，候选与 Python 版一致） |
| P1 ✅ | 侦察：Swift 版 signals（寒暄降权）；app 侦察屏（多轨 + 候选 + 选区台词/弹幕）；cookie 导入（只留 YouTube）；`clipkit add` / `cookies` | 与 Python 版 peaks 一致（关闭降权时）；两场数据秒开（2026-11-22 完成，10 个测试通过） |
| P2 ✅ | 任务队列（串行、可取消）+ Python 边车 `@@` JSON 进度协议；整场转写（断点续跑）、选区转写；ASR 与 YouTube 字幕按覆盖区间合并；菜单 ⌘T / ⇧⌘T；`clipkit asr` | 选区 1 分钟端到端 22 秒；取消 0.5 秒内终止子进程（2026-11-22 完成，13 个测试通过） |
| P3 ✅ | Apple `NLContextualEmbedding`（日语、离线、512 维）逐分钟嵌入，减整场均值后算漂移；TextTiling 话题分段；混合检索（嵌入 + 台词/弹幕字符二元组）；app 漂移轨、章节虚线、工具栏搜索（停止输入 0.4 秒自动搜）；`clipkit embed` / `search`；L0 摘要带 topics | 6 小时嵌入 4.3 秒；断点命中骑马线首尾；5 个换说法的查询 3 个首位命中（2026-11-22 完成，14 个测试通过）。局限：该模型对换说法不敏感，汉字/片假名写法不同时词面也对不上，后续可在边车里接多语言嵌入模型对比 |
| P4 | 割点板：拖选、时长仪表、导出 cut.md / FCPXML；按割点表下载片段 | FCPXML 导入达芬奇后片段顺序和时码正确 |
| P5 ✅ | 字幕页：按割点块编辑 subs/<块>.json（ASR 原文 / 日语校对 / 中文）；播放：本地视频 → 本地音频 + 故事板画面 → 串流；AVAssetReader 流式波形（缓存 .peaks）；NSView 时间轴（拖边缘/平移/双击新建/捏合缩放/⌘滚轮缩放）；网页版快捷键；撤销栈；每秒字数与重叠校验；⌘S 导出块 SRT；导出到达芬奇时用校对后的字幕（中文 / 双语） | 25 分钟块波形 0.77 秒、44 MB（目标 3 秒、300 MB）；编辑、微调、撤销、保存、导出实测通过；频谱（vDSP 512 点 FFT + Hann、对数频率 60 Hz–8 kHz、只算 ≤3 分钟的可见范围）30 秒约 0.1 秒（2026-11-23，24 个测试） |
| P6 | MCP 服务 + 内嵌 agent 面板 | Claude Code 通过 MCP 完成一次「读摘要 → 取窗口 → 提交割点提案」 |

## 先不做

- 自己移植 ASR 到 MLX Swift（等 P2 跑稳了再说）
- 法语 CC 轨、文字卡模板、音效库（还在 Handoff 的后续清单里）
