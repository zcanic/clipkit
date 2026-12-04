import Foundation

/// 已下载的视频片段清单：`streams/<ID>/video/manifest.json`。
/// 每个文件记下它覆盖的整场时间区间，导出时间线时据此找素材、算入点。
public struct MediaFile: Codable, Sendable, Equatable {
    public var file: String       // video/ 下的文件名
    public var start: Seconds     // 文件第 0 秒对应的整场时间
    public var end: Seconds       // 文件实际结束对应的整场时间（以 ffprobe 量到的时长为准）
    public var fps: Int
    public var width: Int
    public var height: Int
    public var audioRate: Int

    public var duration: Seconds { end - start }
}

public struct MediaManifest: Codable, Sendable {
    public var files: [MediaFile] = []

    public init(files: [MediaFile] = []) { self.files = files }

    static func url(_ dir: URL) -> URL { dir.appendingPathComponent("video/manifest.json") }

    public static func load(from dir: URL) -> MediaManifest {
        (try? Data(contentsOf: url(dir))).flatMap { try? JSONDecoder().decode(MediaManifest.self, from: $0) } ?? MediaManifest()
    }

    public func save(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("video"), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(self).write(to: Self.url(dir))
    }

    /// 完整覆盖 [a, b] 的文件（取最短的那个）
    public func covering(_ a: Seconds, _ b: Seconds, lenient: Bool = false) -> MediaFile? {
        if let f = files.filter({ $0.start <= a + 0.01 && $0.end >= b - 0.01 }).min(by: { $0.duration < $1.duration }) { return f }
        guard lenient else { return nil }
        // lenient（只给播放 / 波形用）：块尾拖过了直播结尾（或块头早于开播）：素材本来就只有这么长。一个文件盖住了块的 95% 以上也用它，
        // 不然整块都退回串流，看着像「素材没了」
        let need = max(0.01, b - a)
        return files.filter { min($0.end, b) - max($0.start, a) >= need * 0.95 }
            .max { (min($0.end, b) - max($0.start, a)) < (min($1.end, b) - max($1.start, a)) }
    }

    /// [a, b] 里还没有素材的时段（所有文件合起来看，不要求一个文件盖住整段）
    public func missing(_ a: Seconds, _ b: Seconds) -> [ClosedRange<Seconds>] {
        var out: [ClosedRange<Seconds>] = []
        var t = a
        for f in files.sorted(by: { $0.start < $1.start }) where f.end > t + 0.01 && f.start < b - 0.01 {
            if f.start > t + 0.01 { out.append(t...f.start) }
            t = max(t, f.end)
            if t >= b - 0.01 { return out }
        }
        if t < b - 0.01 { out.append(t...b) }
        return out
    }

    /// 所有文件合起来盖住了 [a, b]
    public func covers(_ a: Seconds, _ b: Seconds) -> Bool { missing(a, b).isEmpty }

    /// 把 [a, b] 拆成接续的几段，每段整段来自一个文件。一个文件能盖住就只有一段（取最短的，和 `covering` 一样）；
    /// 否则从头开始每次挑盖住当前时刻、往后伸得最远的文件。有没盖住的地方返回 nil。
    /// 给了 `fps` 时，段与段的接缝对齐到从 `a` 起的整帧（往前取，保证落在前一个文件里）。
    public func pieces(_ a: Seconds, _ b: Seconds, fps: Int? = nil) -> [(file: MediaFile, start: Seconds, end: Seconds)]? {
        if let f = covering(a, b) { return [(f, a, b)] }
        var out: [(file: MediaFile, start: Seconds, end: Seconds)] = []
        var t = a
        while t < b - 0.01 {
            guard let f = files.filter({ $0.start <= t + 0.01 && $0.end > t + 0.01 }).max(by: { $0.end < $1.end }) else { return nil }
            var e = min(b, f.end)
            if let fps, e < b {
                let snapped = a + (((e - a) * Double(fps)) + 1e-6).rounded(.down) / Double(fps)
                if snapped > t + 0.001 { e = snapped }
            }
            out.append((f, t, e))
            t = e
        }
        return out
    }
}

/// 下载计划：把要用的段加上前后余量（handles），间隔很近的合并成一次下载，已覆盖的跳过。
public struct DownloadPlan: Sendable, Equatable {
    public struct Range: Sendable, Equatable { public let start: Seconds; public let end: Seconds; public let ids: [String] }
    public let ranges: [Range]

    /// 只下还没有的部分：块拉长了只补拉长的那段，不重下整块（省流量）。补的那段和已有素材各重叠 `overlap` 秒，
    /// 接缝处不会因为关键帧 / 时长量得不准漏帧；太短的段至少下 `minLength` 秒。
    public static func make(cut: Cut, manifest: MediaManifest, duration: Seconds,
                            handle: Seconds = 5, mergeGap: Seconds = 20,
                            overlap: Seconds = 1, minLength: Seconds = 3) -> DownloadPlan {
        let need = cut.enabled
            .filter { !manifest.covers($0.start, $0.end) }
            .flatMap { seg -> [(Seconds, Seconds, String)] in
                let lo = max(0, seg.start - handle), hi = min(duration, seg.end + handle)
                return manifest.missing(lo, hi).map { g in
                    var a = max(0, g.lowerBound - (g.lowerBound > lo ? overlap : 0))
                    var b = min(duration, g.upperBound + (g.upperBound < hi ? overlap : 0))
                    if b - a < minLength { let pad = (minLength - (b - a)) / 2; a = max(0, a - pad); b = min(duration, b + pad) }
                    return (a, b, seg.id)
                }
            }
            .sorted { $0.0 < $1.0 }
        var out: [(Seconds, Seconds, [String])] = []
        for (a, b, id) in need {
            // 中间夹着已有素材就不合并，免得把它再下一遍
            if let last = out.last, a - last.1 <= mergeGap,
               a <= last.1 || manifest.missing(last.1, a) == [last.1...a] {
                out[out.count - 1].1 = max(last.1, b)
                if !last.2.contains(id) { out[out.count - 1].2.append(id) }
            } else {
                out.append((a, b, [id]))
            }
        }
        return DownloadPlan(ranges: out.map { Range(start: $0.0, end: $0.1, ids: $0.2) })
    }
}

/// ffprobe 量视频文件：时长、帧率、尺寸、采样率。
public enum Probe {
    public struct Info: Sendable { public let duration: Seconds; public let fps: Int; public let width: Int; public let height: Int; public let audioRate: Int }

    public static func run(_ file: URL) throws -> Info {
        let ffprobe = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/ffprobe"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffprobe)
        p.arguments = ["-v", "error", "-show_entries", "stream=codec_type,width,height,r_frame_rate,sample_rate:format=duration", "-of", "json", file.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = obj["streams"] as? [[String: Any]],
              let dur = ((obj["format"] as? [String: Any])?["duration"] as? String).flatMap(Double.init) else {
            throw ClipError.missing("ffprobe 读不出：\(file.lastPathComponent)")
        }
        let v = streams.first { $0["codec_type"] as? String == "video" }
        let a = streams.first { $0["codec_type"] as? String == "audio" }
        let rate = (v?["r_frame_rate"] as? String)?.split(separator: "/").compactMap { Double($0) } ?? [30, 1]
        return Info(duration: dur, fps: Int((rate[0] / max(1, rate.count > 1 ? rate[1] : 1)).rounded()),
                    width: v?["width"] as? Int ?? 1920, height: v?["height"] as? Int ?? 1080,
                    audioRate: (a?["sample_rate"] as? String).flatMap(Int.init) ?? 48000)
    }
}

/// 转写计划：只转还没有 ASR 的时段（省流量、省时间）。
public enum ASRPlan {
    /// [a, b] 里 `covered` 没盖住的段。不往已转写的部分里多留余量：已转的段落尾（最后一句 + 2 秒）本来就是停顿，
    /// 新段从那里接上不会把一句话切成两半；往里多留反而会让新文件把旧的完整句子顶掉。
    /// 短于 `minLength` 的缝不转（多半是两段之间的静音）；长于 `maxLength` 的切成几段（一段太长识别慢、中断要重来）。
    public static func gaps(covered: [ClosedRange<Seconds>], from a: Seconds, to b: Seconds,
                            minLength: Seconds = 4, maxLength: Seconds = 1800) -> [ClosedRange<Seconds>] {
        var out: [ClosedRange<Seconds>] = []
        var t = a
        for r in covered.sorted(by: { $0.lowerBound < $1.lowerBound }) where r.upperBound > t && r.lowerBound < b {
            if r.lowerBound > t { out.append(t...r.lowerBound) }
            t = max(t, r.upperBound)
            if t >= b { break }
        }
        if t < b { out.append(t...b) }
        return out.filter { $0.upperBound - $0.lowerBound >= minLength }.flatMap { g -> [ClosedRange<Seconds>] in
            let n = Int(((g.upperBound - g.lowerBound) / maxLength).rounded(.up))
            guard n > 1 else { return [g] }
            let step = (g.upperBound - g.lowerBound) / Double(n)
            return (0..<n).map { i in (g.lowerBound + Double(i) * step)...(i == n - 1 ? g.upperBound : g.lowerBound + Double(i + 1) * step) }
        }
    }

    /// 在这些时刻（本地素材文件的头尾）把段切开：本地有的部分整段落在一个文件里、能直接切，没有的部分才下载。
    /// 切出来短于 `minPiece` 的碎段并进前一段。
    public static func split(_ gaps: [ClosedRange<Seconds>], at cuts: [Seconds], minPiece: Seconds = 2) -> [ClosedRange<Seconds>] {
        gaps.flatMap { g -> [ClosedRange<Seconds>] in
            var pts = [g.lowerBound] + cuts.filter { $0 > g.lowerBound + minPiece && $0 < g.upperBound - minPiece }.sorted() + [g.upperBound]
            pts = pts.reduce(into: [Seconds]()) { acc, t in if let l = acc.last, t - l < minPiece, t != g.upperBound { return }; acc.append(t) }
            return zip(pts, pts.dropFirst()).map { $0...$1 }
        }
    }

    public struct Piece: Sendable {
        public let range: ClosedRange<Seconds>
        /// 本地能切出这段的文件（视频片段或整场音频）和它第 0 秒对应的整场时间；nil = 要从 YouTube 下载
        public let local: URL?
        public let offset: Seconds
    }

    /// 剪辑块要转写的范围：每块前后各多 3 秒（句子常跨过入出点），重叠的并起来
    public static func blockRanges(_ segs: [CutSegment], handle: Seconds = 3) -> [ClosedRange<Seconds>] {
        var out: [ClosedRange<Seconds>] = []
        for r in segs.map({ max(0, $0.start - handle)...($0.end + handle) }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let l = out.last, r.lowerBound <= l.upperBound { out[out.count - 1] = l.lowerBound...max(l.upperBound, r.upperBound) } else { out.append(r) }
        }
        return out
    }

    /// 这几段时间里要转写的段，以及每段从哪来
    public static func make(stream s: StreamData, ranges: [ClosedRange<Seconds>]) -> [Piece] {
        ranges.flatMap { make(stream: s, from: $0.lowerBound, to: $0.upperBound) }
    }

    /// 这场 [from, to] 要转写的段，以及每段从哪来
    public static func make(stream s: StreamData, from: Seconds, to: Seconds) -> [Piece] {
        let manifest = MediaManifest.load(from: s.dir)
        let full = s.dir.appendingPathComponent("audio/full.m4a")
        let hasFull = FileManager.default.fileExists(atPath: full.path)
        return split(gaps(covered: s.asrCoverage, from: max(0, from), to: min(to, s.duration)),
                     at: manifest.files.flatMap { [$0.start, $0.end] }).map { g in
            let a = g.lowerBound.rounded(.down), b = g.upperBound.rounded(.up)
            if let f = manifest.covering(a, b) {
                return Piece(range: a...b, local: s.dir.appendingPathComponent("video/\(f.file)"), offset: f.start)
            }
            return Piece(range: a...b, local: hasFull ? full : nil, offset: 0)
        }
    }
}
