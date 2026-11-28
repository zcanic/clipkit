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
    public func covering(_ a: Seconds, _ b: Seconds) -> MediaFile? {
        files.filter { $0.start <= a + 0.01 && $0.end >= b - 0.01 }.min { $0.duration < $1.duration }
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
