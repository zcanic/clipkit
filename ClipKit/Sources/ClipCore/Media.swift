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
}

/// 下载计划：把要用的段加上前后余量（handles），间隔很近的合并成一次下载，已覆盖的跳过。
public struct DownloadPlan: Sendable, Equatable {
    public struct Range: Sendable, Equatable { public let start: Seconds; public let end: Seconds; public let ids: [String] }
    public let ranges: [Range]

    public static func make(cut: Cut, manifest: MediaManifest, duration: Seconds,
                            handle: Seconds = 5, mergeGap: Seconds = 20) -> DownloadPlan {
        let need = cut.enabled
            .filter { manifest.covering($0.start, $0.end) == nil }
            .map { (max(0, $0.start - handle), min(duration, $0.end + handle), $0.id) }
            .sorted { $0.0 < $1.0 }
        var out: [(Seconds, Seconds, [String])] = []
        for (a, b, id) in need {
            if let last = out.last, a - last.1 <= mergeGap {
                out[out.count - 1].1 = max(last.1, b)
                out[out.count - 1].2.append(id)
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
