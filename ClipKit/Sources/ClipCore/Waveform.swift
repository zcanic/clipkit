import AVFoundation
import Foundation

/// 某段时间可用的本地媒体：本地视频优先，其次整场音频，再次 30 分钟音频分段。
public struct LocalMedia: Sendable, Equatable {
    public let url: URL
    /// 文件第 0 秒对应的整场时间
    public let fileStart: Seconds
    public let hasVideo: Bool

    public init(url: URL, fileStart: Seconds, hasVideo: Bool) {
        self.url = url; self.fileStart = fileStart; self.hasVideo = hasVideo
    }

    public static func find(streamDir: URL, from a: Seconds, to b: Seconds) -> LocalMedia? {
        let fm = FileManager.default
        if let f = MediaManifest.load(from: streamDir).covering(a, b, lenient: true) {
            return LocalMedia(url: streamDir.appendingPathComponent("video/\(f.file)"), fileStart: f.start, hasVideo: true)
        }
        let full = streamDir.appendingPathComponent("audio/full.m4a")
        if fm.fileExists(atPath: full.path) { return LocalMedia(url: full, fileStart: 0, hasVideo: false) }
        // part_<起始秒>.m4a，每段 30 分钟：区间落在同一段里才用
        let audio = streamDir.appendingPathComponent("audio")
        for name in (try? fm.contentsOfDirectory(atPath: audio.path)) ?? [] where name.hasPrefix("part_") && name.hasSuffix(".m4a") {
            guard let s = Double(name.dropFirst(5).dropLast(4)), a >= s, b <= s + 1800 else { continue }
            return LocalMedia(url: audio.appendingPathComponent(name), fileStart: s, hasVideo: false)
        }
        return nil
    }
}

/// 波形：每 `bin` 秒一组 min/max（默认 10 ms），从 `start`（整场时间）开始。
public struct Waveform: Sendable, Equatable {
    public static let sampleRate: Double = 16000
    public let start: Seconds
    public let bin: Seconds
    public let mins: [Float]
    public let maxs: [Float]

    public init(start: Seconds, bin: Seconds, mins: [Float], maxs: [Float]) {
        self.start = start; self.bin = bin; self.mins = mins; self.maxs = maxs
    }

    public var end: Seconds { start + Double(mins.count) * bin }

    /// 流式读取 [from, to)：解码成 16 kHz 单声道 Float32，边读边算峰值，不把整段音频留在内存里。
    public static func compute(media: LocalMedia, from: Seconds, to: Seconds, bin: Seconds = 0.01) async throws -> Waveform {
        final class Peaks: @unchecked Sendable {
            var mins: [Float] = [], maxs: [Float] = []
            var lo: Float = 0, hi: Float = 0, count = 0
        }
        let per = max(1, Int(sampleRate * bin))
        let p = Peaks()
        p.mins.reserveCapacity(Int(max(0, to - from) / bin) + 8); p.maxs.reserveCapacity(p.mins.capacity)
        // 解码在 PCM 的 GCD 线程上（见 PCM.decodeQueue：不能在协作线程池里阻塞读）
        let start = try await PCM.decode(media: media, from: from, to: to, sampleRate: sampleRate) { f in
            for v in f {
                if p.count == 0 { p.lo = v; p.hi = v } else { p.lo = min(p.lo, v); p.hi = max(p.hi, v) }
                p.count += 1
                if p.count == per { p.mins.append(p.lo); p.maxs.append(p.hi); p.count = 0 }
            }
        }
        if p.count > 0 { p.mins.append(p.lo); p.maxs.append(p.hi) }
        return Waveform(start: start, bin: bin, mins: p.mins, maxs: p.maxs)
    }

    // MARK: 缓存：subs/<块>.peaks（Float16 min/max 交错）+ 头部 16 字节（start、bin）

    public func save(to url: URL) throws {
        var data = Data()
        withUnsafeBytes(of: start) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: bin) { data.append(contentsOf: $0) }
        var pairs = [Float16](); pairs.reserveCapacity(mins.count * 2)
        for i in mins.indices { pairs.append(Float16(mins[i])); pairs.append(Float16(maxs[i])) }
        pairs.withUnsafeBytes { data.append(contentsOf: $0) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    public static func load(from url: URL) -> Waveform? {
        guard let data = try? Data(contentsOf: url), data.count >= 16 else { return nil }
        let start = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: Double.self) }
        let bin = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: Double.self) }
        let body = data.dropFirst(16)
        let pairs: [Float16] = body.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
        var mins = [Float](), maxs = [Float]()
        mins.reserveCapacity(pairs.count / 2); maxs.reserveCapacity(pairs.count / 2)
        var i = 0
        while i + 1 < pairs.count { mins.append(Float(pairs[i])); maxs.append(Float(pairs[i + 1])); i += 2 }
        return Waveform(start: start, bin: bin, mins: mins, maxs: maxs)
    }
}
