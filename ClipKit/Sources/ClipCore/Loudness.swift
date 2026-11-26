import AVFoundation
import Foundation

/// 整场响度：每秒一个 RMS 分贝值。用来找「突然大声」的时刻——尖叫、大笑、爆发，
/// 这些地方弹幕常慢半拍、台词也未必多。缓存在 streams/<ID>/loudness.f16。
public struct Loudness: Sendable, Equatable {
    /// 每秒 RMS（dBFS），静音约 -90
    public let db: [Float]

    public init(db: [Float]) { self.db = db }

    public static let floor: Float = -90
    public static func url(_ dir: URL) -> URL { dir.appendingPathComponent("loudness.f16") }

    /// 整场音频（audio/full.m4a，没有就拼 part_*.m4a）
    public static func sources(streamDir: URL) -> [(url: URL, start: Seconds)] {
        let audio = streamDir.appendingPathComponent("audio")
        let full = audio.appendingPathComponent("full.m4a")
        if FileManager.default.fileExists(atPath: full.path) { return [(full, 0)] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: audio.path)) ?? []
        return names.compactMap { n -> (URL, Seconds)? in
            guard n.hasPrefix("part_"), n.hasSuffix(".m4a"), let s = Double(n.dropFirst(5).dropLast(4)) else { return nil }
            return (audio.appendingPathComponent(n), s)
        }.sorted { $0.1 < $1.1 }
    }

    /// 解码成 8 kHz 单声道算每秒 RMS。6 小时的直播大约几十秒。
    public static func compute(streamDir: URL, duration: Seconds,
                               progress: (@Sendable (Double) -> Void)? = nil) async throws -> Loudness {
        let srcs = sources(streamDir: streamDir)
        guard !srcs.isEmpty else { throw ClipError.missing("没有整场音频：\(streamDir.lastPathComponent)/audio") }
        let n = max(1, Int(duration.rounded(.up)))
        var sum = [Double](repeating: 0, count: n), cnt = [Int](repeating: 0, count: n)
        let rate = 8000.0
        for (url, start) in srcs {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
            ])
            out.alwaysCopiesSampleData = false
            reader.add(out)
            guard reader.startReading() else { throw reader.error ?? ClipError.missing("读不了音频") }
            var k = 0   // 这个文件里的第几个采样
            while let sb = out.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
                var length = 0
                var ptr: UnsafeMutablePointer<Int8>?
                guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == noErr, let ptr else { continue }
                let m = length / MemoryLayout<Float>.size
                ptr.withMemoryRebound(to: Float.self, capacity: m) { f in
                    var i = 0
                    while i < m {
                        let sec = Int(start) + (k + i) / Int(rate)
                        let stop = min(m, i + (Int(rate) - (k + i) % Int(rate)))
                        if sec >= 0, sec < n {
                            var s: Double = 0
                            for j in i..<stop { let v = Double(f[j]); s += v * v }
                            sum[sec] += s; cnt[sec] += stop - i
                        }
                        i = stop
                    }
                }
                k += m
                progress?(min(1, (start + Double(k) / rate) / duration))
            }
            if reader.status == .failed { throw reader.error ?? ClipError.missing("音频解码失败") }
        }
        let db = (0..<n).map { i -> Float in
            guard cnt[i] > 0 else { return floor }
            let rms = (sum[i] / Double(cnt[i])).squareRoot()
            return max(floor, Float(20 * log10(max(rms, 1e-9))))
        }
        return Loudness(db: db)
    }

    // MARK: 缓存

    public func save(to dir: URL) throws {
        let half = db.map(Float16.init)
        try half.withUnsafeBytes { Data($0) }.write(to: Self.url(dir))
    }

    public static func load(from dir: URL) -> Loudness? {
        guard let data = try? Data(contentsOf: url(dir)), data.count >= 2 else { return nil }
        let half: [Float16] = data.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
        return Loudness(db: half.map(Float.init))
    }

    // MARK: 激动度

    /// 每秒比「常态音量」高出多少 dB。常态取两个中位数里较高的：附近 ±5 分钟（换游戏、开关 BGM
    /// 不算激动）和附近 ±30 秒（持续一整段的大声——开场 / 结尾音乐——不算激动）。
    /// 所以只有「短促地突然变响」才会高出来：尖叫、大笑、爆发。
    public func excess() -> [Float] {
        guard !db.isEmpty else { return [] }
        let long = baseline(window: 300, step: 30), short = baseline(window: 30, step: 5)
        return db.indices.map { i in db[i] <= -60 ? 0 : max(0, db[i] - max(long[i], short[i])) }
    }

    /// 局部中位数（只看有声的秒），每 `step` 秒算一次再线性插值
    func baseline(window: Int, step: Int) -> [Float] {
        var anchors: [Float] = []
        for c in stride(from: 0, to: db.count, by: step) {
            let voiced = db[max(0, c - window)..<min(db.count, c + window)].filter { $0 > -60 }
            anchors.append(voiced.isEmpty ? Self.floor : Self.median(voiced))
        }
        return db.indices.map { i in
            let f = Double(i) / Double(step), lo = min(anchors.count - 1, Int(f)), hi = min(anchors.count - 1, lo + 1)
            return anchors[lo] + (anchors[hi] - anchors[lo]) * Float(f - Double(lo))
        }
    }

    /// 每分钟最响的一下比常态高出多少 dB
    public func peakExcess(minutes n: Int) -> [Double] {
        var out = [Double](repeating: 0, count: n)
        for (i, e) in excess().enumerated() where i / 60 < n { out[i / 60] = max(out[i / 60], Double(e)) }
        return out
    }

    static func median(_ v: [Float]) -> Float {
        let s = v.sorted(); return s[s.count / 2]
    }
}
