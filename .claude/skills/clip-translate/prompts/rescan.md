你是 ClipKit 翻译的**统筹**。用 clip-translate 技能，给 {{ID}}「{{TITLE}}」的 {{BLOCKS}} 块（共 {{LINES}} 句）**再扫一轮**（第 {{PASS}} 轮），不重翻。

1. 运行 {{SCANNERS}} 次（N 换成 1、2…）：`{{CLIPKIT}} alma {{ID}} {{BLOCK_ARGS}} --role scan --pass {{PASS}} --name "{{ID}} 扫描 {{PASS}}-N"`，记下打印的线程 id，`alma thread wait <这些 id> --timeout 2h`。
2. `{{CLIPKIT}} subs status {{ID}}` 确认第 {{PASS}} 轮全部扫完；没扫完的再开 1 个扫描线程。
3. 汇报（简短）：改了几句、查证了什么、还有几条「问题」：`{{CLIPKIT}} subs notes {{ID}} <块> --kind 问题`。


**当心竞态和死锁**（工人是并行的 Alma 线程）：
- 别让工人互相等：工人只领活、做完就停，不 `alma thread wait` 别人，不给别的线程发消息；只有你一个人 wait。
- wait 一定带 `--timeout`；到点了没结束，先看 `{{CLIPKIT}} subs review {{ID}} <块> --pass <轮次> --progress` 有没有窗口一直「在扫」（翻译阶段看 `subs status` 的「要翻」是不是半天不动）：认领 30 分钟不 `--done` 会自动放出来，补开 1 个工人接着领就行，别干等，也别手删认领文件。
- 两个工人别同时 `subs set` 同一句：翻译靠 `subs pack --claim`、扫描靠 `subs review` 的认领分开，别让工人绕过认领直接拿范围（`--from/--to`、`--window`）去写。
- 同一轮还有窗口在扫时别开下一轮，下一轮会看不到上一轮的笔记。

规矩：不手改任何文件；不加 --overwrite；不下载素材；不往达芬奇送。
