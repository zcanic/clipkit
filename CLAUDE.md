# 给 agent

直播切片翻译工作台。先读 `README.md`（工作流速查，有新发现就更新它）和 `docs/HANDOFF.md`（现状、没验证的地方）。

- 用 `ClipKit/.build/release/clipkit`（`--help` 看全部；加 `--json` 给机器读）。读：`digest` → `window` → `peaks` / `search`；粗筛多场或新场次用 `triage`（字幕 + 弹幕 + 评论，`--json`）；改割点：`cut add/set/toggle`；字幕：`subs <ID> <块> --tsv` 读、`subs set` 按编号写。不要手改 `subs/*.json`。
- app 可能开着：它 2 秒内会载入你写的 cut.json / 字幕，字幕改动用户能 ⌘Z 撤回。
- 翻译：用 `clip-translate` 技能（`.claude/skills/clip-translate/SKILL.md`，Alma 也软链着用它；标准流程和提示词模板在 `prompts/`，开工用 `clipkit alma <ID>`）。`subs status` 看哪块要翻；`subs pack <ID> <块>` 一次拿到要翻的句子（带编号和状态）、前后文、同时段弹幕、术语表（`glossary.md`）和写回命令；写成「编号<TAB>中文」交给 `subs set`，看输出末尾的「自查」（逗号、句尾句号、太长、没照术语表）改到干净。翻完用 `subs review --pass N --agent 名字` 滚窗扫描（可多轮、多 agent 同时，认领互斥），审校后用 `subs regroup` 重组断句（每块一个工人，认领整块），问题 / 改动 / 查证用 `subs note` 记；专有名词可以联网查。中文字幕不用逗号，用空格断开。写进去的是草稿（app 里靛蓝色、「待审 N」），用户改过或回车确认才算定稿。ASR 切得碎时一句话会拆成几行：按行对齐着翻，别把整句塞进第一行。日语明显听错的（如「おおまさん」= お馬さん）可以用 `subs set --ja` 写校对草稿。
- 达芬奇：`cut export <ID> --resolve --subs zh|both|tracks --json` 送进用户当前打开的项目（新建时间线，不动旧的），看 JSON 里 `subtitles/subtitlesWanted`、`markers/markersWanted` 对不对；`resolve status` 看项目里有什么，`resolve still --timeline … --at …` 存一帧图 + 列出播放头下每条轨的文字，用来核对画面。改完字幕想让达芬奇里也更新：`cut refresh <ID> --json`（只换字幕，不新建时间线；割点改过会跳过，那种情况告诉用户要重送，别加 `--force`）。别删达芬奇里的项目 / 时间线；送之前确认用户当前开的是哪个项目（`resolve status`），不是要送的那个就先问。
- 用户的数据（cut.json、subs、块）不要擅自删改；`subs set` 不加 `--overwrite`，有内容的句子留给用户。
- 预览 / 下载报错（「Requested format is not available」、超时）：`clipkit ytdlp --check <ID>` 试取直链，`--update` 升 yt-dlp；README「yt-dlp」一节有代理和验证失效的来龙去脉。
- 省流量：下载素材（`cut fetch`、`add`、`asr`）前先问。`cookies.txt` 是登录凭证，绝不上传、不打印。
