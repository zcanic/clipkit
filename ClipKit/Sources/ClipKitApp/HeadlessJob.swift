import AppKit
import ClipCore

/// 无界面跑一个联网任务后退出，给 agent / 命令行用：app 有「完全磁盘访问权限」，能现读 Chrome 的 YouTube 登录，
/// 而终端里的 clipkit 读不了（macOS 隐私保护）。必须用 `open` 启动，app 才算「自己」、权限才生效：
///
///     open -n -g ClipKit/build/ClipKit.app --env CLIPKIT_JOB=comments:ID1,ID2 --env CLIPKIT_JOB_LOG=/tmp/job.log
///
/// 支持：comments:<ID,…>（只抓评论，纯文字）。日志逐行写进 CLIPKIT_JOB_LOG，最后一行是 `done` 或 `failed: …`。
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
            if spec == "probe" {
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
