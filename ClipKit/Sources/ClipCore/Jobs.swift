import Foundation

/// 后台任务的种类。ASR 会占满 GPU，所以由调用方保证一次只跑一个。
public enum JobKind: Sendable, Equatable, Codable {
    case scout(url: String)
    /// 整场转写：下载整场音频 → 30 分钟一段 → 逐段 ASR（已转过的跳过）
    case asrFull(id: String)
    /// 只转写一段：下载这段音频 → ASR → asr/seg_<起始秒>.ja.srt
    case asrRange(id: String, from: Seconds, to: Seconds)
    /// 转写剪辑里的块（blocks 为空 = 所有启用的块）：只补还没 ASR 的部分，本地有素材就直接切
    case asrCut(id: String, blocks: [String] = [])
    /// 逐分钟嵌入（进程内，不走边车）
    case embed(id: String)
    /// 按割点表下载视频片段（带前后余量，相邻段合并），写进 video/manifest.json
    case fetchCut(id: String)
    /// 故事板缩略图：level 为 sb1（整场，约 5 MB）或 sb0（只拉 from–to 那几张）
    case storyboard(id: String, level: String, from: Seconds? = nil, to: Seconds? = nil)
    /// 评论（热门前 3000 条，纯文字）→ src/comments.info.json，给粗筛用
    case comments(id: String)
    /// 批量粗筛进池（频道 / 链接 / ID，频道取最近 latest 场），只抓文字
    case scan(inputs: [String], latest: Int)

    public var title: String {
        switch self {
        case .scout: return "侦察"
        case .asrFull: return "整场转写"
        case .asrRange(_, let a, let b): return "转写 \(TimeFormat.hms(a))–\(TimeFormat.hms(b))"
        case .asrCut(_, let b): return b.isEmpty ? "转写剪辑的块" : "转写 \(b.joined(separator: " ")) 块"
        case .embed: return "嵌入"
        case .fetchCut: return "下载片段"
        case .storyboard(_, let level, _, _): return level == "sb1" ? "缩略图" : "预览图"
        case .comments: return "评论"
        case .scan(let inputs, _): return inputs.count == 1 && Sidecar.videoID(from: inputs[0]) == nil ? "粗筛频道" : "粗筛 \(inputs.count) 场"
        }
    }

    public var streamID: String? {
        switch self {
        case .scout(let url): return Sidecar.videoID(from: url)
        case .asrFull(let id), .asrRange(let id, _, _), .asrCut(let id, _), .embed(let id), .fetchCut(let id), .storyboard(let id, _, _, _), .comments(let id): return id
        case .scan: return nil
        }
    }
}

/// 任务进度。`fraction` 为 nil 表示阶段内无法估计进度（比如下载、对齐）。
public struct JobProgress: Sendable, Equatable {
    public var stage: String
    public var fraction: Double?
    public var detail: String

    public init(stage: String, fraction: Double?, detail: String) {
        self.stage = stage
        self.fraction = fraction
        self.detail = detail
    }
}

/// 正在跑的子进程，用来取消。
public final class JobHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var _cancelled = false

    public init() {}

    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }

    func attach(_ p: Process) {
        lock.lock(); process = p; let c = _cancelled; lock.unlock()
        if c { p.terminate() }
    }

    public func cancel() {
        lock.lock(); _cancelled = true; let p = process; lock.unlock()
        // 先 SIGINT 让 Python 收尾，子进程（transcribe.py）会随父进程组一起收到
        if let p, p.isRunning { p.interrupt(); DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } } }
    }
}

public struct JobCancelled: Error, CustomStringConvertible {
    public var description: String { "已取消" }
}

extension Sidecar {
    var scripts: URL { library.root }

    /// 运行一个任务。进度通过回调报告；失败抛错，取消抛 `JobCancelled`。
    /// yt-dlp 解不开 YouTube 的新验证时（只拿到缩略图），自动升级一次再跑。
    public func run(_ job: JobKind, handle: JobHandle = JobHandle(),
                    onProgress: @escaping @Sendable (JobProgress) -> Void) throws {
        try withFreshYtdlp(onLine: { onProgress(JobProgress(stage: "升级 yt-dlp", fraction: nil, detail: Self.shorten($0))) }) {
            try runOnce(job, handle: handle, onProgress: onProgress)
        }
    }

    func runOnce(_ job: JobKind, handle: JobHandle, onProgress: @escaping @Sendable (JobProgress) -> Void) throws {
        switch job {
        case .scout(let url):
            onProgress(JobProgress(stage: "下载元数据、字幕、弹幕", fraction: nil, detail: ""))
            _ = try scout(url: url, handle: handle) { line in
                onProgress(JobProgress(stage: "下载元数据、字幕、弹幕", fraction: nil, detail: Self.shorten(line)))
            }

        case .asrFull(let id):
            // 已经转过一部分（或本地有素材）：整场也只补缺口，不再下整场音频
            if let s = try? library.load(id), !s.asrCoverage.isEmpty || !MediaManifest.load(from: s.dir).files.isEmpty {
                try transcribeGaps(id: id, ranges: [0...s.duration], handle: handle, onProgress: onProgress)
                return
            }
            let dir = library.streamsDir.appendingPathComponent(id)
            var args = [scripts.appendingPathComponent("asr_full.py").path, dir.path, "--json-progress"]
            if let browser { args += ["--cookies-from-browser", browser] }
            else if FileManager.default.fileExists(atPath: cookies.path) { args += ["--cookies", cookies.path] }
            let tracker = FullASRTracker()
            try runChecked(python, args, handle: handle) { line in
                if let p = tracker.consume(line) { onProgress(p) }
            }

        case .embed(let id):
            let s = try library.load(id)
            _ = try EmbeddingIndex.cached(for: s) { p in
                onProgress(JobProgress(stage: "嵌入台词", fraction: p, detail: ""))
            }

        case .fetchCut(let id):
            try fetchCut(id: id, handle: handle, onProgress: onProgress)

        case .storyboard(let id, let level, let from, let to):
            let dir = library.streamsDir.appendingPathComponent(id)
            guard let sb = Storyboard.level(level, in: dir) else { throw Failure.failed("这场没有 \(level) 故事板") }
            let range = (from != nil && to != nil) ? sb.sheets(covering: from!, to!) : nil
            onProgress(JobProgress(stage: "下载缩略图", fraction: 0, detail: level))
            try sb.fetch(streamDir: dir, sheets: range) { p in
                onProgress(JobProgress(stage: "下载缩略图", fraction: p, detail: level))
            }

        case .scan(let inputs, let latest):
            let pool = Pool(sidecar: self)
            onProgress(JobProgress(stage: "列出场次", fraction: nil, detail: ""))
            let todo = pool.pending(try pool.expand(inputs, latest: latest))
            let k = LineTail(keep: 100_000)   // 只用来数已经开始了几场
            try pool.fetch(todo, handle: handle) { line in
                if line.hasPrefix("[") { k.push(line) }
                onProgress(JobProgress(stage: "粗筛（只抓文字）", fraction: todo.isEmpty ? 1 : Double(max(0, k.lines.count - 1)) / Double(todo.count),
                                       detail: Self.shorten(line.trimmingCharacters(in: .whitespaces))))
            }

        case .comments(let id):
            onProgress(JobProgress(stage: "下载评论", fraction: nil, detail: ""))
            try fetchComments(id: id, handle: handle) { line in
                // 「Downloading comment API JSON page 7 (140/3000)」
                onProgress(JobProgress(stage: "下载评论", fraction: nil, detail: Self.shorten(line)))
            }

        case .asrRange(let id, let from, let to):
            try transcribeGaps(id: id, ranges: [from...to], handle: handle, onProgress: onProgress)

        case .asrCut(let id, let blocks):
            let s = try library.load(id)
            guard let cut = Cut.load(from: s.dir) else { throw Failure.failed("这场还没有割点表") }
            let segs = blocks.isEmpty ? cut.enabled : cut.segments.filter { blocks.contains($0.id) }
            guard !segs.isEmpty else { throw Failure.failed("没有要转写的块") }
            try transcribeGaps(id: id, ranges: ASRPlan.blockRanges(segs), handle: handle, onProgress: onProgress)
        }
    }

    /// 只转写 [from, to] 里还没有 ASR 的段：已转过的跳过；本地有视频 / 整场音频的段直接用 ffmpeg 切出来（不花流量），
    /// 其余的才从 YouTube 分段下载那一小段音频。每段转完记下段尾（asr/seg_<秒>.span），下次不会把段尾的静音当成缺口。
    func transcribeGaps(id: String, ranges: [ClosedRange<Seconds>], handle: JobHandle,
                        onProgress: @escaping @Sendable (JobProgress) -> Void) throws {
        let s = try library.load(id)
        let dir = s.dir
        let pieces = ASRPlan.make(stream: s, ranges: ranges)
        if pieces.isEmpty {
            onProgress(JobProgress(stage: "这段已经转写过了", fraction: 1, detail: ""))
            return
        }
        let audio = dir.appendingPathComponent("audio"), asrDir = dir.appendingPathComponent("asr")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let total = pieces.reduce(0) { $0 + $1.range.upperBound - $1.range.lowerBound }
        for (k, piece) in pieces.enumerated() {
            let tag = pieces.count > 1 ? "（\(k + 1)/\(pieces.count) 段，共 \(TimeFormat.hms(total))）" : ""
            let start = Int(piece.range.lowerBound), end = Int(piece.range.upperBound)
            let seg = audio.appendingPathComponent(String(format: "seg_%05d.m4a", start))
            if !FileManager.default.fileExists(atPath: seg.path) {
                if let local = piece.local {
                    onProgress(JobProgress(stage: "从本地素材切音频\(tag)", fraction: nil, detail: local.lastPathComponent))
                    try runChecked(ffmpeg, ["-y", "-v", "error", "-ss", String(Double(start) - piece.offset), "-to", String(Double(end) - piece.offset),
                                            "-i", local.path, "-vn", "-c:a", "aac", "-b:a", "128k", seg.path], handle: handle) { _ in }
                } else {
                    onProgress(JobProgress(stage: "下载音频\(tag)", fraction: nil, detail: "\(TimeFormat.hms(Double(start)))–\(TimeFormat.hms(Double(end)))"))
                    try retryingNetwork(handle: handle, onRetry: { n, why in
                        onProgress(JobProgress(stage: "下载音频\(tag)", fraction: nil, detail: "网络断了，第 \(n) 次重试：\(why)"))
                    }) {
                        try? FileManager.default.removeItem(at: seg)
                        try runChecked(ytdlp, ytdlpBase() + Self.sectionArgs + [
                            "-f", "ba[ext=m4a]/ba",
                            "--download-sections", "*\(start)-\(end)",
                            "-o", seg.path, "https://www.youtube.com/watch?v=\(id)",
                        ], handle: handle) { line in
                            onProgress(JobProgress(stage: "下载音频\(tag)", fraction: nil, detail: Self.shorten(line)))
                        }
                    }
                }
            }
            var args = [scripts.appendingPathComponent("transcribe.py").path, seg.path,
                        "-o", asrDir.path, "--json-progress"]
            let ctx = dir.appendingPathComponent("context.txt")
            if FileManager.default.fileExists(atPath: ctx.path) { args += ["--context", ctx.path] }
            try runChecked(python, args, handle: handle) { line in
                if var p = FullASRTracker.single(line) { p.stage += tag; onProgress(p) }
            }
            try? "\(end)\n".write(to: asrDir.appendingPathComponent(String(format: "seg_%05d.span", start)), atomically: true, encoding: .utf8)
        }
        try runChecked(python, [scripts.appendingPathComponent("merge_view.py").path, dir.path], handle: handle) { _ in }
    }

    var ffmpeg: URL {
        URL(fileURLWithPath: ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/ffmpeg")
    }

    /// 跑子进程；非 0 退出时把最后几行输出拼进错误里。
    func runChecked(_ exe: URL, _ args: [String], handle: JobHandle,
                    onLine: @escaping @Sendable (String) -> Void) throws {
        if handle.isCancelled { throw JobCancelled() }
        let tail = LineTail()
        let status = try Self.run(exe, args, handle: handle) { line in tail.push(line); onLine(line) }
        if handle.isCancelled { throw JobCancelled() }
        if status != 0 {
            let t = tail.joined
            if let f = Self.classify(t, browser: browser) { throw f }
            throw Failure.failed(t)
        }
    }

    /// 下载割点表需要、但清单里还没有的片段。每段下载完用 ffprobe 核对时长，短了就报错
    /// （分段下载偶尔会被截断而不报错：实测 34 分钟的片段只下了 13 分 45 秒）。
    func fetchCut(id: String, handle: JobHandle, onProgress: @escaping @Sendable (JobProgress) -> Void) throws {
        let s = try library.load(id)
        guard let cut = Cut.load(from: s.dir) else { throw Failure.failed("这场还没有割点表") }
        var manifest = MediaManifest.load(from: s.dir)
        let plan = DownloadPlan.make(cut: cut, manifest: manifest, duration: s.duration)
        let video = s.dir.appendingPathComponent("video")
        try FileManager.default.createDirectory(at: video, withIntermediateDirectories: true)
        for (k, r) in plan.ranges.enumerated() {
            let name = String(format: "cut_%05d_%05d.mp4", Int(r.start), Int(r.end.rounded(.up)))
            let dest = video.appendingPathComponent(name)
            let stage = "第 \(k + 1)/\(plan.ranges.count) 段 · \(r.ids.joined(separator: " "))"
            onProgress(JobProgress(stage: stage, fraction: Double(k) / Double(plan.ranges.count), detail: "\(TimeFormat.hms(r.start))–\(TimeFormat.hms(r.end))"))
            try retryingNetwork(handle: handle, onRetry: { n, why in
                onProgress(JobProgress(stage: stage, fraction: Double(k) / Double(plan.ranges.count), detail: "网络断了，第 \(n) 次重试：\(why)"))
            }) {
            try? FileManager.default.removeItem(at: dest)
            try runChecked(ytdlp, ytdlpBase() + Self.sectionArgs + Self.videoArgs(id: id, from: r.start, to: r.end, dest: dest),
                           handle: handle) { line in
                onProgress(JobProgress(stage: stage, fraction: Double(k) / Double(plan.ranges.count), detail: Self.shorten(line)))
            }
            }
            let info = try Probe.run(dest)
            let expected = r.end - r.start
            guard info.duration >= expected - 1.5 else {
                throw Failure.failed("\(name) 只有 \(TimeFormat.hms(info.duration))，应为 \(TimeFormat.hms(expected))：下载被截断，重试一次")
            }
            manifest.files.removeAll { $0.file == name }
            manifest.files.append(MediaFile(file: name, start: r.start, end: r.start + info.duration, fps: info.fps,
                                            width: info.width, height: info.height, audioRate: info.audioRate))
            try manifest.save(to: s.dir)
        }
        onProgress(JobProgress(stage: "完成", fraction: 1, detail: plan.ranges.isEmpty ? "素材都已齐全" : "\(plan.ranges.count) 个文件"))
    }

    /// 自检：用和「转写一段」完全一样的参数下 10 秒音频到 `dir`，返回文件大小。给 app 的无界面 probe 用
    public func probeSectionDownload(id: String, into dir: URL, onLine: @escaping @Sendable (String) -> Void) throws -> Int64 {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("probe.m4a")
        try? FileManager.default.removeItem(at: out)
        try runChecked(ytdlp, ytdlpBase() + Self.sectionArgs + [
            "-f", "ba[ext=m4a]/ba", "--download-sections", "*60-70", "-o", out.path, "https://www.youtube.com/watch?v=\(id)",
        ], handle: JobHandle(), onLine: onLine)
        return ((try? FileManager.default.attributesOfItem(atPath: out.path))?[.size] as? Int64) ?? 0
    }

    /// 下载割点片段的 yt-dlp 参数（达芬奇对 H.264 最稳；没有再退到其他编码）
    static func videoArgs(id: String, from: Double, to: Double, dest: URL) -> [String] {
        ["-f", "bv*[vcodec^=avc1][height<=1080]+ba[ext=m4a]/bv*[height<=1080]+ba/b",
         "--download-sections", "*\(from)-\(to)", "--force-keyframes-at-cuts",
         "--merge-output-format", "mp4", "-o", dest.path, "https://www.youtube.com/watch?v=\(id)"]
    }

    /// 自检：照「下载割点片段」的参数下 10 秒视频，返回时长和分辨率
    public func probeVideoDownload(id: String, into dir: URL, onLine: @escaping @Sendable (String) -> Void) throws -> String {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("probe.mp4")
        try? FileManager.default.removeItem(at: out)
        try runChecked(ytdlp, ytdlpBase() + Self.sectionArgs + Self.videoArgs(id: id, from: 60, to: 70, dest: out),
                       handle: JobHandle(), onLine: onLine)
        let info = try Probe.run(out)
        let size = ((try? FileManager.default.attributesOfItem(atPath: out.path))?[.size] as? Int64) ?? 0
        return String(format: "%.2f 秒 %dx%d %d fps，%lld 字节", info.duration, info.width, info.height, info.fps, size)
    }

    /// 分段下载走 ffmpeg：中途断线自动重连，30 秒没数据就当断了（默认会一直挂着）
    static let sectionArgs = ["--downloader-args",
                              "ffmpeg_i:-reconnect 1 -reconnect_streamed 1 -reconnect_on_network_error 1 -reconnect_delay_max 10 -rw_timeout 30000000"]

    static func shorten(_ line: String) -> String {
        String(line.replacingOccurrences(of: #"^\[[^\]]+\]\s*"#, with: "", options: .regularExpression).prefix(90))
    }
}

/// 把 asr_full.py 的 `@@` 进度行换算成整体进度：(已完成段数 + 当前段进度) / 总段数。
final class FullASRTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var index = 0, total = 1

    static func parse(_ line: String) -> [String: Any]? {
        guard line.hasPrefix("@@ ") else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(line.dropFirst(3).utf8)) as? [String: Any]
    }

    /// 单个 transcribe.py 的进度
    static func single(_ line: String) -> JobProgress? {
        guard let e = parse(line), let stage = e["stage"] as? String else { return nil }
        switch stage {
        case "extract": return JobProgress(stage: "抽音轨", fraction: 0, detail: "")
        case "load": return JobProgress(stage: "加载模型、识别第一块", fraction: 0.02, detail: "")
        case "asr": return JobProgress(stage: "识别", fraction: (e["progress"] as? Double).map { $0 * 0.9 }, detail: "")
        case "align": return JobProgress(stage: "对齐时间戳", fraction: 0.92, detail: "")
        case "done": return JobProgress(stage: "完成", fraction: 1, detail: "\(e["cues"] ?? 0) 条字幕")
        default: return nil
        }
    }

    func consume(_ line: String) -> JobProgress? {
        guard let e = Self.parse(line), let stage = e["stage"] as? String else { return nil }
        lock.lock(); defer { lock.unlock() }
        switch stage {
        case "download":
            return JobProgress(stage: "下载整场音频", fraction: nil, detail: "")
        case "part":
            index = (e["index"] as? Int) ?? index
            total = max(1, (e["total"] as? Int) ?? total)
            let start = (e["start"] as? Double) ?? Double((e["start"] as? Int) ?? 0)
            return JobProgress(stage: "第 \(index)/\(total) 段", fraction: Double(index - 1) / Double(total),
                               detail: "从 \(TimeFormat.hms(start)) 开始")
        case "asr", "align", "extract", "load":
            let inner = Self.single(line)?.fraction ?? 0
            return JobProgress(stage: "第 \(index)/\(total) 段", fraction: (Double(index - 1) + inner) / Double(total), detail: Self.single(line)?.stage ?? "")
        case "merged":
            return JobProgress(stage: "生成通读稿", fraction: 1, detail: "")
        default:
            return nil
        }
    }
}
