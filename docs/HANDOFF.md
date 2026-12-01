# ClipKit · Handoff（2026-11-28）

VTuber（ミリプロ，主要是鹿乃まほろ）直播切片翻译的工作台：抓字幕 / 弹幕 / 评论 → 粗筛找段 → 排块 → ASR 校对 + 中文翻译 → 送进达芬奇。最终剪辑在达芬奇做，ClipKit 负责到「割点表 + 字幕 + 时间线」为止。

- 工作流速查、所有踩过的坑：`README.md`（有新发现就更新它）
- 架构和分期：`docs/clipkit-plan.md`；借鉴 FlowDown 的记录：`docs/flowdown-handoff.md`
- 给 agent 的规矩：`CLAUDE.md`

---

## 1. 制作方针（用户定的，别改）

- 一场直播 → **一个 11–24 分钟合集**，追求「切片黄金时代」那种舒服的观感；素材真能撑起两个才拆。**不做 Shorts。**
- 用**少量连续长块**，不切碎；块内空档靠「紧缩」压掉（ClipKit 里看得见、可逐处切 / 留）。
- 一场直播的所有过程文件放进 `streams/<视频ID>/`。
- 省流量：下载素材前先问。

## 2. 界面原则（用户反复强调）

- **宽度不够时，图片和文字绝不被挤掉、截断（…）或拉伸。** 图片一律 16:9，放不下就少放 / 换行 / 滚动；文字换行或换布局（`ViewThatFits`、`FlowLayout`）。
- 不要 AI slop：不用粗黑体大数字卡片，不加防御性 / 解释性小字；原生、清楚。读数不像控件，工具栏不用胶囊分段（侦察 / 剪辑是文字标签）。
- 输入框 `SoftField`（`quiet` = 平时像文字），按钮 `.quiet / .quietCompact / .quietProminent`，时间值 `TimeStepper`（都在 `Styles.swift`）。
- 每页都要有画面预览。改完界面用**版面快照**自查（§4），1180 / 1440 / 1920 三个宽度都看。
- 图标用 Icon Composer 的 SVG 图层（`ClipKit/Resources/ClipKit.icon`）。

## 3. 现在的样子

三个工作区（⌘1/2/3），切换只翻 `isHidden`（`PageStack`，两页常驻，回来时滚动 / 选区 / 播放头都在）。**关掉再开会回到上次的场次、页面和块**（UserDefaults `lastStream` / `lastWorkspace` / `lastBlock.<ID>`）。

- **粗筛**（TriagePage + PoolModel）：粗筛池 `triage/` 里多场的对比表（只用自动字幕 + 弹幕 + 评论），可转成侦察。
- **侦察**：整场胶片条 + 多轨信号（台词密度 / 弹幕 / 笑 / 热度 / 嵌入漂移 / 声 / 粗筛），数字小旗 = 候选（同右栏，右栏写着「为什么」）；橙色方括号 = 11–24 分钟候选段，「+」一键加成块。框选 → 下方台词 + 弹幕 + 预览；⌘↩ 加入剪辑；⌘T 转写选区。右上搜索 = 语义 + 字面。
- **剪辑**：顶部成片条（按紧缩长度排开、拖动排序、11/24 分钟绿线）+ 块卡片；下面是块编辑器：画面 | 台本 + 弹幕（跟着播放头），编辑条（起止 / 日语校对 / 中文，回车 = 下一条），时间轴（整块胶片条、频谱、波形、字幕块）。
  - **块内剪切**：灰斜纹 = 自动空档（>4 秒没人说话，前后各留 0.5 秒），红斜纹 = 手动剪掉，虚线框 = 留着的空档；点「剪 / 留」小签切换，⇧ 拖剪一段，X 剪 / 恢复一句。存在 `CutSegment.cuts / kept`。
  - **哪里有人说话按这一块的字幕算**（`Speech`，11-28）：手加 / 删掉 / 拖动的句子都算数；没有字幕文件的块、块拉长超出字幕文件的部分用原始台词。
  - 标记 = 胶片条黄旗（F 键加 / 去），备注只剩「…› 备注…」一个入口。
- 工具栏：长度读数（原长 → 紧缩）、成片（本地素材直接拼起来播）、⌘E 送达芬奇、⇧⌘E 刷新达芬奇里的字幕、转写菜单、任务队列。

### 翻译交给 agent（Alma / Claude Code）

技能 `.claude/skills/clip-translate/SKILL.md`（Alma 经 `~/.agents/skills/clip-translate` 软链读同一份）。命令：`subs status` → `subs pack` → `subs set`（带自查）→ `subs review`（滚窗扫描，多轮多 agent）+ `subs note`；多 agent 用 `subs plan --passes 2 --scanners 2 | alma plan set --file -`。代码在 `ClipCore/Translation.swift`（进度、分段、翻译包、任务计划、术语表解析、自查）和 `ClipCore/Review.swift`（窗口、互斥认领、笔记、扫描包）。扫描状态存在 `streams/<ID>/subs/<块>.review/`，app 不读它。术语表 `glossary.md` 在仓库根。标准流程：`ClipCore/AgentSOP.swift` 填 `.claude/skills/clip-translate/prompts/*.md` 模板、找 Alma 里路径等于仓库根的项目、`alma thread spawn`；CLI `clipkit alma`，app 块头 ✦ 菜单（`AgentMenu.swift`）同一条路。Alma 项目「ClipKit」已建（id `mwzrzxqgs7fid5gm6cn`），默认模型 DeepSeek（magpie 网关）。

## 4. 怎么跑

```bash
cd ClipKit && zsh scripts/make-app.sh      # 构建 + 打包 → ClipKit/build/ClipKit.app（自签名证书「ClipKit Local Signing」）
cd ClipKit && swift test                   # 43 个测试
ClipKit/.build/release/clipkit --help      # CLI，加 --json 给机器读

# 版面快照：每页 × 1180/1440/1920，拍完自动退出
CLIPKIT_SNAPSHOT=/tmp/snap CLIPKIT_SNAPSHOT_STREAM=8Me2smZujGY ClipKit/build/ClipKit.app/Contents/MacOS/ClipKit
```

**无界面任务**（必须用 `open` 启动，app 才用自己的完全磁盘访问权限 + Chrome 登录；终端里的 clipkit 读不了 Chrome）：

```bash
open -n -g ClipKit/build/ClipKit.app --env CLIPKIT_JOB=<任务> --env CLIPKIT_JOB_LOG=<日志> [--env CLIPKIT_ROOT=<根目录>]
```

| 任务 | 用途 |
|---|---|
| `probe` / `probe:<ID>` | 权限、代理变量自检；带 ID 时照「转写一段」和「下载割点片段」的参数各真下 10 秒 |
| `asr:<ID>:<起秒>-<止秒>` | 整条「转写一段」（下载 → ASR → 合并）。配临时 `CLIPKIT_ROOT` 就不写进真的 streams/ |
| `fetch:<ID>` | 下载割点要用的片段（和导出时自动排的下载一样，只补缺的）。**终端里的 `cut fetch` 会被拦成 not a bot**（读不到 Chrome 登录），要下就走这个。临时 `CLIPKIT_ROOT` 里要软链 `.venv` |
| `scan:<频道或ID…>` | 批量粗筛进池（`CLIPKIT_JOB_LATEST` 取最近几场） |
| `comments:<ID,…>` | 只抓评论 |

日志最后一行是 `done` 或 `failed: …`。无界面任务、快照、测速启动时不读写「上次的场次」记忆。

- Python 边车：`.venv`（uv，Python 3.12）里有 mlx-qwen3-asr、yt-dlp（`--js-runtimes node`、yt-dlp-ejs）；ffmpeg 系统装（8.0）。模型已缓存时自动 `HF_HUB_OFFLINE`。
- 达芬奇脚本：系统 `/usr/bin/python3 -I -u` + `RESOLVE_SCRIPT_LIB=…/fusionscript.so`；达芬奇 Studio 19.1.3，外部脚本 = 本地。

## 5. 代码地图（`ClipKit/`）

**ClipCore**（纯逻辑，CLI 和 app 共用）

| 文件 | 内容 |
|---|---|
| Model / Parsers / Store | 数据结构；VTT / SRT / live chat 解析；`Library`、`StreamData`（ASR 覆盖处替换 YouTube 字幕；几份 ASR 重叠时用最新的文件） |
| Signals / Digest / Embeddings / Search / Loudness / Triage | 每分钟信号与候选；L0/L1/L2 摘要；嵌入 + 漂移；混合搜索；响度突增；粗筛打分与候选段 |
| Pool | 批量粗筛进池（只抓文字、就地精简；登录失效时不存半残数据） |
| Sidecar / Jobs | 调 Python / yt-dlp：失败分类（登录 / bot / 浏览器权限 / yt-dlp 过时 / 网络），yt-dlp 过时自动升级重试，网络错误重试，给子进程补代理变量；任务（侦察、转写、下载片段、故事板…） |
| Cut / Media / Tighten / Speech | 割点表；素材清单 + 下载计划；空档检测与紧缩区间；`Speech` = 切空档用的「哪里有人说话」 |
| Export / Subtitles / Preview | FCPXML 1.9（完整 + 紧缩）+ SRT + 标记 JSON；字幕文档（`subs/<块>.json`：asr / ja / zh / draft）；成片预览 |
| ResolveBridge | 送达芬奇 / 刷新字幕 / status / still：内嵌 Python 正文 + JSON 计划 → `REPORT` 一行 JSON |
| Storyboard / Waveform / Spectrogram | 故事板缩略图；波形；频谱 |

**ClipKitApp**（SwiftUI + 少量 AppKit）

| 文件 | 内容 |
|---|---|
| AppModel / CutModel / JobQueue / PoolModel | 全局状态（含上次场次记忆）、割点表编辑与送达芬奇、串行任务队列、粗筛池 |
| TriagePage / ScoutView / Sidebar / JobsView / SettingsView | 三个页面、侧栏、任务、设置 |
| CutView / SubtitleView / SubtitleModel / SubtitleTimeline | 块卡片与成片条；块编辑器、编辑状态与撤销、时间轴 NSView |
| LineList / Rows | 台本 / 弹幕 / 候选列表（ListViewKit + Litext，只改可见行高亮） |
| CutPreviewView / Player / Thumbnails / Styles | 成片预览、播放器、胶片条、控件样式 |
| HeadlessJob / Snapshots / SwitchBench | 无界面任务、版面快照、切页测速 |

## 6. 数据现状（11-28）

- **`8Me2smZujGY`（畑作り，6:22:11）**：整场 ASR；7 块（顺序 A C B D E F G），素材全下好（`video/`，旧的 `cut_00495_00775.mp4` 还在，删前问）；字幕：块 B 有 20 句中文（草稿，待审），其他块只有日语。紧缩约 32:36（按字幕算之后从 32:14 变的）。
- **`8EqvMGx7kWI`（Trees Hate You，1:09:30）**：用户最想剪的这期。ASR：0–30:00（11-28 测试顺便转的）+ 用户转的 25:00–26:00、36:00–37:00；块 A（4:00–27:25），还没下素材、没翻译。
- **`McUkLff3U8U`（橋作り）**：YouTube 字幕 + 3 段 ASR；块 A、B；没下素材。
- 达芬奇里有测试项目「ClipKit 测试 1128」（一堆测试时间线，含压力测试留下的空字幕时间线），**没删**，等用户决定。1126 的测试项目已删。

## 7. 已验证 / 没验证
- 滚窗扫描（11-28）：8 个线程同时抢窗口不重复、过期认领能放出、40 条笔记并发追加不丢（单测）；命令行在副本上走通（领 / 记 / done / progress / status / plan）。**没验证**：Alma 里真的几个 agent 一起扫、联网查证的效果（按用户要求没替他检查译文）。
- 翻译桥（11-28）：Alma 线程翻 8EqvMGx7kWI D 块 37 句草稿、按自查改到干净 ✅。**没验证**：`subs plan` 交给 `alma plan set` / `claim` / `submit` 的整条多 agent 流程（只测了生成的 JSON 结构）；长块（几百句）分多段时的连贯性。

**已验证**
- 送达芬奇（中日两条 Text+ 视频轨）：完整 / 紧缩两版字幕起止帧、轨道、标记全对，CJK 字形正常；`resolve still` 截图核对；`cut refresh` 逐句比对（改 / 加 / 删 / 割点改过跳过）。
- 送的过程中用户切时间线：Text+ 分批放、每批前切回、放完核对、放错的删掉重放（压力测试见 README）。
- 空档里手加的字幕在紧缩版保留（达芬奇实测，0:46 中文轨）。
- 预览 / 下载：yt-dlp 过时自动升级（降级复现过）；app 环境里分段下载音频 / 1080p60 视频（代理变量补齐）；断线重连。
- 转写：30 分钟一段峰值内存 9.2 GB（限了 MLX 缓存，原来 11.9 GB）；开着达芬奇慢 18% 不卡；进度阶段完整。
- 上次场次 / 页面 / 块的恢复和记录（后台点侧栏）。

**没验证**
- app 里按 ⌘E / ⇧⌘E 的那条路径（和 CLI 共用 ResolveBridge，用户自己按过 ⌘E，遇到的就是 11-28 修的切时间线问题）。
- Text+ 片段的最终渲染输出；达芬奇免费版（没有外部脚本，会退回访达）。
- 达芬奇正在播放 / 渲染时同时转写的内存。
- 前台手感：成片条拖动排序、块内剪切的小签 / ⇧ 拖 / X、⌃−/⌃= 调起止、F 键、备注弹窗、⌘F、两栏跟随的流畅度（只看过快照或后台点过）。
- 粗筛池多场时的排序、转成侦察的全流程没在真窗口点过。
- 剪辑页（11-28）：换块画面不闪：同一个文件只 seek 不重建播放器；换文件用常驻的 `PlayerHost`（两层 AVPlayerLayer，新层 `isReadyForDisplay` 后才拿掉旧层，关掉隐式动画，不淡入）。「跳过剪掉的」两态同图标同字数固定高，条不再变高；安静按钮按下 0.95 弹簧缩放。只用快照看过版面 ✅；12-01 用户真机确认换块已经不闪 ✅；**没验证**：✦ 菜单在 app 里实际开 Alma 线程（命令行 `clipkit alma --print` 和单测过了）。
- 转写只补缺口（11-28）：`ASRPlan.gaps/split/make`（Media.swift）算还没 ASR 的段、按本地素材文件头尾切开；`Sidecar.transcribeGaps` 本地有就 ffmpeg 切、没有才分段下载；`asr/seg_<秒>.span` 记段尾（`loadASR` 读）。单测 + `asr --plan` 在 McUk / 8Eqv 上看过计划、ffmpeg 切 13 秒验过 ✅；**没验证**：app 里真跑一次「本地切 → 转写 → 合并」整条链。
- 空档阈值（11-28）：`CutSegment.tighten`（`Tightening{minGap,pad}`，nil = 4 / 0.5）；`Tighten.gaps/removals/keep` 参数不给就读 `seg.tightening`，所有调用点自动跟着。CLI `cut gaps`，app 块头「剪 N 处」弹出调节。单测 + 快照看过块头 ✅；**没验证**：app 里实际拖阈值时斜纹 / 长度即时刷新的手感，改阈值后送达芬奇。

- 波形 / 频谱卡死（12-01）：`PCM.decode`（Spectrogram.swift）把阻塞的解码循环挪到 GCD 队列、支持取消，`Waveform.compute` 和 `PCM.read` 都走它；app 里频谱不再套 `Task.detached`（取消能传进去），换块取消旧的波形任务。用真实素材复现过卡死（13 个并发读挂住），修后 40 个 + 波形 8 秒读完 ✅；单测 `manyConcurrentReadsDoNotDeadlock`。12-01 重启后在 Fpr4KDb3m2o A 块（24 分钟）开头和 23:07 处看过，频谱、波形都正常 ✅。

- 转写剪辑的块（12-01）：`JobKind.asrCut(id, blocks)` → `ASRPlan.blockRanges`（每块 ±3 秒、重叠合并）→ `transcribeGaps(ranges:)`。入口：转写菜单（标出还剩多少 / 要下载多少）、块头「…」、`asr --cut`、`asr-cut:` 无界面任务。`--plan` 在 Fpr4KDb3m2o 上看过：11 块全部本地切、下载 0 MB ✅；12-01 在 app 里真跑：11 段 ffmpeg 本地切 → ASR → 合并全部成功，0 下载 ✅。转完后块的字幕要在打开时（或 clipkit 读块时）才换成 ASR，换之前切空档还按旧的 YouTube 底稿算（Fpr4KDb3m2o 的 C/D/H–K 一度只切出 0–2 处）。

## 8. 坑（详细的在 README）

- **达芬奇 `AppendToTimeline` 放到当前时间线**，不是脚本拿着的那条；**导入时间线**要用带时间戳的副本 + 按 ID 认新时间线；FCPXML 里的标记 / 标题全丢（标记由脚本加）；达芬奇对象上不存在的方法返回 None。
- 用户的达芬奇项目备份路径指向没接上的盘（`/Volumes/zcan mac/export/Resolve Project Backups`），日志一直报备份失败。
- 代理：这台机器走 127.0.0.1:1082；ffmpeg 只认小写 `http_proxy`，app（launchd）环境只有大写的 → `Sidecar.systemProxyEnv` 补齐。测 app 行为用 `probe:<ID>`，别在终端里模拟。
- 完全磁盘访问权限跟签名走：用自签名证书「ClipKit Local Signing」，重建后身份不变；以前 ad-hoc 签名每次都变、权限被静默作废。重建后可跑 `CLIPKIT_JOB=probe` 确认。
- `cookies.txt` 是登录凭证：只留 YouTube 域、0600、在 .gitignore，绝不上传、不打印。终端里的 cookies.txt 会过期，app 每次现读 Chrome。
- 最低系统 macOS 26（`ToolbarSpacer` 等）；Package.swift 写 `.macOS("26.0")`。
- 快照：视频区域是黑的（AVPlayer 不进 `cacheDisplay`）；拍不出 Liquid Glass 分段控件的选中态；窗口最小 1080×732。
- SwiftUI `List` 在 macOS 上 `scrollTo` 不可靠；`AVPlayerView` 内在尺寸会撑爆布局（用 `FlexiblePlayerView`）；侧栏 `List(.sidebar)` 要显式 `.lineLimit`。
- 用户的数据（cut.json、subs、块）不要擅自删改；不确定是不是自己误操作造成的就先问。

## 9. 下一步候选

1. **Trees Hate You（8EqvMGx7kWI）**：用户最想剪。先定块（现在一块 4:00–27:25 太长）、补转写后半场、下素材、翻译。
2. 翻译流程：agent 按块写中文草稿（`subs set`，带弹幕上下文），用户在块编辑器里逐条审。
3. 前台确认 ⌘E / ⇧⌘E、块内剪切手感（§7 没验证的那些）。
4. 粗筛池的对比表进 app 的体验打磨；多场排序。
5. P6：MCP 服务 + 内嵌 agent 面板。

## 10. BGM 库（12-01 调研完，用户说之后再下载）

声效库已经建好（`素材库/声效`，见 `素材库/README.md`），**BGM 一首都还没下**。调研结论：

**切片圈实际在用什么**：OpenTracks（原 DOVA-SYNDROME，2026-09-15 改名，约 1.9 万首）是事实标准，にじさんじ等切片的简介里最常见；其次是魔王魂（692 首，游戏 / 奇幻多），再次是甘茶の音楽工房（500+ 首，治愈、日常，适合雑談铺底）。B 站熟肉多半沿用同一批。观众耳熟的定番曲大多出自 OpenTracks：「カッツェ」（片尾）、「おやおや？」「野良猫は宇宙を目指した」「少年達の夏休み的なBGM」「Escort」「追いかけっこキャッハー」「うさぎのカフェテリア」、鷹尾まさき的悬疑 / 搞笑曲。

**规约（12-01 读的原文）**：

| 站 | 收益化 | 署名 | 脚本下载 | Content ID |
|---|---|---|---|---|
| OpenTracks | 可以（只限当背景音乐用） | 原则不要 | **禁止 bot 自动收集**；会员 ¥5/月有官方「一括ダウンロード」 | 作者不得登记；照规约用不会被申诉 |
| 魔王魂 | 可以 | 可选（「音楽：魔王魂」） | 规约没禁，但限量：未登录 5 首/天、登录 10 首/天 | 误认领联系魔王魂处理；禁止 AI 学习 / 改编 |
| 甘茶 | 可以 | 可选（「甘茶の音楽工房」） | 没写；禁直链，要走下载页 | 禁止登记 |
| BGMer / Pixabay | 可以 | 不要 | **禁止** | BGMer 不申诉 |
| H/MIX GALLERY | 可以 | 可选 | 有「まとめてダウンロード」 | **曲子登记了 Content ID**，正常用也可能被认领 → 不用 |

共同红线：都禁止把音频文件本身再分发，和声效一样不能把文件夹发给别人。

**定好的方案**（用户还没开始，下载前先问）：
1. OpenTracks 不写爬虫：用户自己开 ¥5/月会员用官方一括下载，或者 agent 出一份「定番曲 + 按用途挑的几十首」清单带链接，用户在浏览器里点下载。会员和付款都是用户自己操作。
2. 甘茶：可以脚本慢速下（全部约 1.2 GB，或只挑雑談 / 日常 / 搞笑一两百首）。
3. 魔王魂：受每日限量，只挑二三十首游戏 / 搞笑 / 紧张的，分几天下。
4. 下好的放 `素材库/BGM/_待分类/<站>/`，沿用 `素材库/_build` 的分类 → 命名 → 试听页 → `powerbin.py` 导进达芬奇共享媒体夹的流程。按切片用途分：雑談铺底、搞笑翻车、紧张危机、温馨感动、开场、片尾、悬疑；统一响度，标出能不能循环；`来源清单.csv` 记来源页和授权。
5. 之后：导出到达芬奇时按字幕时间给 BGM 轨打音量关键帧（有人说话自动压低），先实测达芬奇读不读 FCPXML 里的音量关键帧。
