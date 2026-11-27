# ClipKit · Handoff（2026-11-26）

VTuber（ミリプロ）直播切片翻译的工作台：抓字幕/弹幕/热度 → 找段 → 排块 → ASR 校对 + 中文翻译 → 导出给达芬奇（FCPXML + SRT）。最终剪辑在达芬奇做，ClipKit 只负责到「割点表 + 字幕 + 时间线」为止。

工作流速查在 `README.md`（每次有新发现都要更新它）；架构和分期在 `docs/clipkit-plan.md`；最早的目标文档是 `~/Documents/VTuber 切片翻译 · Handoff.md`。

---

## 1. 制作方针（用户定的，别改）

- 一场直播 → **一个 11–24 分钟合集**，追求「VTuber 切片黄金时代」那种舒服的观感；素材真能撑起两个才拆。**不做 Shorts。**
- 用**少量连续长块**，不切碎；块内空档在达芬奇（或 ClipKit 的「紧缩」导出）里压。
- 一场直播的所有过程文件放进 `streams/<视频ID>/`。
- 省流量：下载素材前先问。

## 2. 界面原则（用户反复强调）

- **宽度不够时，图片和文字绝不被挤掉、截断（…）或拉伸。** 图片一律 16:9，放不下就少放几张/换行/滚动；文字换行或换布局（`ViewThatFits`、`FlowLayout`）。
- 不要 AI slop：不用粗黑体大数字卡片，不加防御性/解释性小字；原生、清楚。
- 输入框用 `SoftField`，按钮用 `.quiet / .quietCompact / .quietProminent`，时间值用 `TimeStepper`（都在 `Styles.swift`），不要用系统默认带框小按钮或 `roundedBorder`。
- 每页都要有画面预览。
- 改完界面用**版面快照**自查（见 §4），1180 / 1440 / 1920 三个宽度都看。

## 3. 现在的样子

app 两页：

- **侦察**：整场胶片条 + 多轨信号（台词密度 / 弹幕 / 笑 / 热度 / 嵌入漂移），轨道上方数字小旗是「候选」（综合打分最高的段，数字=名次，同右侧候选栏）；青色块是已在剪辑里的块。框选 → 下方台词 + 弹幕 + 预览；⌘↩ 加入剪辑；选区和已有块重叠时头部出现该块按钮（点开 / 「…」改范围或另加一块）。右上搜索 = 语义 + 字面，搜台词和弹幕。
- **剪辑**：顶部**成片条**（11-23 晚加，`EpisodeBar`）：每块按紧缩长度占位、11/24 分钟绿线、点块选中、拖动排序、右键菜单，卡片收起时未入片的块显示成「＋ X」按钮；窗口高 <1000 时块卡片默认收起（`@AppStorage("cutCards")` auto/on/off，快照可用启动参数 `-cutCards on` 强制展开）。块编辑器高度不够时时间轴先让（236→最少 200，波形变薄），不再溢出。
  块卡片 = 成片顺序（拖动排序、勾选是否入片、右键删除/在侦察里看）。点卡片，下面是该块编辑器：
  - 块头：标题、入/出（`TimeStepper`，数字上左右拖）、原长→紧缩、备注（自由文字）、**标记**（备注里「H:MM:SS 文本」显示成可点的标记，导出成达芬奇 marker，「＋ 标记此刻」）。
  - 画面 | 右侧上：整块台本（可搜）/ 右侧下：弹幕流。播放/跳转时两边都跟着播放头滚动。
  - 编辑条：起止、日语校对、中文（中文框回车 = 下一条并播放）。
  - **块内剪切**（11-23 晚加，目标：筛选/紧缩在 ClipKit 里比在达芬奇里更直观）：自动空档（灰斜纹）、手动剪切（红斜纹）、留着的空档（虚线框）画在时间轴和概览条上；点「剪/留」小签切换，⇧ 拖剪一段，X 剪/恢复选中句；「跳过剪掉的」播放 = 成片样子。存在 `CutSegment.cuts / kept`（可选字段，旧 cut.json 照读），`Tighten.removals` 是唯一来源，`keep / estimate / Timeline.clips / FCPXML 标记` 都走它。
  - 时间轴：顶部**整块胶片条**（11-23 晚改，原来是 16px 概览条）：故事板帧铺满整块 ± 4%，剪切压暗、标记黄旗、入出蓝线可拖、白框=当前视图；点/拖=播放头+视图跳过去。时间轴总高仍 236（频谱 64→56，波形让出高度），1180 宽不溢出、标尺、频谱、波形、字幕块（文字在块上方，放得下才显示）。点块=选中（不挪），拖边改起止（吸附），⌥拖整体平移，空白拖=平移视图，蓝色「入/出」把手直接拖块的入出点。
- 工具栏：长度仪表（原长 → 紧缩估算，目标 11–24 分钟）、**成片**（把块按完整/紧缩拼成 AVComposition 直接播，带字幕）、下载素材、导出到达芬奇（⌘E）、转写菜单、任务队列。
- 设置 › 来源：YouTube 登录用「Chrome 的登录状态」（`--cookies-from-browser chrome`，每次现读），2026-11-23 测试通过（钥匙串弹窗要用户点「始终允许」）。

## 4. 怎么跑

```bash
# 构建 + 打包（app 在 ClipKit/build/ClipKit.app，里面带 CLI：Contents/MacOS/clipkit-cli）
cd ClipKit && scripts/make-app.sh
open ClipKit/build/ClipKit.app

# 测试（39 个，全过）
cd ClipKit && swift test

# 版面快照：每页 × 1180/1440/1920 各一张 PNG，拍完自动退出；锁屏也能用
CLIPKIT_SNAPSHOT=/tmp/snap CLIPKIT_SNAPSHOT_STREAM=8Me2smZujGY ClipKit/build/ClipKit.app/Contents/MacOS/ClipKit
```

- 快照里视频区域是黑的（AVPlayer 不进 `cacheDisplay`），不是 bug。快照目录下 `sizes.txt` 记录窗口尺寸。
- 窗口最小 1080×732；快照请求低于这个高度会被弹回默认尺寸，所以最窄只拍 1180。
- CLI：`clipkit-cli add|cookies|asr|embed|search|cut (show/import/add/toggle/fetch/export)|subs (show/export/wave/spectro)|list|digest|window|peaks|triage|comments`。粗筛（只用字幕 + 弹幕 + 评论）用 `triage`，见 README「①½ 粗筛」。导出给 agent 看的精简结果优先用 `digest` / `cut show`。
- Python 边车：`.venv`（uv，Python 3.12）里有 mlx-qwen3-asr、yt-dlp（`--js-runtimes node`）；ffmpeg 系统装。模型已缓存时脚本自动 `HF_HUB_OFFLINE`。

## 5. 代码地图（`ClipKit/`，Swift 6150 行）

**ClipCore**（纯逻辑，CLI 和 app 共用）

| 文件 | 内容 |
|---|---|
| Model / Parsers / Store | 数据结构；VTT（滚动去重）/SRT/live chat 解析；`Library`、`StreamData`（ASR 覆盖处替换 YouTube 字幕） |
| Signals / Digest / Embeddings / Search | 每分钟信号与候选峰；L0/L1/L2 摘要；NLContextualEmbedding 嵌入+漂移；语义+字面混合搜索 |
| Sidecar / Jobs | 调 Python/yt-dlp，`@@ ` JSON 进度协议，失败分类（登录/bot 检查） |
| Cut / Media / Tighten | 割点表；素材清单 + 下载计划（ffprobe 校验时长）；空档检测、紧缩区间、备注标记 `noteMarks / splitNote / joinNote` |
| Export / Subtitles / Preview | 时间线片段 → FCPXML 1.9（完整 + 紧缩）+ SRT；字幕文档（asr/ja/zh，`subs/<块>.json`；`adoptASR`：后跑的 ASR 只替换没校对、没翻译的句子）；成片预览 AVComposition |
| Storyboard / Waveform / Spectrogram | YouTube 故事板缩略图；波形峰值缓存；vDSP 频谱 |

**ClipKitApp**（SwiftUI）

| 文件 | 内容 |
|---|---|
| AppModel / CutModel / JobQueue | 全局状态（`workspace` 只有 scout/cut）、割点表编辑、串行任务队列；`cutSelection` 变化会打开对应块的字幕编辑器 |
| ScoutView / Sidebar / JobsView / SettingsView | 侦察页、侧栏、任务、设置 |
| CutView | 块卡片（自适应宽度 124–184，放不下才横滚） |
| SubtitleView / SubtitleModel / SubtitleTimeline | 块编辑器（按窗口实际高度分配各区）、编辑器状态与撤销、时间轴 NSView |
| CutPreviewView / Player / Thumbnails | 成片预览；`FlexiblePlayerView`（去掉 AVPlayerView 内在尺寸）；胶片条/FrameView |
| Styles | `QuietButtonStyle`、`SoftField`、`TimeStepper`、`FlowLayout` |
| Snapshots | `CLIPKIT_SNAPSHOT` 版面自检 |

## 6. 数据现状

- **`streams/8Me2smZujGY/`（畑作り，6:22:11）**：整场 ASR（13 段）；`cut.json` 7 块，用户排的顺序 **A C B D E F G**（A 鹿なのにワンニャン / C 出汁巻き卵 / B 「綺麗な声」/ D お馬さん前篇 / E お馬さん后篇 / F 明日のおはよう / G 四時）；**7 块素材全部下载并校验时长**（`video/cut_*.mp4`，3.5 GB）；`export/` 里有完整版（53:27）和紧缩版（32:07，166 片段）的 FCPXML + SRT（导出于 11-23 17:23，晚于 cut.json 最后修改；之后再改顺序/标记要重新 ⌘E）。`subs/` 里 7 块都有字幕初稿（A 69 条），还没有一条校对或中文。
- **`streams/McUkLff3U8U/`（橋作り）**：YouTube 字幕 + 3 段 ASR；用户自己加的块 A（1:20–1:44）、B（3:07–3:25）；没下素材。
- `video/ep01_horse.mp4`（870 MB，旧的、截断在 13:45）已无用，可以删——**删前问用户**。

## 7. 已验证 / 未验证

已验证：构建、27 个测试、版面快照（三宽度）、Chrome 登录、B–G 下载与时长、FCPXML xmllint、成片预览拼接长度 = 导出时间线、台本/弹幕在跳转后跟随。

**未验证（需要用户在前台试）**：
- 成片条的拖动排序 / 右键菜单（快照验证不了）。
- 块内剪切的实际手感：点小签、⇧ 拖、X、播放时跳过（快照里画面验证过，交互没在前台点过）。
- 借鉴 FlowDown（11-24）：依赖加了 ListViewKit 4.7+ 和 Litext 3.6+（都是 MIT，会带上 DisplayLink）。`LineList.swift` 是台本 / 弹幕两栏的 NSViewRepresentable：内容按 `version` 变了才 `apply`，高亮只改可见行（`visibleRowViews`），跟随用 `scrollToRow(.middle/.bottom)`，用户在滚（`isUserInteractingWithScroll`）就不抢；第一次没尺寸时先记下，排版后再跳（`FollowListView`）。时间轴 `mouseDragged` 攒到 `CADisplayLink`（`NSView.displayLink`）每帧处理一次（FlowDown AGENTS.md 的 UI 规则）。数字滚动用的是 SwiftUI 自带的 `.contentTransition(.numericText)`，没引 GlyphixTextFx。没引：MarkdownView / ChatClientKit（app 里还没有 AI 生成文字的地方）、ColorfulX（装饰，不合「不要 AI 味」）。测试版 app 里点过：点台本行选中、播放时两栏跟随和高亮正常；快照（cacheDisplay）里动画滚动来不及完成，台本可能停在选中行而不是播放头那句，不是 bug。
- 侦察页列表也换成 `LineList`（11-24）：`LineItem` 加了 `bar`（YouTube 竖条）、`lead`（候选名次 + 时刻）、`meter`（搜索相关度）；行支持悬停回调。`AppModel.playerTime`（预览播放器 0.25 秒一次的时间观察）+ `seekOrPlay`；`ScoutKeys` 管 ↑↓ / 空格（文字框、侧边栏列表有焦点时不拦）。ListViewKit 是聊天列表的脾气：变矮时会把内容钉在底边，内容不满一屏时会跳到末尾——`FollowListView` 用 `pinTop`（在 `layoutContent` 里）把从头读的列表留在顶上，用户滚过才放开。实机只在测试版里点到一半（你在用那个窗口），点台词起播、↑↓、空格的接线没完整验证。
- 侦察「声」轨（11-23 加）：`Loudness`（ClipCore/Loudness.swift）每秒 RMS → 减去 max(±5 分钟中位数, ±30 秒中位数) → 每分钟取最大值，`Signals.compute(loudness:)` 以 0.5 权重进综合分；不传 loudness 时和以前完全一样（Python 对照测试不受影响）。阈值 15 dB、权重 0.5 是对着 8Me2smZujGY 一场调的，别的场次没验证。
- agent 协作（11-24 加）：CLI `subs show --tsv/--all`（带编号）、`subs set`（按编号写 zh / `--ja`，默认不覆盖有内容的句子，`SubtitleDoc.apply` + `parseNumbered` 有单测；注意 Swift 里 "\r\n" 是一个字符，按 "\n" 拆不开，所以用 `.newlines`）、`cut set`（改入出点 / 标题 / 备注）、`peaks` 带原因和所在块。`Cut.save` / `SubtitleDoc.save` 改成 `.atomic`。`reloadCutIfChangedOnDisk`：文件在但解码失败时保留内存里的表、另存 `cut.json.broken`、`jobError` 提示（以前会换成空表，下一次编辑就写回空表）。字幕外部改动进撤销栈并提示。这些都在暂存副本上用 CLI 跑过；app 里的外部重载提示和坏 cut.json 提示没在 app 里实际触发过。
- 签名（11-24）：login 钥匙串里有自签名代码签名证书「ClipKit Local Signing」（`find-identity` 显示 CSSMERR_TP_NOT_TRUSTED，但 codesign 能用、DR 按证书指纹，够 TCC 认），`make-app.sh` 优先用它。以前 ad-hoc 签名每次构建身份都变，完全磁盘访问权限被静默作废、读 Chrome 不再弹窗（yt-dlp 报「could not find chrome cookies database」）。块 A 素材已补下（`cut_00493_00783.mp4`，290 秒），旧的 `cut_00495_00775.mp4` 还在，删前问用户。现在 33 个测试全过。
- 切页（11-24 重做）：`PageStack`（ClipKitApp.swift）是 NSViewRepresentable，两页各一个 `NSHostingView`（`sizingOptions = []`，剪辑页第一次去才建），切换只翻 `isHidden`，照 FlowDown `ChatView.use(conversation:)`。用 `SwitchBench`（`CLIPKIT_BENCH_SWITCH`）量过（release，120 Hz，空闲帧间隔 6.8 ms）：原来 ZStack + 淡入每次切换第一帧 ~104 ms；逐项拆开：整页翻 `allowsHitTesting` ≈ 32 ms、工具栏按页增减按钮 ≈ 17 ms、淡入 ≈ 10–25 ms、zIndex ≈ 10 ms、didSet 里的副作用 ≈ 10 ms。现在第一帧 ~14–45 ms（平均 ~28），剩下的是被翻出来那页的 AppKit 布局；第一次去剪辑页 ~190 ms（建页面）。副作用（停播、交焦点、`subs.open`）挪到 `afterSwitch`，下一轮 runloop 做。没在前台手感上确认过。
- 译文草稿（11-24）：`SubCue.draft: Bool?`（可选，旧文件照读）。`subs set` 写的都标草稿；可覆盖空句和草稿，人写过/确认过的要 `--overwrite`。app 里改 ja / zh 清掉草稿标记，中文框回车（`advance`）确认；台本里草稿译文用 `Palette.draft`（systemIndigo），块头「待审 N」→ `selectNextDraft`。在暂存副本上用块 B 跑过整套（20 句草稿 → 快照里显示正确）；真实数据：11-24 块 B 写进了 20 句中文草稿（待用户审），其他块还没有译文。
- 两页常驻（11-24 加）：ContentView 用 ZStack 叠侦察 / 剪辑（剪辑页第一次去才建），`pageVisible` 控制透明度 + 点击，淡入（见上一条）。`workspace.didSet`：交出第一响应者、停离开那页的播放（`stopPlayer` / `subs.pause` / `cutPreview.stop`）、进剪辑页时 `subs.open`（以前靠 onAppear，现在只触发一次）。`EdgeNudgeKeys` 加了只在剪辑页生效的守卫（不然侦察页按 ⌃− 会改字幕）。快照看过两页；淡入淡出的手感没在前台看过。
- 打开块时自动换上后跑的 ASR（11-24 加）：规则在 `SubtitleDoc.adoptASR`（有单测）；对现有 9 个真实块空跑过，都是 0 句（初稿本来就是 ASR 的，不会误换）。「真的换了 N 句」的提示条和 ⌘Z 只在单测层面验证，没在 app 里实际触发过。
- ⌃−/⌃=/⇧−/⇧= 调播放头处台词起止（11-23 加）：作用于哪一句的规则在 `SubtitleDoc.edgeTarget`（有单测）；按键接线（SubtitleView 的 `EdgeNudgeKeys`，NSEvent 本地监听，keyCode 27/24）没在前台按过——后台自动化发不出 ⌃/⇧ 组合键。
- 时间轴 mouseDown 加了 `bounds.contains` 守卫：窗口外/原点的合成点击曾把播放头跳到别处。
- 达芬奇实际导入 `8Me2smZujGY_cut(.tight).fcpxml`。
- 真实连续播放时台本/弹幕跟随的流畅度；时间轴各种拖拽手感；`TimeStepper` 拖动；中文框回车在前台的行为（菜单路径验证过）。
- 字幕翻译还一条没做。

## 8. 已知小问题 / 坑

- （11-26）完全磁盘访问权限：签名证书「ClipKit Local Signing」已设为代码签名受信任（`security add-trusted-cert -p codeSign`，用户输了密码）；但真正修好的是用户在列表里删掉旧条目、重新拖入当前的 ClipKit.app。之后重建应该不用再给（同一证书）——下次重建后先跑 `CLIPKIT_JOB=probe` 确认。yt-dlp 只抓评论时要带 `--ignore-no-formats-error`，否则格式报错让整个命令失败。
- 无界面跑联网任务：`open -n -g ClipKit/build/ClipKit.app --env CLIPKIT_JOB=comments:ID1,ID2 --env CLIPKIT_JOB_LOG=/tmp/job.log`（`CLIPKIT_JOB=probe` 查权限）。必须用 `open` 启动，app 才用自己的权限。

- （11-26）最低系统改成 macOS 26（工具栏用了 `ToolbarSpacer` / `sharedBackgroundVisibility`）。Package.swift 的 tools-version 6.0 没有 `.v26`，写成 `.macOS("26.0")`。
- 工具栏的 侦察/剪辑 是两个文字标签（⌘1 / ⌘2），不是分段胶囊——用户嫌胶囊丑。离屏快照拍不出 Liquid Glass 分段控件的选中态（只有一团白），别被骗。
- 图标：`ClipKit/Resources/ClipKit.icon`（Icon Composer 文档：两层 SVG + icon.json），make-app.sh 用 actool 编成 Assets.car + icns。预览：`ictool ClipKit.icon --export-image --platform macOS --rendition Default|Dark|ClearLight …`（在 Icon Composer.app/Contents/Executables）。

- （已修）紧缩估算现在就是 `keep` 区间之和，和导出一致（32:07）。
- 版面快照：app 先从当前目录往上找 `streams/`，找不到才看 `CLIPKIT_ROOT`。要用副本数据拍快照，得在副本根目录里运行。
- 1440 宽窗口下工具栏搜索框会缩成图标（macOS 原生行为）。
- （已做）块卡片可折叠，900 高窗口里台本区现在有五行左右。
- `SoftField` 绑定备注自由文字时会 trim 首尾空格（`splitNote/joinNote` 的归一化）。
- SwiftUI `List` 在 macOS 上 `scrollTo` 不可靠 → 需要跟随滚动的列表用 `ScrollView + LazyVStack`。
- `AVPlayerView` 默认内在尺寸 = 视频原尺寸，会撑爆布局 → 用 `FlexiblePlayerView`。
- 侧栏 `List(.sidebar)` 默认单行，要显式 `.lineLimit(n)`。
- Claude 自己的终端读不了 Chrome cookie（macOS TCC）；app 里可以。`cookies.txt` 是登录凭证：只留 YouTube 域、0600、在 .gitignore，绝不上传。用户 Downloads 里还有旧 cookie 文件（含全站），建议他删。
- 用户的数据（cut.json、subs、块）不要擅自删改；不确定是不是自己误操作造成的就先问。

## 8½. 粗筛页（11-26 晚）
- 三个工作区：粗筛 · 侦察 · 剪辑（⌘1/2/3）。粗筛页 = TriagePage.swift + PoolModel.swift（后台并发算 Triage，按 src 目录 mtime 缓存）。
- 侦察页右栏（候选）改成实底：macOS 26 的检查器默认是玻璃，会透出底下的东西染色（用户看到过一大块橙色报错透上来）。
- 报错：Sidecar.Failure.failed 的描述只留 ERROR 行；完整输出存 JobItem.fullLog，任务列表里展开。侦察（scout）补了 `--ignore-no-formats-error`（之前 McUkLff3U8U 侦察时报 Requested format is not available）。侧栏报错限高 120 滚动。
- 没验证：批量 scan 20 场还在跑（聊天回放约 14 秒一片，很慢）；池里多场时的表格排序、转成侦察的全流程没在真窗口点过。

## 8¾. 送进达芬奇（11-26 晚，实测）
- 新 `ClipCore/ResolveBridge.swift`：系统 python3 跑内嵌脚本，经 fusionscript 连达芬奇（用户是 Studio 19.1.3，外部脚本已开）。`cut export --resolve`；app ⌘E 在达芬奇开着时自动送。
- 导出多写 `<base>.markers.json`（成片时间的标记），脚本据此 AddMarker。坑见 README「送进达芬奇」。
- 达芬奇里留了测试项目「ClipKit 导入测试 1126 默认」「ClipKit 导入测试 1126 24p」，没删（等用户决定）。
- 中日字幕三种模式（`SubtitleMode` zh / both / tracks，设置页「达芬奇」、CLI `--subs`）。tracks = V2 日语、V3 中文的 Text+ 片段（媒体池 Text+ 当模板 + AppendToTimeline），模板第一次要用户拖进媒体池，之后缓存在 `resolve/ClipKit Text+.drb` 自动导入。11-27 在新建项目里实测：完整 / 紧缩两版 676/676 句起止帧和轨道全对，标记全对，字形正常。没测：Text+ 片段的渲染输出、app 里 ⌘E 这条路径。
- agent 用的达芬奇命令：`clipkit resolve status`、`resolve still`（`ExportCurrentFrameAsStill` + 播放头下每条轨的文字），`cut export --resolve --json`。`ResolveBridge.run` 是通用的「Python 正文 + JSON 计划 → REPORT 一行 JSON」，新功能照这个加。11-27 只用 CLI 走过一遍：status → export --json（676/676）→ still 看图，全对。
- 和粗剪不是联动的：每次送都是按当时的 cut.json + 字幕新建时间线。改了**字幕**用 ⇧⌘E / `cut refresh` 原地刷新（Text+ 逐句比对、保留样式；字幕轨整条换）；改了**割点**要 ⌘E 重送（refresh 会比对 V1，对不上就跳过）。app 里 ⇧⌘E 没在真窗口点过，CLI 全测过。
- 导入时间线改成总导入带时间戳的副本 + 按 ID 认新时间线（原来的「先导入、重名再换名重试」在同一连接里会连环失败，还会把东西加到当前打开的旧时间线上）。
- 渲染 + 切点爆音检查做过（没问题）；默认字幕样式白字无描边要用户自己设一次。
- 没验证：app 里按 ⌘E 的那条路径没在真窗口点过（和命令行共用 ResolveBridge）；紧缩版切点在静音里，实测无爆音（手动 X 剪掉的切点可能在说话中间）；没测达芬奇免费版（没有外部脚本，会退回访达）。

## 8⅞. 剪辑页减输入框（11-26 晚，用户嫌标签 / 备注鸡肋、输入框太多）
- 用户随后明确：备注「之后可能永远用不到，最多留一个入口」→ 只剩「…› 备注…」；标记没有任何按钮，只有胶片条黄旗 + F 键（粗筛「+」和 agent 的 `cut set --add-note` 会自动带标记）。
- 块头从三行（标题 / 入出点 + 备注框 / 标记条）收成一行；备注框去掉（「…› 备注…」弹出，标题旁图标悬停看）；标记条去掉（只剩胶片条黄旗，F / 播放条「标记此刻」切换）；台本搜索框收成小标题 + 放大镜（⌘F）。
- SoftField 加 `quiet`（平时像文字）；TimeStepper 平时不画底色（读数不像控件）。数据格式没变。
- 没验证：只看了离屏快照；F 键、备注弹窗、⌘F 没在真窗口按过。入 / 出之间那段空白是 ‹ › 预留的位置，还可以再收。

## 9. 下一步候选

0. （11-26）粗筛已进侦察页（「粗筛」轨 + 候选段 + 候选栏的「为什么」，`LoadedStream.make`）。还没做：多场对比表进 app（侧栏按「反应峰谷比」排序）、候选段一键变成剪辑块。
0. （11-26）批量粗筛：`clipkit scan`（Pool.swift）→ 粗筛池 `triage/`，只抓文字并精简（约 19 倍）；`add` 从池里复制。app 无界面 `CLIPKIT_JOB=scan:…`。还没在真实批量上跑过（要联网，先问）；池子还没有 app 界面（对比表只在 CLI）。

1. 用户在达芬奇里导入紧缩版时间线，看标记/字幕是否对位；按反馈调导出。
2. 翻译流程：LLM 中文初稿（按块，带上下文和弹幕），人在块编辑器里逐条校。
3. P6：MCP 服务 + 内嵌 agent 面板（让 agent 读 digest / 改 cut / 写译稿）。
4. 块卡片行可折叠、长度估算统一、法语 CC（后期）。
- （11-27）yt-dlp 稳健性：①「Requested format is not available」= YouTube 改了 n 验证、旧 yt-dlp 只拿到缩略图 → 自动识别（`Failure.outdated`），用 uv 升级 yt-dlp + yt-dlp-ejs 后重试一次（6 小时节流），`clipkit ytdlp --update/--check <ID>`；② app 分段下载超时 = ffmpeg 只认小写 `http_proxy`，app 环境里只有大写的 → `Sidecar.systemProxyEnv` 补齐大小写（`CLIPKIT_JOB=probe:<ID>` 在 app 环境里实测通过） + 网络错误重试 3 次（`Failure.network`、`retryingNetwork`）+ ffmpeg 重连参数。已用 CLI 在去掉代理变量的环境下验证（降级→自动升级取到直链；20 秒分段下载成功）；app 里还没点过。
- （11-28）切空档改成按块的字幕算（`ClipCore/Speech.swift`），达芬奇实测通过（测试项目「ClipKit 测试 1128」留在达芬奇里，没删）。app 记住上次的场次 / 页面 / 块，后台点侧栏验证过恢复和记录。ASR 重叠时只用最新文件。
