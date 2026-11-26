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
        if let f = MediaManifest.load(from: streamDir).covering(a, b) {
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
        let asset = AVURLAsset(url: media.url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw ClipError.missing("没有音轨：\(media.url.lastPathComponent)")
        }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        let a = max(0, from - media.fileStart), b = max(a, to - media.fileStart)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: a, preferredTimescale: 1000),
                                       duration: CMTime(seconds: b - a, preferredTimescale: 1000))
        guard reader.startReading() else { throw reader.error ?? ClipError.missing("读不了音频") }

        let per = max(1, Int(sampleRate * bin))
        var mins: [Float] = [], maxs: [Float] = []
        mins.reserveCapacity(Int((b - a) / bin) + 8); maxs.reserveCapacity(mins.capacity)
        var lo: Float = 0, hi: Float = 0, count = 0
        while let sb = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == noErr, let ptr else { continue }
            let n = length / MemoryLayout<Float>.size
            ptr.withMemoryRebound(to: Float.self, capacity: n) { f in
                for i in 0..<n {
                    let v = f[i]
                    if count == 0 { lo = v; hi = v } else { lo = min(lo, v); hi = max(hi, v) }
                    count += 1
                    if count == per { mins.append(lo); maxs.append(hi); count = 0 }
                }
            }
        }
        if count > 0 { mins.append(lo); maxs.append(hi) }
        if reader.status == .failed { throw reader.error ?? ClipError.missing("音频解码失败") }
        return Waveform(start: media.fileStart + a, bin: bin, mins: mins, maxs: maxs)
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
