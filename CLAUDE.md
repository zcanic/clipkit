# 给 agent

直播切片翻译工作台。先读 `README.md`（工作流速查，有新发现就更新它）和 `docs/HANDOFF.md`（现状、没验证的地方）。

- 用 `ClipKit/.build/release/clipkit`（`--help` 看全部；加 `--json` 给机器读）。读：`digest` → `window` → `peaks` / `search`；粗筛多场或新场次用 `triage`（字幕 + 弹幕 + 评论，`--json`）；改割点：`cut add/set/toggle`；字幕：`subs <ID> <块> --tsv` 读、`subs set` 按编号写。不要手改 `subs/*.json`。
- app 可能开着：它 2 秒内会载入你写的 cut.json / 字幕，字幕改动用户能 ⌘Z 撤回。
- 翻译：`cut show <ID>` 看块的标题 / 备注 / 标记，`subs <ID> <块> --tsv` 拿编号和原文，`window <ID> <时刻> --radius …` 看同时段弹幕（梗、反应），写成「编号<TAB>中文」交给 `subs set`。写进去的是草稿（app 里靛蓝色、「待审 N」），用户改过或回车确认才算定稿。ASR 切得碎时一句话会拆成几行：按行对齐着翻，别把整句塞进第一行。日语明显听错的（如「おおまさん」= お馬さん）可以用 `subs set --ja` 写校对草稿。
- 用户的数据（cut.json、subs、块）不要擅自删改；`subs set` 不加 `--overwrite`，有内容的句子留给用户。
- 省流量：下载素材（`cut fetch`、`add`、`asr`）前先问。`cookies.txt` 是登录凭证，绝不上传、不打印。
