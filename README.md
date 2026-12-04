# 切片工作流速查

> 规划和背景见 `~/Documents/VTuber 切片翻译 · Handoff.md`。这里只记「怎么做」，随实践更新。
> 所有命令都在仓库根目录下运行。

## 制作方针

- **一场直播 → 一个高光合集，11–24 分钟**，时长由素材决定。只有素材真的撑得起两期，才拆开。
- **观感目标是「VTuber 切片黄金时代」的舒服节奏**：笑点要保留来龙去脉（铺垫 → 爆点 → 反应的余韵 → 补刀），不要为了压时长剪得太碎。要剪的是没人说话的移动、重复操作和寒暄，不是情绪的缓冲。
- **不做 Shorts。** 短小的笑点不单独发，都并进合集。
- 合集的结构：找全场最强的一条主线做骨架（比如「驯马 → 迷路 → 回家」），其余高光按时间顺序穿插进去。
- 一场直播的所有过程文件都放在 `streams/<视频ID>/` 一个文件夹里。

## 流程总览

```
直播链接
  │ ① scout.py        侦察整场：字幕 + 弹幕 + 热度 → 三轨图、候选高光
  │ ② asr_full.py     整场转写（没有 YouTube 字幕，或要通读整场挑合集时）
  │ ③ 挑高光           读 merged.md / timeline.md / peaks.md（交给 Claude），排出 12 分钟割点表 cut.md
  │ ④ fetch.py        下载要用的视频片段
  │ ⑤ transcribe.py   对剪好的片段出精确日语 SRT
  │ ⑥ 校对 → 翻译 → 字幕轻预览微调 → 达芬奇
  ▼
成品
```

## 一场直播的文件夹

```
streams/<视频ID>/
├── heatmap.html   三轨图：台词密度 / 重播热度 / 弹幕数量，悬停看字幕，点击跳到 YouTube
├── peaks.md       综合分最高的时段，附前后字幕和弹幕原文
├── timeline.md    整场每分钟一行（YouTube 字幕 + 弹幕统计）
├── merged.md      ASR 台词 + 弹幕按整场时间穿插的通读稿（② 生成）
├── cut.md         割点表（③ 写）
├── context.txt    这场的偏置词（≤5 个）
├── src/           YouTube 原始数据：info.json / 字幕 vtt / live_chat.json
├── audio/         full.m4a（整场音频）+ part_<秒>.m4a（30 分钟分段）
├── asr/           part_<起始秒>.ja.srt 等（整场分段）；补的单段用 seg_<起始秒>
└── video/         下载的视频片段
```

## ① 侦察

```bash
.venv/bin/python scout.py "直播链接" --cookies cookies.txt
```

- `--no-chat`：不下载聊天回放（长直播的聊天记录可能很大）
- `--reuse`：已经下载过的场次，不联网，直接重新计算和出图

**怎么读信号**
- 三条轨道同时冒尖的地方最值得看。
- 弹幕高、台词低：多半是游戏画面出了事，要看画面才能判断。
- 观众少的场次（弹幕每分钟个位数）也能用，看相对高峰就行。
- 弹幕里的反应会连成故事线（比如「速いなこの子」→「お馬さん落下死の危機！」），顺着它能找到合集的骨架。
- 热度曲线要等存档有一定播放量才会出现，新存档常常没有。
- 超长直播（6 小时以上）YouTube 常常不生成自动字幕。

## ①½ 粗筛（clipkit triage，只看文字，不下视频）

```bash
clipkit triage                      # 全部已侦察的场次：先一张对比表，再每场的候选段和高光
clipkit triage ID1 ID2 --brief      # 只要对比表 + 候选段
clipkit triage ID --json            # 给 agent / 脚本
clipkit comments ID                 # 抓评论（热门前 3000 条，纯文字）→ src/comments.info.json（联网，先问）
clipkit add 链接 --comments          # 侦察时顺便抓评论
```

**批量粗筛（不下视频、和侦察分开）**
```bash
clipkit scan <频道链接> --latest 30 --dry-run   # 先看要抓哪些（列表不用登录）
clipkit scan <频道链接 / 视频链接 / ID …> --latest 30   # 抓文字进粗筛池 triage/，抓完出对比表
clipkit triage --pool                          # 只排粗筛池
clipkit add <ID>                               # 看中了转成正式侦察：字幕 / 聊天 / 评论从池里复制，不重下
```
- 粗筛池 `triage/<ID>/src/` 和 `streams/` 一样的结构，但 app 侧栏不显示，整个删掉也无妨。
- 每场抓完立刻精简：info 只留标题 / 时长 / 热度 / 简介 / 章节 / 评论文字，聊天转成 `chat.tsv`，滚动字幕去重重写。McUkLff3U8U（4.5 小时）4.9 MB → 250 KB，粗筛结果不变。
- 抓的时候要 YouTube 登录：终端里报 not a bot 就让 app 跑：`open -n -g ClipKit/build/ClipKit.app --env CLIPKIT_JOB='scan:<频道或ID>' --env CLIPKIT_JOB_LATEST=30 --env CLIPKIT_JOB_LOG=/tmp/scan.log`，跑完 `clipkit triage --pool`。
- 频道主页链接自动换成 `/streams`（只取直播存档）；`@名字` 要和 YouTube 上一致（鹿乃まほろ是 `@Kano_`）。

三个信道，30 秒一格，每轨都是「相对前后 10 分钟」的稳健 z 分数（中位数 / MAD），再加权：
- **弹幕**：量、发言人数、反应词比例（笑 / 可爱 / 惊 / 称赞）、刷屏（重复率）、突变（字符二元组相对前 5 分钟的交叉熵）、罕见（整场字符 3-gram 模型留一法 bits/字）、SC。
- **字幕**：语速；话题切换（前后 2 分钟 TF-IDF 余弦距离，只用来吸候选段的切点）。
- **交叉**：复读台词（弹幕里出现主播刚说过的词）、念弹幕（主播的台词在 2–14 秒前的弹幕里出现过）。
- **评论**：时间戳点名（赞数加权，≥5 个时间戳的目录型评论降权）；没写时间戳的，用内容词 IDF 覆盖率对到唯一一处才算。
- 候选段：枚举 11–24 分钟窗口，价值 = 段内正分 / √分钟，贪心挑 3 段不重叠的；起止点吸到章节 → 台词空档 → 话题切换。

**粗筛页（⌘1，和侦察分开）**：粗筛池 triage/ 和已侦察的每场一行（日期、标题、时长、弹幕/分 中位/p95、峰谷比、评论数），点列头排序，默认按峰谷比。右栏是选中那场的候选段和高光；池里的场次点「转成侦察」（字幕/聊天/评论从池里复制，只重抓元数据），已侦察的点段或高光直接跳到侦察页选中。顶上粘频道或直播链接回车 = 排一个粗筛任务（只抓文字）。「清空池」只删 triage/，不碰 streams/。
- 聊天回放是按片段抓的，实测约 14 秒一片，长场次一场要十几分钟以上；批量粗筛放着跑就行。
- 频道列表会跳过还没开播的待机室 / 常驻杂谈框（is_upcoming）和正在直播的：它们没有回放，聊天是几周的待机室留言，yt-dlp 会爬几个小时（11-26 卡在 N9cuK9dWtm4「わんわんにゃんにゃんコレクション」一小时只拿到 5 条）。
- 失败提示只显示 yt-dlp 的 ERROR 行摘要，完整输出在任务列表里「完整输出」展开。

**在 app 里**：侦察页最上面一条「粗筛」轨（候选段标签旁的橙色「+」一键加成剪辑块：用吸附后的精确起止，段里的峰写进标记；已被某块盖住大半的显示「已在 X」）（橙线 = 每分钟较高那格的正分），橙色方括号是 11–24 分钟候选段，点「段 N」标签选中整段。顶上的数字小旗和右边候选栏都按粗筛排名，候选栏每条第一行写着为什么（反应词 85% · 复读台词 33% · 弹幕 32/分），下面是台词和刷得最多的弹幕。没有弹幕的场次退回旧的分钟级综合分。

**怎么读**
- 弹幕延迟按复读台词自动估（两场都是 17–18 秒），不用手调。负延迟方向复读更多 = 主播在念弹幕，这是 雑談 的常态。
- 有 ≥5 个评论时间戳时会输出检验：拿「不看评论」的分数算 AUC 和峰命中率（对比峰整体随机平移）。小频道评论少，多半没有。
- 对比表的「反应峰谷比」（反应词每分钟 p95 / 中位数）可以跨场比，用来先挑哪场值得看；段密度是场内相对值，不能跨场比。
- 评论是加分项（每条 ≈ 1 + ln(1+赞)，封顶 4，×0.35 加到综合分上），不进平均：小频道评论少，进分母会把整场拉低。
- 没写时间戳的评论只在「去掉寒暄后的内容词」唯一对上一处时才算，开头 / 结尾 5 分钟不对（结尾弹幕全是お疲れ様，一对就对到片尾）。
- 实测评论（11-26）：两场各 13–14 条，全是「おつかの / 楽しかった」式的总结，没有一个时间戳，也对不上具体时刻——这个频道评论信道基本没信息，检验（AUC）也做不了。大频道再看。
- **抓评论要用 app 的登录**：终端里的 clipkit 读不了 Chrome（macOS 隐私保护），会被 YouTube 拦成「not a bot」。让 app 无界面跑：`open -n -g ClipKit/build/ClipKit.app --env CLIPKIT_JOB=comments:ID1,ID2 --env CLIPKIT_JOB_LOG=/tmp/job.log`；或 app 里「转写 › 抓评论」。权限自检：`CLIPKIT_JOB=probe`。
- 实测（8Me2smZujGY，已手工剪过）：前 10 个峰有 6 个落在手选的块里（块只占全场 14%）；3 个候选段里两段几乎就是块 C、块 D。块 A（08:18）没抓到。

- 11-27 踩坑：终端里的 `clipkit scan` 用的是 `cookies.txt`，过期了 yt-dlp **不报错**——聊天和评论照样抓得到，但播放页拿不到（没有时长、没有自动字幕），粗筛结果全是残的。现在抓完一场先查 info 里有没有时长，没有就删掉这场、按登录过期报错。遇到这个就照帮助里的办法让 app 无界面跑（读 Chrome 的登录）。

## ② 整场转写

```bash
.venv/bin/python asr_full.py streams/<ID> --cookies cookies.txt --context streams/<ID>/context.txt
```

下载整场音频 → 切成 30 分钟一段 → 逐段转写 → 生成 `merged.md`。中断后重跑会跳过已转好的段落。

**只转没转过的（11-28）**：「转写选区」「整场转写」和 `clipkit asr` 都只转还没有 ASR 的时段。已转的跳过；两段之间不到 4 秒的缝不转；本地已有视频片段或 `audio/full.m4a` 的时段用 ffmpeg 直接切音频（不花流量）；剩下的才用 yt-dlp 分段下载那一小段，太长的切成 30 分钟一段。一场一点 ASR 都没有、本地也没素材时，「整场转写」才走原来的 `asr_full.py`（下整场音频）。每段转完写 `asr/seg_<秒>.span` 记段尾，段尾静音不会被当成缺口再下。先看会下多少：`$K asr <ID> [--from … --to …] --plan`（列每段是本地切还是下载、要下多少 MB）。

**转写剪辑里的块（12-01）**：工具栏「转写」菜单第一项 / 菜单栏「转写 › 转写剪辑里的块」，菜单上直接写还剩多少要转、要不要下载；剪辑页块头「…」里「转写这一块」。范围是每块前后各多 3 秒（句子常跨过入出点），一样只补没转过的、本地有素材就切。命令行 `$K asr <ID> --cut [--blocks A,D] [--plan]`；无界面 `CLIPKIT_JOB=asr-cut:<ID>[:A,D]`。

**几段 ASR 重叠**（11-28）：先转了一小段、后来又转了覆盖它的一大段，以前两份都读进来，同一句出现两遍；现在重叠部分只用最新的那个文件（按修改时间），旧文件只留没被覆盖的台词。想换回旧的那份，`touch` 一下它。

**内存**（11-27 实测，16 GB Mac mini）：转写吃的是 GPU，不是 CPU（12 分钟音频 71 秒，CPU 时间只有 7 秒）。峰值内存和音频长短无关（1 / 5 / 12 分钟都一样）：两个模型常驻约 5.5 GB，MLX 再把用过的显存留作缓存，峰值 11.9 GB，别的程序一开就挤进 swap，看起来像卡在「抽音轨」。`transcribe.py` 现在 `mx.set_cache_limit(1 GB)`（环境变量 `CLIPKIT_MLX_CACHE_GB` 可调），峰值 9.0 GB，文字完全一样、速度不变。另外加载模型 + 第一块那十几秒以前没有进度（界面一直停在「抽音轨」），现在单独显示「加载模型、识别第一块」。还卡的话先看 `sysctl vm.swapusage` 和达芬奇有没有开着（它也吃好几 GB）。

11-28 用 Trees Hate You（8EqvMGx7kWI）前 30 分钟（整场转写每段就是这么长）复测，都在 app 环境里（无界面 `asr:` 任务）或直接跑 `transcribe.py`：

| 情况 | 用时 | 峰值内存 | swap | 结果 |
|---|---|---|---|---|
| app 里下载 + 转写（`asr:8EqvMGx7kWI:0-1800`） | 下载约 1.5 分钟 + 转写约 3 分钟 | — | +0.9 GB，空闲最低 21% | 437 条字幕 |
| 只转写，不开达芬奇 | 161 秒 | 9.2 GB | — | 436 条 |
| 只转写，达芬奇开着空项目（1.2 GB） | 191 秒（+18%） | 9.2 GB | +0.8 GB，空闲最低 22% | 和上面逐字一样 |

峰值和长度无关（12 分钟 9.0 GB、30 分钟 9.2 GB）。达芬奇开着只是慢一点，不会卡死；没测达芬奇里正在播 / 渲染 1080p60 素材的时候。

视频分段下载（割点片段）：`CLIPKIT_JOB=probe:<ID>` 现在也照「下载割点片段」的参数下 10 秒视频（`Sidecar.videoArgs`，和 `fetchCut` 共用）。11-28 实测 1920×1080 60 fps、10.00 秒、2.8 MB；中途代理（MacPacket）拒绝连接了几次，ffmpeg 的断线重连接上后照样下完。

**实测（M4，Qwen3-ASR-1.7B）**：约 8–11 倍实时，6 小时的直播约 40 分钟。

只想补几个候选时段时，可以只下载那几段，文件名用 `seg_<起始秒>`，放进 `audio/` 后转写到 `asr/`，再跑 `merge_view.py streams/<ID>`：

```bash
.venv/bin/yt-dlp --js-runtimes node --cookies cookies.txt -f "ba[ext=m4a]/ba" \
  --download-sections "*2:23:00-2:31:00" -o "streams/<ID>/audio/seg_%(section_start)05d.%(ext)s" "直播链接"
```

## ④ 下载片段

```bash
.venv/bin/python fetch.py "直播链接" 1:57:30 2:31:30 --name horse --cookies cookies.txt
```

→ `streams/<ID>/video/horse.mp4`（切点精确）+ `horse.yt.ja.srt`（有 YouTube 字幕时）。
- 1080p 大约每分钟 25 MB。合集素材分散时，按段下载。
- cookie 大约半小时就会失效，所以一拿到新 cookie，就把要用的片段一次下载完。

## ⑤ 精确字幕

```bash
.venv/bin/python transcribe.py streams/<ID>/video/horse.mp4 --context streams/<ID>/context.txt
```

→ `streams/<ID>/asr/horse.ja.srt`（拖进字幕轻预览或达芬奇）、`.txt`（贴给 LLM 校对）、`.words.json`（逐字时间戳）。

- ⚠️ **偏置词会泄漏**：遇到几乎静音的片段，模型会把整串偏置词当台词输出。脚本会自动删掉完全由偏置词拼成的字幕，但词表越短越安全，控制在 5 个词以内。
- 真实直播音频的常见错听（校对时重点看）：游戏术语（整地→「政治」、テイム→「テール」）、服务器名（ミリ鯖→「ミリソワ」）、口语（うろちょろ→「ウルチョロ」）。大段没有标点的独白会被切成很碎的字幕。
- 断句参数：`--max-chars 32`（全角字符算 2）、`--max-dur 5`（秒）、`--max-gap 0.6`（秒）。
- 第一次运行会下载模型（1.7B 约 4 GB，对齐模型约 1 GB），之后有缓存。

## ⑤½ 翻译（agent，可以在 Alma 里跑）

字幕翻译交给 agent，人在 app 里审「待审」。规范和流程都在 `.claude/skills/clip-translate/SKILL.md`（Claude Code 在这个仓库里自动读；Alma 通过 `~/.agents/skills/clip-translate` 软链读同一份，改一处两边都变）。

```bash
K=ClipKit/.build/release/clipkit
$K subs status [<ID>]                     # 每块：句数 · 要翻 · 待审 · 定稿（默认只列成片里的块，--all 全列）
$K subs pack <ID> <块>                    # 翻译包：下一段还有空句的（约 60 句，在长停顿处断开）
$K subs pack <ID> <块> --from 41 --to 80  # 指定范围；--chat 0 不带弹幕；--chunks 只列分段
$K subs set <ID> <块> < zh.tsv            # 写回草稿；输出末尾「自查」列出句尾句号、标点叠在一起、超过 24 字、没照术语表的句子
$K subs review <ID> <块> --pass 1 --agent s1   # 滚窗扫描：认领下一个没人扫的窗口（30 句、重叠 10），出扫描包
$K subs review <ID> <块> --pass 1 --agent s1 --done 21-50   # 这个窗口扫完；--progress 看这一轮每个窗口的状态
$K subs note <ID> <块> <编号> "…" --kind 问题|已改|查证|备注 [--source 网址]   # 扫描笔记（不改字幕）；subs notes 列出
$K subs plan <ID> [--blocks A,D] [--passes 2] [--scanners 2] | alma plan set --file -   # Alma 任务计划：翻译项 → 每轮几个扫描员 → 审校
```

- **翻译包**一次给全：块标题 / 备注 / 标记、`glossary.md`、前文 6 句（已译的，保持连贯）、要翻的句子（编号 · 时刻 · 日语 · 现有中文 · 状态：空 / 草稿 / 定稿）、后文 3 句、同时段弹幕（去重计数，多了均匀抽样，刷屏的梗优先）、写回命令。agent 不用再一条条跑 `window`。
- **三步**：翻译（求全，拿不准的先写最可能的再记笔记）→ 滚窗扫描（求准，可以多轮、多个 agent 同时）→ 用户在 app 里审「待审」、看 `subs notes`。
- **滚窗扫描**：窗口 30 句、相邻重叠 10 句（每句至少两个窗口看到，跨窗口的长句不漏）。扫描包比翻译包多了整场背景（标题、频道、简介、所在章节、评论里点到这段的高赞评论）、窗口前后各 80 句已译中文（看一致性）、机检、**之前几轮和别的 agent 的笔记**（挂在对应句子下）。认领用 O_EXCL 建 `subs/<块>.review/p<轮>_<起>-<止>.claim`，几个 agent 同时抢也只有一个拿到；30 分钟没 `--done` 放出来；笔记 `notes.jsonl` O_APPEND 追加。第 2 轮看第 1 轮的笔记，重点看「问题」解决没有。
- **字幕跟着块走**（12-02 Potato Please 踩到：B 块从 4:52 挪到 0:26，字幕文件还是 4:52 那段，套 ASR 只换块里已有的句子、块里一句没有就什么也不补，B E F G 整块和 A C D 一半翻到了别的时段）：现在每次打开一块（app、`subs show/pack/regroup`）都自动对齐（`SubAlign`，幂等）：离块 30 秒以外的草稿 / 没动过的句子存档到 `subs/<块>.outside-<时间>.json`（不删），块里有台词却没字幕的地方补初稿；人写过的不动（`subs status` 标「⚠️ 块外」）。只挪走句子的块按句子 id 换笔记编号接着用；新增多的块旧扫描记录归档、要重新翻扫重组。`subs align <ID>` 一次查完整场，统筹第 0 步先跑它。app 里对齐可 ⌘Z（存档文件留着）。
- **一闪而过 / 碎行**（12-02）：初稿从 ASR 接句子时，前后有一边只有一两个字（「なん / て」「六 / 万だ」）间隔 1.5 秒内也接上（原来只接 0.6 秒内的），翻译前就少很多碎行。重组合不了的独立短句由 `subs retime`（重组 `--done` 时自动跑）伸进相邻空档。还没做：字幕挂太久（ASR 把停顿算进时长，E、F 有挂 20 秒的），要按音量收尾。
- **重组断句**（翻完扫完审完后，统筹每块开 1 个 Alma 重组工人；DeepSeek 实测可用）：`subs regroup <ID> <块> --claim --agent 名字` 认领整块（一块只能一个人）并出第一段，`--pack --from N` 看后面（时长、空档、「｜」ASR 碎片边界、机检疑点）；写回 `12-14<TAB>中文` 合并、`15@日语片段<TAB>中文` + `15<TAB>中文` 在碎片处切开（时间取碎片边界，落在碎片中间按字数比例）。编号会变，笔记跟着换；有人在翻 / 扫 / 重组这一块时拒绝；做完 `--done`，`subs status` 显示「重组 ✓」。提示词 `clipkit alma <ID> --role regroup --print`。
- **联网查证**：专有名词（人名、游戏里的东西、梗、歌名）上网查，记「查证」笔记带来源，固定译法进 glossary.md。Alma 用 web-search / web-fetch 技能，Claude Code 用 WebSearch。
- **标点**：不用逗号，句中停顿用空格；句尾不加句号（自查会标出逗号和句号）。
- **底稿来源**：字幕初稿在有 ASR 的时段用 ASR，没有的用 YouTube 自动字幕。翻译包 / 扫描包里 YouTube 来源的句子状态后面带「·YT」，包头提醒 agent 别全信日语。后来跑了 ASR：app 打开那一块、或 clipkit 读这一块（`subs show/pack/review`）时，ASR 覆盖的时段里**没人动过的句子和只有 agent 草稿的句子**换成 ASR（机器草稿作废、要重翻），人改过 / 确认过的不碰；编号变了，旧的扫描记录挪到 `subs/<块>.review.before-asr-<时间>`。11-28：8EqvMGx7kWI 的 D、B 和 McUkLff3U8U 全场原来大多是 YouTube 字幕，补跑 ASR 后换掉（D 上 Alma 写的 37 句草稿随之作废）。
- **术语表** `glossary.md`：一行「日语 → 中文（说明）」，日语几种写法用 ／ 分隔，可接受的中文用 、分隔。翻译包整份带上，自查按它核对。agent 遇到新的固定译法会加在末尾，审稿时看一眼。
- **标准流程（SOP）入口**：提示词模板在 `.claude/skills/clip-translate/prompts/`（`coordinator` 统筹 / `rescan` 再扫一轮 / `translate-worker` / `scan-worker` / `regroup`，`{{ID}}` `{{BLOCKS}}` 之类的空由 clipkit 填）。各角色共用的话放在 `_rules.md`（规矩）、`_style.md`（中文规范）、`_coordination.md`（竞态死锁、断线续跑），模板里写 `{{> rules}}` 引用，改一处全变。每个模板同一个结构：身份和范围 → 做法（命令）→ 怎么判断 → 共用片段 → 做完回复什么。统筹先 `subs status` 看做到哪了，做完的阶段跳过，所以断了可以直接重开。
  - app：剪辑页块头 ✦ 菜单 →「交给 Alma：翻译这一块 / 整场 / 再扫一轮」「复制提示词」「编辑提示词模板」。
  - 命令行：`$K alma <ID> [--blocks A,D]`（开统筹线程：开 3 个翻译工人 → 每轮 2 个扫描工人扫 2 轮 → 审校 → 每块 1 个重组工人 → 汇报）；`--role translate|scan|rescan|regroup` 开单个工人，`--print` 只看提示词。不用 `alma plan`（计划绑线程，工人领不到）。
  - 翻译工人之间靠 `subs pack <ID> <块> --claim --agent 名字` 互斥认领分段，翻完 `--done 起-止`（记在 `<块>.review/p0_*`）。
- **Alma**（alma.now）：项目「ClipKit」指向这个目录（`alma project list`）；默认模型走本机 magpie 网关（`magpie:group/ds-free`，DeepSeek）。在 Alma 里说「翻译 8EqvMGx7kWI 的 D 块」就会用这个技能。命令行开一个线程：`alma thread spawn --project <项目ID> "翻译 D" "用 clip-translate 技能……"`，`alma thread wait <线程ID>` 等它做完。
- 11-28 实测（8EqvMGx7kWI D，39 句，DeepSeek）：8 秒写完 37 句草稿（2 句单字语气留空），自己列了拿不准的 4 句（ASR 糊掉的、「トル」），往术语表加了 3 条。但 17 句句尾带句号、一句和自己加的术语表冲突——加了自查之后让它再过一遍，第二轮干净。弱一点的模型读规范容易忘，靠写回时的自查兜住。

## Cookie（YouTube 要求「Sign in to confirm you're not a bot」时）

1. 在 Chrome **无痕窗口**登录 YouTube，打开 `https://www.youtube.com/robots.txt`。
2. 用「Get cookies.txt LOCALLY」扩展，**只导出当前网站**。
3. 存成仓库根目录下的 `cookies.txt`（已在 .gitignore 里），然后**立刻关掉无痕窗口**，这样 cookie 不会被轮换作废。
4. 删掉 Downloads 里的原文件。cookie 等于你的登录凭证，不要外传。

- 实测（2026-11-22）：每份 cookie 大约用半小时就会失效。所以拿到新 cookie 后，把要下载的东西（整场音频、视频片段）一次下完。
- Claude 的终端读不了 Chrome 的 cookie（macOS 隐私保护），但 ClipKit 可以：设置 › 来源 选「Chrome 的登录状态」，第一次在钥匙串弹窗点「始终允许」（2026-11-23 测试通过 ✓）。之后 app 里的下载、串流都现读 Chrome 登录，不用再导出 cookies.txt。
- **坑（2026-11-24）**：ClipKit 是 ad-hoc 签名，**每次重新构建 app，macOS 就当它是另一个 app**，之前给的权限作废，而且之后读 Chrome 文件夹直接被拒、**不再弹窗**（yt-dlp 报的是误导性的「could not find chrome cookies database」）。办法：系统设置 › 隐私与安全性 › 完全磁盘访问权限 加上 `ClipKit/build/ClipKit.app`（已有就删掉重加），退出重开；钥匙串再弹窗点「始终允许」。设置 › 来源 选了 Chrome 时，app 会先探一下能不能读，读不了直接在那里提示并给按钮。**已解决（2026-11-24）**：钥匙串里建了自签名证书「ClipKit Local Signing」（只在本机，10 年有效，没有改系统信任设置），`make-app.sh` 有它就用它签名，身份固定为 `identifier "local.clipkit.app" and certificate leaf = H"5cece840…"`，重新构建后权限还认；换了电脑或删了证书就退回 ad-hoc（脚本会提示）。换成这个签名后要最后再给一次完全磁盘访问权限。

## 声效库（`素材库/`）

- 7 个日本免费声效站（効果音ラボ、効果音辞典、Springin'、小森平、On-Jin、魔王魂、ポケットサウンド）搜罗来的约 1850 个声效；ポケットサウンド 要署名，署名文字在 `素材库/署名.txt`，按切片语境分 14 个文件夹，文件名以使用频度开头（1 每期 / 2 常用 / 3 特定场景）。`00_每期必备` 是精选。
- 试听：在访达里双击 `素材库/打开试听.command`（直接点开 `试听.html` 放不出声音）；`素材库/README.md` 写了达芬奇导入步骤（拖进媒体池 → 放进 Power Bin，所有项目共用）。
- ⚠️ 这些站都禁止再分发：剪进视频随便用，但声效文件和试听页不要上传、发给别人。
- 动效只做了集中线（`素材库/动效/`，ProRes 4444 带透明）；其他图形动效自己找。
- 字卡：`素材库/字卡/切片字卡.drfx` 是 12 个切片风格 Text+ 模板（字幕白字黑边 / 说话人色 / 吐槽 / 强调大字 / 内心OS / 注释 / 标题条…），已装进达芬奇「标题 › 切片字卡」；`字卡/_下载/` 是サクソラまてりある的透明底テロップ底座 MOV。说明和授权见 `素材库/字卡/README.md`。

## 环境

- Python 3.12 虚拟环境：`.venv`（用 uv 建；系统的 3.14 对 MLX 太新）
- 安装：`uv pip install --python .venv/bin/python "mlx-qwen3-asr[aligner]" "yt-dlp[default]"`
- yt-dlp 用 Node 运行 YouTube 的 JS 验证（`--js-runtimes node`）；YouTube 一改接口就失效，先升级：`uv pip install --python .venv/bin/python -U "yt-dlp[default]"`
  - 现在会**自动升级**：yt-dlp 的输出里有「challenge solving failed」/「Only images are available」（症状：预览报「Requested format is not available」、下载拿不到视频）就认成「yt-dlp 过时」，用 uv 升级 yt-dlp + yt-dlp-ejs 再试一次（6 小时内最多自动升一次，记在 `.venv/.clipkit-ytdlp-update`）。预览、下载素材、转写都走这条。升级后还不行，多半是 yt-dlp 还没跟上，等一两天。
  - `clipkit ytdlp` 看版本，`--update` 手动升，`--check <ID>` 试取一场的预览直链。11-27 实测：从 2026.10.26 降级后 `--check` 自动升到 2026.11.23 并取到直链，25 秒。
  - **代理**（11-27）：这台机器走代理 127.0.0.1:1082，直连 googlevideo 超时。Python 版 yt-dlp 自己读 macOS 系统代理和大写 `HTTPS_PROXY`，所以元数据、整场音频都正常；但「分段下载」（`--download-sections`：转写一段、下载割点片段）交给 ffmpeg，**ffmpeg 只认小写的 `http_proxy`**（https 也用它）。app 的环境（launchd）里只有大写的 `HTTPS_PROXY` → 「Connection to tcp://…googlevideo.com:443 failed: Operation timed out」/「ffmpeg exited with code 196」。现在 `Sidecar.run` 给每个子进程补齐大小写的 `http(s)_proxy` / `no_proxy`（一个都没有时从系统设置读）；分段下载另加 ffmpeg 断线重连、30 秒无数据超时，网络类错误自动重试 3 次。第一版修法只在「完全没有代理变量」时才补，漏了这种情况——**测 app 的行为用无界面 `CLIPKIT_JOB=probe:<ID>`**（列出环境里的代理、补了什么，并照「转写一段」的参数真下 10 秒音频），别在终端里用 `env -u` 模拟。整条「转写一段」（下载 → 抽音轨 → 加载模型 → 识别 → 对齐 → 合并）用 `CLIPKIT_JOB=asr:<ID>:<起秒>-<止秒>`，配 `CLIPKIT_ROOT=<临时根目录>`（设了就优先于当前目录，11-28 起；里面软链 `.venv`、`transcribe.py`、`merge_view.py`，复制 `streams/<ID>/src`）就不会写进真的 streams/。11-27 用它跑 8EqvMGx7kWI 24:00–26:00（之前超时的那段）：下载、6 个阶段都正常，29 条字幕，swap 没涨。
  - 以前错误摘要只留 ERROR 行、输出尾巴只留 8 行，真正的原因（WARNING 里的 n 验证失败）被截掉了；现在留 40 行，按 WARNING 分类。

## 脚本

| 脚本 | 作用 |
|---|---|
| `scout.py` + `scout_chart.py` | 侦察 + 三轨图 |
| `asr_full.py` | 整场音频 → 分段转写 → 通读稿 |
| `merge_view.py` | ASR 台词 + 弹幕穿插的通读稿 |
| `fetch.py` | 下载片段视频 + YouTube 字幕 |
| `transcribe.py` | Qwen3-ASR + 对齐 → SRT |
| `cookies.txt` | YouTube 登录（不要外传，已写入 .gitignore） |

## 实践记录

| 日期 | 场次 | 发现 |
|---|---|---|
| 2026-11-22 | 鹿乃まほろ 橋作り（4:34:35，`McUkLff3U8U`） | 弹幕 1413 条、无热度；字幕 + 弹幕足以挑出候选。最强段落：结尾 4:18–4:31「安全面ゼロのアトラクション」。还没按合集方针通读整场 |
| 2026-11-22 | 鹿乃まほろ 畑作り（6:22:11，`8Me2smZujGY`） | 无自动字幕 → 整场 ASR（13 段，约 40 分钟；中途 HF 联网 503 失败过一次，已改为有缓存就离线加载）。用 `clipkit digest --budget 9000` 扫全场，补出弹幕峰值排不进前 10 的好段落（0:11「希少な私」、0:51 不法侵入ミツバチ、2:20 马遇袭、6:19「四時」）。开场峰值只是寒暄，评分要降权。割点表见 `streams/8Me2smZujGY/cut.md`（22 段，粗剪 21:46） |

## ClipKit（Swift 版，开发中）

计划和设计稿见 `docs/clipkit-plan.md`。P0、P1 已可用（读现有 `streams/` 数据）。

打包并打开 app（不需要 Xcode 工程）：

```bash
ClipKit/scripts/make-app.sh --open
```

命令行：

```bash
cd ClipKit && swift build -c release
```

```bash
ClipKit/.build/release/clipkit add <直播链接>               # 侦察：元数据 + 字幕 + 弹幕
ClipKit/.build/release/clipkit cookies ~/Downloads/xxx.txt  # 只导入 YouTube 的 cookie
ClipKit/.build/release/clipkit asr <ID>                     # 整场转写（断点续跑）
ClipKit/.build/release/clipkit asr <ID> --from 2:12:00 --to 2:23:00   # 只转一段
ClipKit/.build/release/clipkit embed <ID>                   # 逐分钟嵌入 → 话题断点（6 小时约 4 秒）
ClipKit/.build/release/clipkit search <ID> "馬が落ちそう"     # 混合检索台词 + 弹幕
ClipKit/.build/release/clipkit cut import <ID>              # 手写的 cut.md → cut.json（原文件另存为 cut.draft.md）
ClipKit/.build/release/clipkit cut fetch <ID> --dry-run     # 看下载计划；去掉 --dry-run 就开始下载
#   终端里下载会被 YouTube 拦成 not a bot（读不到 Chrome 登录）→ 让 app 下：open -n -g ClipKit/build/ClipKit.app --env CLIPKIT_JOB=fetch:<ID> --env CLIPKIT_JOB_LOG=/tmp/fetch.log
#   只下还没有的部分（11-28 起）：几个文件拼起来盖住一块就算齐；块拉长只补拉长的那段（和旧文件重叠 1 秒），不重下整块。导出 / 成片预览里跨文件的片段自动拆成几段接上（接缝对齐到帧）。11-28 实测：8EqvMGx7kWI 的 D 出点 34:00 → 35:00，只下 34:04–35:05（42 MB，以前要重下整块约 6 分钟）；送进达芬奇 V1 两段、5:05 接缝前后画面连续，`cut refresh` 认得出（v1Match）
ClipKit/.build/release/clipkit cut export <ID>              # → export/<ID>_cut(_tight).fcpxml / .srt / .markers.json
ClipKit/.build/release/clipkit cut export <ID> --resolve    # 导出后直接送进达芬奇当前打开的项目（时间线 + 标记 + 字幕轨，约 5 秒）
ClipKit/.build/release/clipkit subs <ID> <块> --all         # 某块字幕，带编号（没有就从台词生成初稿）
ClipKit/.build/release/clipkit subs <ID> <块> --tsv         # 编号 起 止 日语 中文（制表符分隔，给 agent 翻译）
ClipKit/.build/release/clipkit subs set <ID> <块> zh.tsv    # 按编号写中文：每行「编号<TAB>中文」，也可从标准输入；--ja 写日语校对
ClipKit/.build/release/clipkit cut set <ID> <块> --start 34:43 --end 36:12 --title … --add-note …   # 改一块（只改给了的项）
ClipKit/.build/release/clipkit subs export <ID> --lang both # 成片时间线 SRT：zh / ja / both
ClipKit/.build/release/clipkit list
ClipKit/.build/release/clipkit digest <ID> --layer 0        # L0 场次卡片 ≈100 tok
ClipKit/.build/release/clipkit digest <ID> --budget 3000    # L1 分段概览
ClipKit/.build/release/clipkit window <ID> 2:26:40 --radius 60   # L2 台词 + 弹幕原文
ClipKit/.build/release/clipkit peaks <ID> --json            # 每个候选带原因（弹幕 / 笑 / 声 / SC）和已经在哪一块里
```

**送进达芬奇**（11-26 实测 Resolve Studio 19.1.3）：app 里 ⌘E 或 `cut export --resolve`。达芬奇开着就直接走它的脚本接口（偏好设置 › 系统 › 常规 › 外部脚本 = 本地；Studio 才有）放进**当前打开的项目**：媒体池建「ClipKit <ID>」文件夹，导入完整 / 紧缩两条时间线（重名自动加 2、3…），加标记（蓝 = 块标题，黄 = 备注里的时刻，完整版里沙色 = 会被紧缩切掉的空档、红 = 手动剪掉），加字幕轨（中文，没翻译的句子是日语）。达芬奇没开时照旧在访达里给出文件，手动「文件 › 导入 › 时间线」。踩过的坑：
- **FCPXML 里的标记达芬奇导入时全丢**（试过 1.8/1.9/1.10、chapter-marker、带 note 都一样），所以标记由脚本逐个加；手动导入 FCPXML 的话没有标记。
- 备注里的时刻落在紧缩剪掉的空档里时，标记挪到下一个留下的片段开头（以前直接丢了）。
- 字幕每次导入一份新副本（export/resolve/ 下带时间戳）：媒体池里已有的 SRT 再加到时间线上，达芬奇会把它接在视频末尾。别给 AppendToTimeline 传 recordFrame 字典加字幕，会让达芬奇崩溃。
- 时间线名不能有冒号（SetName 静默失败，下次导入同名 FCPXML 就被拒）。导入选项字典（timelineName / importSourceClips）会让导入失败，只传路径。
- 项目是 24 fps 也能导入：时间线自带 60 fps。
- **中日都要**：设置 › 达芬奇 › 字幕，或命令行 `--subs`：
  - `zh`（默认）：一轨，翻译过的显示中文，没翻译的显示日语。
  - `both`：一轨，每句两行（中文在上、日语在下），全自动；两行同一种字体字号。
  - `tracks`：**两条视频轨**，V2 日语、V3 中文（只有译文的句子），每句一个 Text+ 片段，能单独挪、裁、改字，两轨各自调样式。默认字体：中文苹方 Semibold、日语冬青黑体 W6，位置在画面下方，之后自己改。
    - 为什么不用字幕轨：达芬奇脚本**只能往第一条字幕轨放**（试过锁轨、禁用轨、AppendToTimeline 的 trackIndex、AddTrack 的 index 插到上面、ImportIntoTimeline、FCPXML caption、切时间线，全都不行）。FCPXML 里的 `<title>` 标题片段脚本导入时也会丢；`InsertFusionTitleIntoTimeline` 只插 V1，还会把后面推开（锁住 V1 就直接失败）；`.drt` 里 Text+ 是层层压缩的二进制，手写太脆。
    - 能用的路：媒体池里放一个 Text+（Fusion 标题）当模板，`AppendToTimeline` 传 `{mediaPoolItem, startFrame 0, endFrame 时长, trackIndex, recordFrame, mediaType 1}` 按帧放到 V2/V3，再逐个 `FindToolByID("TextPlus").SetInput("StyledText", …)` 填字。`endFrame` 按开区间算（时长 = endFrame）。一场 676 句约 8 秒。
    - **模板只要拖一次**：在达芬奇「特效库 › 工具箱 › 标题」里把 Text+ 拖进媒体池。ClipKit 第一次用到它时把它所在的文件夹（只有它一个时）导出成 `resolve/ClipKit Text+.drb`（仓库根目录，已 gitignore：里面有本机缓存路径），之后的新项目自动 `ImportFolderFromFile` 导入。媒体池里没有、缓存也没有时报错并说怎么拖。
    - 坑：`Folder.Export` 导出的是**当前**文件夹，要先 `SetCurrentFolder`；`.drb` 里中文文件夹名按 cp437 编码。
  - 导出目录里每版都有 `.srt`（zh）、`.both.srt`、`.zh.srt`（只有译文）、`.ja.srt`。
  - 达芬奇默认字幕样式是白字无描边，游戏画面上看不清：在检查器里给字幕轨设一次轨道样式（描边 / 底框）。脚本接口改不了字幕样式。
- 达芬奇偶尔会进入一种状态：往时间线上加字幕全都失败（11-26 在渲染测试和后台点了一下时间线之后出现，重启达芬奇就好）。脚本会比对放上去的条数，不够就提示重启。
- 实测渲染（交付页 H.264）：紧缩版开头 1 分钟 → 1920×1080 60 fps、正好 60.0 秒、48 kHz 立体声；三个切点都落在 −48 dBFS 的静音里，切点处的采样跳变比周围正常波动还小，没有爆音。
- 导入时间线的坑：`ImportTimelineFromFile` 的返回值不可靠，有时返回的是当前打开的旧时间线；同一次连接里只要有一次导入失败（项目名重名），后面的导入也都失败。所以现在总是导入项目名带时间戳的副本（`export/resolve/`），按导入前后多出来的时间线 ID 认新时间线，再改名。
- **改了字幕之后只刷新**（不新建时间线）：app 里 ⇧⌘E「刷新达芬奇里的字幕」，或 `clipkit cut refresh <ID> [--only full|tight] [--timeline 全名] [--subs …] [--force] [--json]`。
  - 默认找这场**上次送进当前项目**、现在还在的完整 / 紧缩两条（每次送都记在 `streams/<ID>/export/resolve/sent.json`）。字幕方式按上次送的；手动指定 `--timeline` 时看时间线上现有的猜（有 ClipKit 的 Text+ = tracks，字幕多数两行 = both，否则 zh）。
  - **Text+ 两轨**：逐句比对。起止没变的只改字（你调过的样式留着）；没了的删掉；新句子照同一条轨上已有片段的样式加（`SaveSettings` → 去掉 GlobalIn/GlobalOut/StyledText → `LoadSettings`）。只动 ClipKit 放的片段：放的时候把 Fusion 合成改名「ClipKit 字幕」当记号（老时间线没记号时，轨道名是「日语 / 中文」的整条都算）。你自己加在别的轨上的东西不碰。
  - **字幕轨**（zh / both）：脚本改不了字幕的字，只能整条换掉（删掉再放一份新的）。在达芬奇里对单条字幕的手改会丢。
  - **割点改过就不刷**：先比对 V1 上每个片段的起止和现在的割点，有不同就跳过并说明（改过割点要 ⌘E 重新送）；`--force` 硬换，字幕会和画面错位。
  - 11-27 实测：改 1 句 + 新加 1 句 → 只动这 2 句，新句沿用手调的黄色大字；删 1 句 → 删掉 1；停用一块 → 跳过（265 处对不上），恢复后再刷 677 句原样；字幕轨 656 条整条换新、从头对齐。一次 15 秒左右。
- **agent 自己送、自己核对**（不用操作屏幕）：
  ```sh
  clipkit resolve status                          # 当前项目、页面、每条时间线：时长、V1/V2/V3 和字幕轨各多少片段、标记数；Text+ 模板在不在
  clipkit cut export <ID> --resolve --subs tracks --json   # stdout 一个 JSON（文件路径 + resolve.timelines 每条的 clips / markers / subtitles 和 …Wanted）；过程行走 stderr
  clipkit resolve still --timeline 紧缩 --at 8:10.3        # 切过去、存一张 1280 宽 JPEG 到 resolve/stills/，并列出播放头下每条轨的片段和文字
  clipkit resolve still --timeline 紧缩 --at 8:10 --no-image --json   # 只要文字
  ```
  送完先看 JSON：`subtitles == subtitlesWanted`、`markers == markersWanted` 就是每个片段的起止帧和轨道都核对过了（脚本逐个比对）。再挑几处有中文的时刻 `resolve still` 看画面（字形、上下不挤）。时间线名可以只给一段，要唯一；对上多条会报错列出来。
  - 卡住要用户动手的只有：达芬奇没开 / 外部脚本没设「本地」（报「连不上达芬奇」）、Text+ 模板媒体池里没有且本机没缓存（报「媒体池里没有 Text+ 模板」，请用户拖一次）。
  - 每次送都是**新建**时间线（重名加 2、3…），旧的不动；要清理请用户自己删。
  - `ExportCurrentFrameAsStill` 在剪辑页就能用，0.2 秒一张。
- 校验脚本思路：每个片段帧对齐、无缝、不超出素材；SRT 每句在完整版和紧缩版里映射回原片是同一时刻（656 句全对上）。

**和 agent 一起做**（app 开着也行）：
- agent 用 `subs --tsv` 读（最后一列是状态：草稿 / 定稿 / 空）、`subs set` 写，不用手改 `subs/<块>.json`（里面是 UUID）。上下文用 `cut show`（块的标题、备注、标记）和 `window <ID> <时刻> --radius …`（同时段的弹幕）。
- **agent 写进去的都是草稿**：台本里译文是靛蓝色，块头显示「待审 N」（点一下跳到下一句草稿），中文框上方写「草稿，回车确认并下一条」。你改过这句，或在中文框按回车，就算定稿。`subs set` 可以改空的句子和自己的草稿，**你写过或确认过的句子不碰**（`--overwrite` 才覆盖）；编号越界会报出来；`--dry-run` 先看会改几句。
- app 每 2 秒看一眼 cut.json 和正在编辑的那块字幕：外面改了就载入。字幕的外部改动进撤销栈，画面上方提示「外部改了 N 句」，⌘Z 一下回到改之前。
- cut.json 要是被改坏了（JSON 读不出来），app **不会**把它当成空表：继续用 app 里的割点表，坏文件另存为 `cut.json.broken`，修好后自动载入（在 app 里改动会覆盖它）。
- cut.json 和字幕都是原子写（先写临时文件再换），一边写一边读不会读到半截。

app 里：框选一段 → ⌘T 转写选区；⇧⌘T 整场转写；工具栏的环形图标是任务进度。ASR 覆盖的区间自动替换 YouTube 字幕。侦察页轨道上方的数字小旗是「候选」：弹幕、笑声、声音突增、重播热度综合打分最高的几段，数字是名次，和右边候选栏是同一份。**「声」轨**（黄色）= 每分钟最响的一下比常态高出多少 dB，只画 15 dB 以上的：常态取「±5 分钟」和「±30 秒」两个中位数里较高的，所以换游戏 / 开关 BGM / 开场结尾音乐这类持续大声不算，只有尖叫、大笑、爆发这种短促突增才会冒出来（8Me2smZujGY 里最高的就是 2:26 落下死那一下，+31 dB）；权重 0.5 计入综合分。数据来自 audio/full.m4a（没有就拼 part_*.m4a），打开场次时没缓存就后台算（6 小时约 10 秒），缓存在 streams/<ID>/loudness.f16；命令行 `clipkit loudness <ID>` 也能算并列出最响的几分钟，`peaks` / `digest` 有缓存时自动带上。框选一段按 ⌘↩ 加入剪辑；侦察页下半（选区台词、弹幕）和右边候选 / 搜索结果也是原生列表：悬停台词看那一刻的画面，点一句从那里开始播（已在播就直接跳过去），播放时台词和弹幕跟着走、轨道上有一根红竖线标出正在看的位置；选区头部（胶片条、范围、「加入剪辑」）固定不随台词滚走；换一段时，不在新范围里的播放自动停掉；↑ ↓ 换上一个 / 下一个候选（有搜索结果时在结果里走），空格播放 / 暂停预览；app 只有两页：侦察（找段）和剪辑（排块 + 修字幕）。关掉再开会回到上次的场次、页面和那一场停的块（UserDefaults：`lastStream`、`lastWorkspace`、`lastBlock.<ID>`；无界面任务 / 截图 / 测速启动时不读也不写）。两页切换是瞬间的（照 FlowDown：两页各是一个常驻的 AppKit 视图，切换只翻 isHidden），切走的那页不拆掉：回来时滚动位置、选区、播放头都还在；切走时那页的播放自动暂停。工具栏两页一样（成片长度、成片、导出、候选栏开关都在；在侦察页点「成片」会切到剪辑页，在剪辑页点候选栏开关会切回侦察页）。自测切页卡不卡：`CLIPKIT_BENCH_SWITCH=<输出文件>` 启动，来回切 10 次记每次第一帧和最长帧间隔。剪辑页顶部的**成片条**把每块按紧缩后的长度排开（绿线 = 11 / 24 分钟目标，结尾是总长，超出变橙），点哪块选哪块，左右拖动调整成片顺序（蓝竖线是放下的位置），右键：在侦察里看 / 不放进成片 / 删除；卡片收起时，没放进成片的块显示成「＋ B」按钮，点一下放回；窗口不够高（<1000）时块卡片自动收起，只留成片条，右边「卡片」按钮展开 / 收起（记住选择）。剪辑页顶部一排块卡片就是成片顺序（拖卡片排序、勾选是否放进成片、右键删除 / 在侦察里看）；点一张卡，下面就是这一块的编辑器：块头只有一行：标题（看着是标题，悬停 / 点进去才是输入框）、入出点（数字上左右拖动微调，悬停出 ‹ › 单步）、原长 → 紧缩、翻译进度、「…」。**标记**就是胶片条上的黄旗（悬停看文字）：时间轴里按 F，在播放头加一个（文字取这一刻的台词），附近（±1 秒）已有就去掉；导出时变成达芬奇时间线上的标记。**备注**（字卡、处理想法这类只给自己看的文字）只有一个入口：「…› 备注…」。标记和备注存在同一个 `note` 字段里（「h:mm:ss 文字」是标记，其余是备注），所以 `cut set --add-note` 加的带时刻文字也会变成黄旗。台本栏的搜索平时收起（「台本 N 句」旁的放大镜或 ⌘F，Esc 收起）；侦察页选区和已有块重叠时，头部会出现这一块的按钮（点开去剪辑页，「…」里可以把块改成这个范围或另加一块），工具栏有 11–24 分钟的长度仪表，⌘E 导出到达芬奇（素材不全会自动排下载）。工具栏「成片」把割点表按完整 / 紧缩直接拼起来播（本地素材，不渲染），带字幕和按块着色的进度条，点进度条或上面的块跳转——不用进达芬奇就能看节奏、试顺序。画面预览来自 YouTube 故事板（不要 cookie；sb1 整场约 5–9 MB 自动缓存在 streams/<ID>/storyboard/，sb0 大图看到哪拉到哪）：侦察页顶部整场胶片条、悬停轨道看大图、选区胶片条；割点页片段带画面、整块胶片条、右上大预览。预览框 ▶：本地素材优先，否则串流 360p（只缓冲看的部分，需要有效 cookie）。命令行改了 cut.json，app 2 秒内自动重载。块编辑器（剪辑页下半）：左边画面；右边上半是整块台本（日语 + 中文，可搜），下半是这一块的弹幕流——播放或跳转时两边都跟着播放头滚动：台本里正在念的那条标红，弹幕停在播放头处（还没到的淡显），点任意一条台词或弹幕就跳过去；中间编辑条改起止、日语校对、中文（回车 = 下一条并自动播放）；最下面时间轴：顶部是**整块胶片条**（故事板画面铺满整块，两边各多看一点；剪掉的部分压暗加斜纹，黄旗 = 标记，蓝线 = 入出点，白框 = 下面时间轴正在看的范围，底下一道是台词分布）——点或拖画面，播放头和视图一起跳过去，拖蓝线直接改入出点，悬停看时刻 / 标记文字；蓝色「入」「出」把手是块的入出点，直接拖；点字幕块只选中不会挪动，拖块的边缘改起止（吸附相邻字幕和播放头），⌥ 拖整块平移；空白处拖动平移视图、单击定位，双击空白新建、双击块进中文框；选中哪条、播放到哪，视图自动跟过去。台本和弹幕两栏是原生列表（FlowDown 作者的 ListViewKit + Litext，CoreText 排版）：播放头移动只改屏幕上那十几行的高亮，不重建列表；跟随滚动是弹簧动画，你正在手动滚的时候不会被抢回去。成片长度、块头「原长 → 紧缩」的数字变化时逐位滚动。时间轴拖动（字幕边缘、入出点、平移）每帧最多处理一次，拖入出点不再每个鼠标事件都写一遍 cut.json。剪辑页按钮精简过：入出点 / 起止的 ‹ › 只在鼠标移到那个数字上时出现（平时直接拖数字）；「在侦察里看」收进块头的「…」；「标记此刻」只剩一个 ＋；「选中即播」收进播放条右边键盘图标的弹出框（和快捷键表在一起）；工具栏的「下载素材」收进「转写」菜单（导出时素材不全本来就会自动排下载），候选栏开关只在侦察页出现。**台词来源**：YouTube 自动字幕和自己的 ASR 不用手动切换——哪段时间有 ASR，那段就只用 ASR，其余用 YouTube 字幕（`StreamData.load`）。剪辑页的字幕初稿是在第一次打开这一块时从当时的台词生成的；之后再跑 ASR，打开这一块（或 ASR 跑完重新载入）时，ASR 覆盖的时段里**没校对、没翻译**的句子自动换成 ASR 的，校对过或写了中文的句子原样保留、新句子不会盖到它们上面，画面上方提示「已用 ASR 替换 N 句」，⌘Z 撤销（`SubtitleDoc.adoptASR`）。某段没动过的句子文字本来就能在 ASR 里找到，就整段不碰，所以手调过的起止不会被冲掉。想连校对和翻译一起重来，用块头「…」里的「从台词重新生成初稿」（可撤销）。**送的过程中别点达芬奇里别的时间线**（11-28）：`AppendToTimeline` 放到的是达芬奇**当前**时间线，不是脚本拿着的那条。以前只在开头切一次当前时间线，放 656 句日语那几秒里用户点了别的时间线，中文 Text+ 就往那条上放、位置被占被拒，返回的对象上方法全是 None → 「'NoneType' object is not callable」（`text_tool`）整个送崩掉（日志：「Track V2: Cannot add item to track」×20）。现在 Text+ 每 40 句一批，每批前切回目标时间线；放完当前时间线变过就读轨道核对，放错的删掉（不波纹），没放上的最多重放 4 轮；`alive()` 判断对象是否有效，单句失败只计数不崩。实测：不打扰时 656/656、20/20；另一个脚本每 2.5 秒切一次时间线（送的全程切了 1749 次）时日语 427 / 496 句（共 656）、中文 20/20、标记全部放上，放错的都删掉了，但送了将近 3 小时；每 0.3 秒切一次（极端）时一句都放不上但不崩、不弄脏别的时间线。所以：送的时候别碰达芬奇，偶尔误点一下没事。顺带：达芬奇日志一直报「Failed to backup timeline … /Volumes/zcan mac/export/Resolve Project Backups」——项目备份路径指向没接上的盘。

**切空档看块的字幕**（11-28）：块有字幕文件时，「哪里有人说话」按这一块的字幕算（中文、日语校对、ASR 原文任一不空的句子），不再只看整场原始台词——在空档里手加一句、把起止拖进空档、删掉一句，紧缩都跟着变；块后来拉长、超出字幕文件范围的部分照旧用原始台词（`Speech`，所有切空档的地方共用：块头长度、时间轴斜纹、导出、成片预览、送达芬奇、刷新）。以前手加在空档里的字幕会被紧缩连画面一起切掉（实测：完整版有、紧缩版没了）。11-28 达芬奇实测（中日两轨）：紧缩时间线 0:46 中文轨正好是手加的那句，下面的画面留着（3 秒字幕 + 前后各 0.5 秒）；之后 `cut refresh` 两条时间线 V1 全对上、677 句原样。注意：改过字幕的块，紧缩长度会变（8Me2smZujGY 32:14 → 32:36），已经送进达芬奇的要 ⌘E 重送。
**空档阈值可调（11-28）**：切空档不是哪一步一次性算好存下来的，而是每次用时按字幕现算（块头长度、时间轴斜纹、试看跳过、成片预览、导出、送达芬奇都同一套）。阈值存在 cut.json 每块的 `tighten: {minGap, pad}`（连续几秒没台词算空档、切的时候两头各留几秒），不写就是默认 4 秒 / 0.5 秒。app：块头「剪 N 处 · 空档≥4秒」点开，拖读数或点 ‹ › 调，「用到所有块」「恢复默认」；命令行：`$K cut gaps <ID>` 列每块的阈值和紧缩后长度，`$K cut gaps <ID> [块…] --min-gap 3 --pad 0.3` 改（不写块就是所有块），`--reset` 回默认。范围：空档 1–30 秒，留 0–2 秒且不超过空档一半。手动剪的 `cuts` 和留着的 `kept` 不受影响（`kept` 按重叠认，阈值变了照样留）。已经送进达芬奇的时间线不会跟着变：`cut refresh` 只换字幕（割点变了会跳过），要 ⌘E 重送。

**长块波形一直「正在计算」、频谱停在打开时那一屏（12-01 修）**：读音频的循环（AVAssetReader `copyNextSampleBuffer`，会阻塞）以前跑在 Swift 并发的协作线程池里；频谱每次滚动 / 缩放都读一次，取消外层 Task 也停不下里面的读，同时读的超过池子大小（这台 10 个）AVFoundation 内部要的活就排不上，整池卡死，之后的波形和频谱都不再出来，只能重开 app。现在解码放在自己的 GCD 线程上（`PCM.decodeQueue`），Task 取消时 `cancelReading()` 真的停下。真实素材上 40 个读 + 波形同时跑 8 秒全部读完（以前 13 个就卡死）。查这类问题：`sample <app 的 pid> 2` 看是不是一堆线程停在 `copyNextSampleBuffer`；`clipkit subs spectro <ID> <块> --from 1:13 --seconds 20 --rms` 逐秒看读出来的响度。

**块内剪切（代替在达芬奇里手动紧缩）**：时间轴和概览条上，灰色斜纹 = 连续没台词超过阈值（默认 4 秒）、紧缩时会切掉的空档，红色斜纹 = 手动剪掉的，虚线框 = 留着的空档；每处有个「剪 Ns / 留 Ns」小签，点一下切换（空档：切 ⇄ 留；手动剪切：恢复）；⇧ 在频谱 / 波形上拖 = 剪掉一段；X = 剪掉 / 恢复选中的这一句（台本里会划掉）。**调台词起止**：⌃− / ⌃= 把播放头处那一句的起点前移 / 后移 50 ms，⇧− / ⇧= 调终点；播放头不在任何一句里时自动吸附到下一句（选中并滚到它），连按时一直调同一句（哪怕起点已被推过播放头）；文字框里打字时 ⇧− / ⇧= 照常输入。播放条「跳过剪掉的」开着时，播放直接跳过斜纹部分，看到的就是成片的样子；关掉时画面左上角提示「已剪掉」。剪切存在 cut.json 每块的 `cuts`（手动剪掉）/ `kept`（留着的空档）里，紧缩导出、成片预览、长度估算都用同一份，所以块头、卡片、工具栏的紧缩长度和导出完全一致。时间轴获得焦点后可用空格/←→/↑↓/QWER/[ ]/L/N/K/M/⌫，X、⌘↑/⌘↓ 上下条、⌘J 重播；⌘Z 撤销字幕编辑，⌘S 导出这一块的 SRT。紫色虚线是话题断点；右上搜索框按语义 + 字面搜台词和弹幕，用观众会写的说法搜效果最好（弹幕是天然标注）。

和 Claude 讨论一场直播时，先贴 L0/L1，需要细节再贴 window，比贴整份 timeline.md 省得多。

### 界面自检（版面快照）

```bash
CLIPKIT_SNAPSHOT=/tmp/snap CLIPKIT_SNAPSHOT_STREAM=8Me2smZujGY ClipKit/build/ClipKit.app/Contents/MacOS/ClipKit
```

app 自己把每个工作区（侦察 / 剪辑 / 成片）在 1180、1440、1920 宽各画一张 PNG 然后退出，锁屏也能用。改界面后用它检查有没有字被截断、图被挤压。规则：图片一律 16:9 不拉伸，放不下就少放几张；文字放不下就换行或换布局，不出现「…」。
