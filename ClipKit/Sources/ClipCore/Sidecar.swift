import Foundation
#if canImport(CFNetwork)
import CFNetwork
#endif

/// Python 边车：项目里的 .venv（yt-dlp、mlx-qwen3-asr）和现有脚本。
/// Swift 只负责编排；以后换成纯 Swift 实现时，调用方不用改。
public struct Sidecar: Sendable {
    public let library: Library
    /// YouTube 登录从哪来：浏览器名（如 "chrome"）= 每次直接读浏览器里最新的登录状态；nil = 用项目里的 cookies.txt
    public let browser: String?

    /// 默认读环境变量 CLIPKIT_COOKIES_FROM_BROWSER（app 按设置传入）
    public init(library: Library, browser: String? = ProcessInfo.processInfo.environment["CLIPKIT_COOKIES_FROM_BROWSER"]) {
        self.library = library
        self.browser = (browser?.isEmpty ?? true) ? nil : browser
    }

    public var python: URL { library.root.appendingPathComponent(".venv/bin/python") }
    public var ytdlp: URL { library.root.appendingPathComponent(".venv/bin/yt-dlp") }
    public var cookies: URL { library.root.appendingPathComponent("cookies.txt") }

    public var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: ytdlp.path) }

    /// yt-dlp 的公共参数：用 Node 跑 YouTube 的 JS 验证；有 cookies.txt 就带上。
    func ytdlpBase() -> [String] {
        var args = ["--js-runtimes", "node", "--no-progress"]
        if let browser {
            // 每次现读浏览器的 cookie：不会像导出的文件那样半小时就被轮换作废
            args += ["--cookies-from-browser", browser]
        } else if FileManager.default.fileExists(atPath: cookies.path) {
            args += ["--cookies", cookies.path]
        }
        return args
    }

    /// 运行子进程，逐行回调 stdout+stderr；返回退出码。
    @discardableResult
    public static func run(_ exe: URL, _ args: [String], cwd: URL? = nil, handle: JobHandle? = nil,
                           onLine: (@Sendable (String) -> Void)? = nil) throws -> Int32 {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        var env = ProcessInfo.processInfo.environment
        // app 从 Finder 启动时 PATH 很短：补上 Homebrew，yt-dlp 才找得到 node 和 ffmpeg
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        env["PYTHONUNBUFFERED"] = "1"
        // Python 在 macOS 上自己会读系统代理，ffmpeg 不会：yt-dlp 分段下载交给 ffmpeg 时直连 googlevideo，
        // 在要走代理的网络里就「Operation timed out」。从 Finder 启动的 app 没有代理环境变量，这里补上
        for (k, v) in Self.systemProxyEnv(env) { env[k] = v }
        p.environment = env
        try p.run()
        handle?.attach(p)
        var buffer = Data()
        let handle = pipe.fileHandleForReading
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            // yt-dlp 的进度用 \r 刷新，一并当作换行
            while let i = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let line = String(decoding: buffer[..<i], as: UTF8.self)
                buffer.removeSubrange(...i)
                if !line.isEmpty { onLine?(line) }
            }
        }
        if !buffer.isEmpty { onLine?(String(decoding: buffer, as: UTF8.self)) }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// 给子进程的代理变量。ffmpeg 只认小写的 `http_proxy`（https 也用它），而 launchd / 很多代理软件只设大写的
    /// `HTTPS_PROXY`：已有的变量大小写都补齐；一个都没有就从系统设置里读。返回要补上的键值，已有的不覆盖。
    public static func systemProxyEnv(_ env: [String: String], system: [String: Any]? = nil) -> [String: String] {
        func existing(_ name: String) -> String? {
            env.first { $0.key.lowercased() == name && !$0.value.isEmpty }?.value
        }
        var url = existing("https_proxy") ?? existing("http_proxy") ?? existing("all_proxy").flatMap { $0.hasPrefix("http") ? $0 : nil }
        var skip = existing("no_proxy")
        if url == nil {
            #if canImport(CFNetwork)
            let d = system ?? (CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) ?? [:]
            #else
            let d = system ?? [:]
            #endif
            func proxy(_ kind: String) -> String? {
                guard (d["\(kind)Enable"] as? Int) == 1, let host = d["\(kind)Proxy"] as? String, !host.isEmpty else { return nil }
                return "http://\(host)" + ((d["\(kind)Port"] as? Int).map { ":\($0)" } ?? "")
            }
            url = proxy("HTTPS") ?? proxy("HTTP")
            skip = (["localhost", "127.0.0.1", "::1", ".local"]
                    + ((d["ExceptionsList"] as? [String]) ?? []).filter { !$0.contains("/") && !$0.contains("*") }).joined(separator: ",")
        }
        guard let url else { return [:] }
        var out: [String: String] = [:]
        for k in ["http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY"] where env[k] == nil { out[k] = url }
        if let skip { for k in ["no_proxy", "NO_PROXY"] where env[k] == nil { out[k] = skip } }
        return out
    }

    public enum Failure: Error, CustomStringConvertible {
        case notInstalled(String)
        case botCheck
        /// macOS 的隐私保护不让读浏览器的数据文件夹（不弹窗，直接拒绝）
        case browserBlocked(String)
        /// 文件读到了，但钥匙串里的解密密钥没拿到
        case keychainDenied(String)
        /// YouTube 改了播放页的 JS 验证，这个版本的 yt-dlp 解不开：拿不到视频 / 音频，只剩缩略图
        case outdated(String)
        /// 连不上 YouTube 的服务器（超时、被重置）：多半是代理 / 网络的问题，重试常常就好
        case network(String)
        case failed(String)

        public var description: String {
            switch self {
            case .notInstalled(let s): return "边车没装好：\(s)"
            case .botCheck: return "YouTube 要求登录验证（登录过期了）：在 app 的「设置 › 来源」里换一份新的 cookies.txt（无痕窗口登录 YouTube 后导出，再关掉无痕窗口），命令行用 clipkit cookies <文件> 导入"
            case .browserBlocked(let b): return "macOS 不让 ClipKit 读 \(b) 的数据（直接拒绝，不会弹窗）。多半是 app 重新构建过、之前给的权限对不上了。办法：在「系统设置 › 隐私与安全性 › 完全磁盘访问权限」里加上 ClipKit（已有就删掉重加），退出重开 ClipKit；或临时改用 cookies.txt（约半小时失效）"
            case .keychainDenied(let b): return "读到了 \(b) 的 cookie，但解不开：钥匙串弹窗里要点「允许」（「\(b == "chrome" ? "Chrome" : b) Safe Storage」）；之前点过「拒绝」的话，在「钥匙串访问」里删掉对 ClipKit 的拒绝再试"
            case .network(let line): return "连不上 YouTube 的视频服务器，已经自动重试过（\(line)）。看看代理 / 网络是不是正常，再点一次"
            case .outdated(let v): return "YouTube 改了播放页的验证，yt-dlp\(v.isEmpty ? "" : " " + v) 解不开（只拿到缩略图，没有视频）。ClipKit 已经试过自动升级 yt-dlp；还不行的话通常要等 yt-dlp 出新版（一般一两天），之后再点一次就好"
            case .failed(let s): return Self.summarize(s)
            }
        }

        /// 原始输出（任务列表里展开看）
        public var fullLog: String? { if case .failed(let s) = self, Self.summarize(s) != s { return s } else { return nil } }

        /// yt-dlp 的输出动辄几十行（JS 挑战警告、堆栈）：只留 ERROR 行，去掉「ERROR: [youtube] ID: 」前缀；
        /// 没有 ERROR 行就取最后一行。
        public static func summarize(_ log: String) -> String {
            let lines = log.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard lines.count > 2 else { return log }
            let errors = lines.filter { $0.hasPrefix("ERROR:") }.map { l -> String in
                var t = String(l.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                if let r = t.range(of: #"^\[[^\]]+\] [\w-]{6,}: "#, options: .regularExpression) { t.removeSubrange(r) }
                return t
            }
            var seen = Set<String>()
            let unique = errors.filter { seen.insert($0).inserted }
            let picked = unique.isEmpty ? [lines.last!] : Array(unique.prefix(3))
            return picked.map { $0.count > 240 ? String($0.prefix(240)) + "…" : $0 }.joined(separator: "\n")
        }
    }

    /// 把 yt-dlp 的报错归类成看得懂的提示
    static func classify(_ log: String, browser: String?) -> Failure? {
        if let browser {
            // 被隐私保护挡住时 yt-dlp 列不出文件夹，报的是「找不到 cookies 数据库」，其实数据库就在那
            if log.contains("could not find") && log.contains("cookies") || log.contains("Operation not permitted") {
                return .browserBlocked(browser)
            }
            if log.contains("Failed to decrypt") || log.contains("keyring") || log.contains("Safe Storage") {
                return .keychainDenied(browser)
            }
        }
        // n 验证失败时 yt-dlp 只给 WARNING，最后的 ERROR 是「Requested format is not available」，看不出原因
        if log.contains("challenge solving failed") || log.contains("Only images are available") {
            return .outdated("")
        }
        if log.contains("not a bot") || log.contains("Sign in") { return .botCheck }
        let net = ["Operation timed out", "timed out", "Connection reset", "Connection refused", "Network is unreachable",
                   "Remote end closed connection", "Temporary failure in name resolution", "nodename nor servname"]
        if let line = log.split(separator: "\n").last(where: { l in net.contains { l.contains($0) } }) {
            return .network(String(line.replacingOccurrences(of: #"https?://\S+"#, with: "…", options: .regularExpression).prefix(120)))
        }
        return nil
    }

    /// 装着的 yt-dlp 版本（读 site-packages 里的 dist-info，不用起进程）
    public var ytdlpVersion: String? {
        let dir = library.root.appendingPathComponent(".venv/lib")
        let sub = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.first { $0.hasPrefix("python") }
        guard let sub, let items = try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("\(sub)/site-packages").path) else { return nil }
        return items.first { $0.hasPrefix("yt_dlp-") && $0.hasSuffix(".dist-info") }
            .map { String($0.dropFirst(7).dropLast(10)) }
    }

    /// 升级 yt-dlp（和它的 JS 验证组件）。YouTube 隔几周就改一次验证，旧版就只能拿到缩略图。
    /// 6 小时内最多自动升一次；返回升级后版本有没有变。
    @discardableResult
    public func updateYtdlp(force: Bool = false, onLine: (@Sendable (String) -> Void)? = nil) -> Bool {
        let fm = FileManager.default
        let stampFile = library.root.appendingPathComponent(".venv/.clipkit-ytdlp-update")
        if !force, let d = (try? fm.attributesOfItem(atPath: stampFile.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(d) < 6 * 3600 { return false }
        let home = fm.homeDirectoryForCurrentUser.path
        guard let uv = ["\(home)/.local/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv"].first(where: { fm.isExecutableFile(atPath: $0) }) else {
            onLine?("没找到 uv，没法自动升级 yt-dlp"); return false
        }
        fm.createFile(atPath: stampFile.path, contents: nil)
        let before = ytdlpVersion
        onLine?("升级 yt-dlp（现在 \(before ?? "?")）…")
        _ = try? Self.run(URL(fileURLWithPath: uv), ["pip", "install", "--python", python.path, "-U", "yt-dlp[default]", "yt-dlp-ejs"]) { onLine?($0) }
        let after = ytdlpVersion
        onLine?("yt-dlp \(after ?? "?")")
        return after != before
    }

    /// 碰上「yt-dlp 过时」就升级一次再试
    /// 网络抖动（超时、连接被重置）时等一会儿重试，最多 `times` 次
    public func retryingNetwork<T>(times: Int = 3, handle: JobHandle? = nil,
                                   onRetry: ((Int, String) -> Void)? = nil, _ body: () throws -> T) throws -> T {
        var attempt = 1
        while true {
            do { return try body() }
            catch Failure.network(let why) where attempt < times && handle?.isCancelled != true {
                onRetry?(attempt, why)
                Thread.sleep(forTimeInterval: Double(attempt) * 5)
                attempt += 1
            }
        }
    }

    public func withFreshYtdlp<T>(onLine: (@Sendable (String) -> Void)? = nil, _ body: () throws -> T) throws -> T {
        do { return try body() }
        catch Failure.outdated {
            guard updateYtdlp(onLine: onLine) else { throw Failure.outdated(ytdlpVersion ?? "") }
            return try body()
        }
    }

    /// 当前进程能不能读这个浏览器的数据文件夹（nil = 不认识的浏览器 / 没装）。
    /// macOS 的隐私保护拒绝时不弹窗，只能这样先探一下，好在设置里直接说清楚。
    public static func canReadBrowserData(_ browser: String) -> Bool? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir: URL
        switch browser {
        case "chrome": dir = home.appendingPathComponent("Library/Application Support/Google/Chrome")
        case "safari": dir = home.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Cookies")
        default: return nil
        }
        do { _ = try FileManager.default.contentsOfDirectory(atPath: dir.path); return true }
        catch let e as CocoaError where e.code == .fileReadNoPermission { return false }
        catch let e as NSError where e.domain == NSPOSIXErrorDomain && e.code == Int(EPERM) { return false }
        catch {
            // 没装这个浏览器
            if !FileManager.default.fileExists(atPath: dir.path) { return nil }
            return false
        }
    }

    /// 解析链接里的视频 ID（watch?v= / live/ / youtu.be/ / shorts/），不联网。
    public static func videoID(from url: String) -> String? {
        let patterns = [#"[?&]v=([\w-]{11})"#, #"/live/([\w-]{11})"#, #"youtu\.be/([\w-]{11})"#, #"/shorts/([\w-]{11})"#]
        for p in patterns {
            if let r = url.range(of: p, options: .regularExpression) {
                return String(url[r].suffix(11))
            }
        }
        return url.range(of: #"^[\w-]{11}$"#, options: .regularExpression) != nil ? url : nil
    }

    /// 侦察下载：元数据 + 日语字幕 + 聊天回放 → streams/<ID>/src/
    public func scout(url: String, chat: Bool = true, handle: JobHandle? = nil,
                      onLine: (@Sendable (String) -> Void)? = nil) throws -> String {
        guard isInstalled else { throw Failure.notInstalled(ytdlp.path) }
        guard let id = Self.videoID(from: url) else { throw Failure.failed("认不出视频 ID：\(url)") }
        let src = library.streamsDir.appendingPathComponent("\(id)/src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        // 粗筛池里已经有这场：字幕、聊天、评论直接拿过来，只重抓元数据（池里的精简过，缺故事板等字段）
        let pooled = library.poolDir.appendingPathComponent("\(id)/src")
        let fromPool = FileManager.default.fileExists(atPath: pooled.appendingPathComponent("src.info.json").path)
        let langs = "ja,ja-orig,ja-JP" + (chat ? ",live_chat" : "")
        let lastLines = LineTail()
        let textArgs = fromPool ? [] : ["--write-auto-subs", "--write-subs", "--sub-langs", langs, "--sub-format", "vtt/json/best"]
        let status = try Self.run(ytdlp, ytdlpBase() + ["--skip-download", "--ignore-no-formats-error", "--write-info-json"] + textArgs + [
            "-o", src.appendingPathComponent("src.%(ext)s").path,
            "https://www.youtube.com/watch?v=\(id)",
        ], handle: handle, onLine: { line in lastLines.push(line); onLine?(line) })
        if status == 0, fromPool {
            let fm = FileManager.default
            for name in (try? fm.contentsOfDirectory(atPath: pooled.path)) ?? [] where name.hasSuffix(".vtt") || name == "chat.tsv" {
                let to = src.appendingPathComponent(name)
                if !fm.fileExists(atPath: to.path) { try? fm.copyItem(at: pooled.appendingPathComponent(name), to: to) }
            }
            // 池里的评论在精简后的 info 里，存成 comments.info.json
            let cm = src.appendingPathComponent("comments.info.json")
            if !fm.fileExists(atPath: cm.path) { try? fm.copyItem(at: pooled.appendingPathComponent("src.info.json"), to: cm) }
            onLine?("[pool] 字幕、聊天、评论从粗筛池复制，没有重新下载")
        }
        if status != 0 {
            let tail = lastLines.joined
            if let f = Self.classify(tail, browser: browser) { throw f }
            throw Failure.failed(tail)
        }
        return id
    }
}

extension Sidecar {
    /// 只抓评论（按热门排序，最多 `max` 条楼主评论，不要回复）→ streams/<ID>/src/comments.info.json。
    /// 纯文字，几百 KB 到几 MB；不碰视频。
    public func fetchComments(id: String, max: Int = 3000, handle: JobHandle? = nil,
                              onLine: (@Sendable (String) -> Void)? = nil) throws {
        guard isInstalled else { throw Failure.notInstalled(ytdlp.path) }
        let src = library.streamsDir.appendingPathComponent("\(id)/src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let tail = LineTail()
        let status = try Self.run(ytdlp, ytdlpBase() + [
            "--skip-download", "--ignore-no-formats-error", "--write-info-json", "--write-comments",
            "--extractor-args", "youtube:comment_sort=top;max_comments=\(max),all,0",
            "-o", "infojson:" + src.appendingPathComponent("comments.%(ext)s").path,
            "https://www.youtube.com/watch?v=\(id)",
        ], handle: handle, onLine: { line in tail.push(line); onLine?(line) })
        if status != 0 {
            if let f = Self.classify(tail.joined, browser: browser) { throw f }
            throw Failure.failed(tail.joined)
        }
    }
}

extension Sidecar {
    /// 串流预览用的直链（360p 带音频的 mp4，format 18；没有就退到 ≤480p 的 mp4）。
    /// 播放器只按需拉取看到的部分，不下载整段。直链几小时后失效，调用方自己缓存。
    public func previewURL(id: String) throws -> URL {
        try withFreshYtdlp { try previewURLOnce(id: id) }
    }

    func previewURLOnce(id: String) throws -> URL {
        let tail = LineTail()
        let out = LineTail()
        let status = try Self.run(ytdlp, ytdlpBase() + ["-g", "-f", "18/best[height<=480][ext=mp4]/best[height<=480]/best[height<=720]/best",
                                                        "https://www.youtube.com/watch?v=\(id)"]) { line in
            tail.push(line)
            if line.hasPrefix("http") { out.push(line) }
        }
        if status != 0 {
            if let f = Self.classify(tail.joined, browser: browser) { throw f }
            throw Failure.failed(tail.joined)
        }
        guard let u = out.joined.split(separator: "\n").last.flatMap({ URL(string: String($0)) }) else {
            throw Failure.failed("yt-dlp 没有返回直链")
        }
        return u
    }
}

/// 只保留最后几行输出，用来拼错误信息。
final class LineTail: @unchecked Sendable {
    private var buf: [String] = []
    private let lock = NSLock()
    private let keep: Int
    init(keep: Int = 40) { self.keep = keep }
    func push(_ s: String) { lock.lock(); buf.append(s); if buf.count > keep { buf.removeFirst() }; lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return buf }
    var joined: String { lines.joined(separator: "\n") }
}

// MARK: - Cookie

public enum Cookies {
    /// 只保留这些域，其余网站的登录凭证一律不进项目。
    static let keep: Set<String> = [".youtube.com", "youtube.com", "www.youtube.com", ".google.com"]

    public struct Result: Sendable { public let kept: Int; public let dropped: Int }

    /// 从浏览器扩展导出的 Netscape cookies.txt 里挑出 YouTube 的行，写到 `dest`（权限 0600）。
    @discardableResult
    public static func importNetscape(from src: URL, to dest: URL) throws -> Result {
        let text = try String(contentsOf: src, encoding: .utf8)
        var out = ["# Netscape HTTP Cookie File", ""]
        var kept = 0, dropped = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 7 else { continue }
            var domain = String(cols[0])
            if domain.hasPrefix("#HttpOnly_") { domain.removeFirst("#HttpOnly_".count) }
            if keep.contains(domain) { out.append(String(line)); kept += 1 } else { dropped += 1 }
        }
        guard kept > 0 else { throw Sidecar.Failure.failed("文件里没有 youtube.com 的 cookie") }
        try (out.joined(separator: "\n") + "\n").write(to: dest, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        return Result(kept: kept, dropped: dropped)
    }
}
