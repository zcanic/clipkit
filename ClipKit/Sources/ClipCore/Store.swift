import Foundation

/// 项目根目录（含 `streams/` 的那个文件夹，比如 ~/clip）。
public struct Library: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    /// 从当前目录往上找含 `streams/` 的文件夹；找不到就用 `CLIPKIT_ROOT`，再不行用 ~/clip。
    public static func locate(from start: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)) -> Library {
        let fm = FileManager.default
        var dir = start.standardizedFileURL
        while true {
            if fm.fileExists(atPath: dir.appendingPathComponent("streams").path) { return Library(root: dir) }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        if let env = ProcessInfo.processInfo.environment["CLIPKIT_ROOT"] { return Library(root: URL(fileURLWithPath: env)) }
        return Library(root: fm.homeDirectoryForCurrentUser.appendingPathComponent("clip"))
    }

    public var streamsDir: URL { root.appendingPathComponent("streams") }
    /// 粗筛池：批量粗筛只抓文字、精简后放这里；和侦察（streams/）分开，整个删掉也无妨
    public var poolDir: URL { root.appendingPathComponent("triage") }

    /// 粗筛池里的场次
    public func poolIDs() -> [String] {
        let fm = FileManager.default
        let ids = (try? fm.contentsOfDirectory(atPath: poolDir.path)) ?? []
        return ids.filter { fm.fileExists(atPath: poolDir.appendingPathComponent("\($0)/src/src.info.json").path) }.sorted()
    }

    /// 先找侦察过的，再找粗筛池
    public func loadAny(_ id: String) throws -> StreamData {
        if FileManager.default.fileExists(atPath: streamsDir.appendingPathComponent("\(id)/src/src.info.json").path) { return try load(id) }
        return try StreamData.load(dir: poolDir.appendingPathComponent(id))
    }

    /// 已侦察过的场次 ID（有 `src/src.info.json` 的文件夹）
    public func streamIDs() -> [String] {
        let fm = FileManager.default
        let ids = (try? fm.contentsOfDirectory(atPath: streamsDir.path)) ?? []
        return ids.filter { fm.fileExists(atPath: streamsDir.appendingPathComponent("\($0)/src/src.info.json").path) }.sorted()
    }

    public func load(_ id: String) throws -> StreamData {
        try StreamData.load(dir: streamsDir.appendingPathComponent(id))
    }
}

public enum ClipError: Error, CustomStringConvertible {
    case missing(String)
    case badArgument(String)

    public var description: String {
        switch self {
        case .missing(let s): return "找不到：\(s)"
        case .badArgument(let s): return s
        }
    }
}

/// 一场直播加载进内存后的全部原始数据。
public struct StreamData: Sendable {
    public let dir: URL
    public let info: StreamInfo
    public let transcript: [Cue]
    public let transcriptSource: TranscriptSource
    public let chat: [ChatMessage]
    /// 有 YouTube 字幕时保留它，用于和 ASR 对照
    public let youtubeSubs: [Cue]
    /// ASR 覆盖的整场区间（这些区间里的台词来自 ASR，其余来自 YouTube 字幕）
    public let asrCoverage: [ClosedRange<Seconds>]
    /// 视频评论（`clipkit comments` 抓的 src/comments.info.json；没抓过就看 src.info.json 里有没有）
    public var comments: [Comment] = []
    /// 章节：YouTube 的 chapters，没有就从简介里的时间戳目录解析
    public var chapters: [Chapter] = []

    /// 这条台词来自哪里（.asr 或 .youtube）
    public func origin(of cue: Cue) -> TranscriptSource {
        asrCoverage.contains { $0.contains(cue.start) } ? .asr : .youtube
    }

    public var id: String { info.id }
    public var duration: Seconds {
        info.duration ?? max(transcript.last?.end ?? 0, chat.last?.time ?? 0, 60)
    }

    public static func load(dir: URL) throws -> StreamData {
        let fm = FileManager.default
        let src = dir.appendingPathComponent("src")
        let infoURL = src.appendingPathComponent("src.info.json")
        guard fm.fileExists(atPath: infoURL.path) else { throw ClipError.missing(infoURL.path) }
        let info = try JSONDecoder().decode(StreamInfo.self, from: Data(contentsOf: infoURL))

        // YouTube 自动字幕：src.ja.vtt / src.ja-orig.vtt ……取第一个
        let vtts = ((try? fm.contentsOfDirectory(atPath: src.path)) ?? []).filter { $0.hasSuffix(".vtt") }.sorted()
        let yt = vtts.first.flatMap { try? String(contentsOf: src.appendingPathComponent($0), encoding: .utf8) }
            .map { VTT.dedupeRolling(VTT.parse($0)) } ?? []

        // 自己的 ASR：asr/part_<秒>.ja.srt（整场分段）和 asr/seg_<秒>.ja.srt（补的单段）
        let (asr, covered) = loadASR(dir.appendingPathComponent("asr"))

        // 聊天：粗筛池里存的是精简表 chat.tsv；侦察下来的是 yt-dlp 原样的 live_chat.json
        let chatTSV = src.appendingPathComponent("chat.tsv")
        let chat = (try? String(contentsOf: chatTSV, encoding: .utf8)).map(ChatTable.parse)
            ?? (try? Data(contentsOf: src.appendingPathComponent("src.live_chat.json"))).map(LiveChat.parse) ?? []

        // ASR 覆盖的区间用 ASR，其余用 YouTube 字幕
        let ytRest = yt.filter { c in !covered.contains { $0.contains(c.start) } }
        let transcript = (asr + ytRest).sorted { $0.start < $1.start }
        let source: TranscriptSource = asr.isEmpty ? (yt.isEmpty ? .none : .youtube) : (ytRest.isEmpty ? .asr : .mixed)
        var out = StreamData(dir: dir, info: info, transcript: transcript, transcriptSource: source,
                             chat: chat.sorted { $0.time < $1.time }, youtubeSubs: yt, asrCoverage: covered)
        let commentsURL = src.appendingPathComponent("comments.info.json")
        let cdata = (try? Data(contentsOf: commentsURL)) ?? (try? Data(contentsOf: infoURL))
        out.comments = cdata.map { Comments.parse(infoJSON: $0, duration: info.duration) } ?? []
        out.chapters = info.chapters?.filter { !$0.title.isEmpty }.nilIfEmpty
            ?? Comments.chapters(fromDescription: info.description ?? "", duration: info.duration)
        return out
    }

    /// 返回 ASR 台词和它覆盖的区间（每个文件：起始偏移 → 最后一条台词结束 + 2 秒）
    static func loadASR(_ dir: URL) -> ([Cue], [ClosedRange<Seconds>]) {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        var cues: [Cue] = []
        var covered: [ClosedRange<Seconds>] = []
        for name in files where name.hasSuffix(".ja.srt") {
            // part_07200.ja.srt → 偏移 7200 秒
            let stem = name.dropLast(".ja.srt".count)
            guard let us = stem.firstIndex(of: "_"), stem.hasPrefix("part_") || stem.hasPrefix("seg_"),
                  let off = Double(stem[stem.index(after: us)...]),
                  let text = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else { continue }
            let part = SRT.parse(text, offset: off)
            cues += part
            covered.append(off...max(off, (part.map(\.end).max() ?? off) + 2))
        }
        return (cues.sorted { $0.start < $1.start }, covered)
    }
}

extension Array {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}
