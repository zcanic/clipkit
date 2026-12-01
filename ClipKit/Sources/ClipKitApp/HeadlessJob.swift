import AppKit
import ClipCore

/// 无界面跑一个联网任务后退出，给 agent / 命令行用：app 有「完全磁盘访问权限」，能现读 Chrome 的 YouTube 登录，
/// 而终端里的 clipkit 读不了（macOS 隐私保护）。必须用 `open` 启动，app 才算「自己」、权限才生效：
///
///     open -n -g ClipKit/build/ClipKit.app --env CLIPKIT_JOB=comments:ID1,ID2 --env CLIPKIT_JOB_LOG=/tmp/job.log
///
/// 支持：comments:<ID,…>（只抓评论，纯文字）；scan:<…>（粗筛）；probe[:<ID>]（权限 / 代理 / 分段下载自检）；asr:<ID>:<起秒>-<止秒>（转写一段）；fetch:<ID>（下载割点要用的片段，只补缺的）。日志逐行写进 CLIPKIT_JOB_LOG，最后一行是 `done` 或 `failed: …`。
@MainActor
enum HeadlessJob {
    static func runIfRequested(_ model: AppModel) async {
        let env = ProcessInfo.processInfo.environment
        guard let spec = env["CLIPKIT_JOB"] else { return }
        let logURL = env["CLIPKIT_JOB_LOG"].map { URL(fileURLWithPath: $0) }
        let sidecar = model.sidecar
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        let ok: Bool = await Task.detached {
            let log = Log(url: logURL)
            if spec == "probe" || parts.first == "probe" {
                // 权限自检：app 本身能不能读 Chrome 的数据夹；它起的子进程能不能
                log.write("app 读 chrome：\(Sidecar.canReadBrowserData("chrome").map { $0 ? "能" : "不能" } ?? "没装")")
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/ls")
                p.arguments = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome/Default").path]
                let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
                try? p.run(); p.waitUntilExit()
                let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                log.write("子进程 ls：\(p.terminationStatus == 0 ? "能（\(out.split(separator: "\n").count) 项）" : "不能：" + out.prefix(120))")
                log.write("bundle \(Bundle.main.bundlePath)")
                // 网络自检：自己的环境里有没有代理变量、从系统设置补到了什么，子进程（和 ffmpeg 一样不读系统代理的 curl）能不能连上视频服务器
                let env = ProcessInfo.processInfo.environment
                log.write("环境里的代理：\(env.filter { $0.key.lowercased().hasSuffix("_proxy") }.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " "))")
                log.write("补上的代理：\(Sidecar.systemProxyEnv(env)["https_proxy"] ?? "无")")
                final class Out: @unchecked Sendable { var s = "" }
                let tail = Out()
                log.write("给子进程补的：\(Sidecar.systemProxyEnv(env).keys.sorted().joined(separator: " "))")
                let code = (try? Sidecar.run(URL(fileURLWithPath: "/usr/bin/curl"), ["-s", "-o", "/dev/null", "-m", "12", "-w", "%{http_code} %{time_total}s",
                                                                                   "https://rr1---sn-n4v7snls.googlevideo.com/generate_204"]) { tail.s += $0 }) ?? -1
                log.write("子进程连 googlevideo：exit \(code) \(tail.s)")
                // probe:<ID>：照「转写一段」的参数真下 10 秒音频（ffmpeg 分段下载，最容易被代理坑）
                if parts.count == 2, let dir = logURL?.deletingLastPathComponent().appendingPathComponent("probe-\(parts[1])") {
                    do {
                        let size = try sidecar.probeSectionDownload(id: parts[1], into: dir) { line in
                            if line.contains("ERROR") || line.contains("failed") || line.contains("Destination") { log.write("  " + line.prefix(160)) }
                        }
                        log.write("分段下载：成功 \(size) 字节")
                    } catch { log.write("分段下载：失败 \(error)") }
                    do {
                        let r = try sidecar.probeVideoDownload(id: parts[1], into: dir) { line in
                            if line.contains("ERROR") || line.contains("failed") { log.write("  " + line.prefix(160)) }
                        }
                        log.write("视频分段下载：成功 \(r)")
                    } catch { log.write("视频分段下载：失败 \(error)") }
                }
                log.write("done")
                return true
            }
            if parts.count == 2, parts[0] == "scan" {
                // 批量粗筛进池：scan:<频道或 ID，逗号或空格分隔>，CLIPKIT_JOB_LATEST 取频道最近几场（默认 20）
                do {
                    let pool = Pool(sidecar: sidecar)
                    let inputs = parts[1].split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
                    let latest = Int(ProcessInfo.processInfo.environment["CLIPKIT_JOB_LATEST"] ?? "") ?? 20
                    let ids = try pool.expand(inputs, latest: latest)
                    let todo = pool.pending(ids)
                    log.write("共 \(ids.count) 场，已有 \(ids.count - todo.count)，要抓 \(todo.count)")
                    try pool.fetch(todo) { log.write($0) }
                    log.write("done")
                    return true
                } catch {
                    log.write("failed: \(error)")
                    return false
                }
            }
            if parts.count == 2, parts[0] == "asr-cut" {
                // 转写剪辑里的块：asr-cut:<ID>[:A,B]，和剪辑页 / 转写菜单的「转写剪辑里的块」同一条路
                let f = parts[1].split(separator: ":").map(String.init)
                let blocks = f.count > 1 ? f[1].split(separator: ",").map(String.init) : []
                do {
                    let last = Last()
                    try sidecar.run(.asrCut(id: f[0], blocks: blocks)) { p in
                        if last.swap(p.stage) != p.stage { log.write("\(p.stage) \(p.detail.prefix(100))") }
                    }
                    log.write("done")
                    return true
                } catch {
                    log.write("failed: \(error)")
                    return false
                }
            }
            if parts.count == 2, parts[0] == "asr" {
                // 转写一段：asr:<ID>:<起秒>-<止秒>，和 app 里 ⌘T 走同一条路（下载这段音频 → ASR → 合并）
                let f = parts[1].split(separator: ":").map(String.init)
                let r = f.count == 2 ? f[1].split(separator: "-").compactMap { Double($0) } : []
                guard r.count == 2 else { log.write("failed: 要写成 asr:<ID>:<起秒>-<止秒>"); return false }
                do {
                    let last = Last()
                    try sidecar.run(.asrRange(id: f[0], from: r[0], to: r[1])) { p in
                        // 阶段变了才记，下载 / 识别的逐行刷新不记
                        let key = p.stage + (p.fraction.map { String(format: " %.0f%%", $0 * 100) } ?? "")
                        if last.swap(p.stage) != p.stage || p.stage.contains("重试") || p.detail.contains("重试") {
                            log.write("\(key) \(p.detail.prefix(100))")
                        }
                    }
                    log.write("done")
                    return true
                } catch {
                    log.write("failed: \(error)")
                    return false
                }
            }
            if parts.count == 2, parts[0] == "fetch" {
                // 下载割点表要用的片段：fetch:<ID>，和导出时自动排的下载走同一条路（用 app 的登录，终端里会被拦成 not a bot）
                do {
                    let last = Last()
                    try sidecar.run(.fetchCut(id: parts[1])) { p in
                        if last.swap(p.stage) != p.stage || p.detail.contains("重试") {
                            log.write("\(p.stage) \(p.detail.prefix(100))")
                        }
                    }
                    log.write("done")
                    return true
                } catch {
                    log.write("failed: \(error)")
                    return false
                }
            }
            guard parts.count == 2, parts[0] == "comments" else { log.write("failed: 不认识的任务 \(spec)"); return false }
            do {
                for id in parts[1].split(separator: ",").map(String.init) {
                    log.write("[\(id)] 抓评论")
                    try sidecar.fetchComments(id: id) { line in
                        if line.contains("omment") || line.hasPrefix("ERROR") { log.write(line) }
                    }
                    let s = try sidecar.library.load(id)
                    log.write("[\(id)] 评论 \(s.comments.count)，带时间戳 \(s.comments.filter { !$0.stamps.isEmpty }.count)")
                }
                log.write("done")
                return true
            } catch {
                log.write("failed: \(error)")
                return false
            }
        }.value
        _ = ok
        NSApp.terminate(nil)
    }

    final class Last: @unchecked Sendable {
        let lock = NSLock(); var v = ""
        func swap(_ n: String) -> String { lock.lock(); defer { lock.unlock() }; let o = v; v = n; return o }
    }

    final class Log: @unchecked Sendable {
        let url: URL?
        let lock = NSLock()
        init(url: URL?) {
            self.url = url
            if let url { try? Data().write(to: url) }
        }
        func write(_ s: String) {
            lock.lock(); defer { lock.unlock() }
            FileHandle.standardError.write(Data((s + "\n").utf8))
            guard let url, let h = try? FileHandle(forWritingTo: url) else { return }
            h.seekToEndOfFile(); h.write(Data((s + "\n").utf8)); try? h.close()
        }
    }
}
