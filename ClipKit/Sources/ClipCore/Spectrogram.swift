import Accelerate
import AVFoundation
import CoreGraphics
import Foundation

/// 读一段 PCM：16 kHz 单声道 Float32。只给短区间用（频谱只算可见范围，≤3 分钟 ≈ 290 万个采样）。
public enum PCM {
    /// 解码放在自己的 GCD 线程上。`copyNextSampleBuffer` 会阻塞等 AVFoundation 内部的线程；放在 Swift 并发的协作线程池里，
    /// 同时读的一多（频谱每次滚动 / 缩放都读一次，取消外层 Task 也停不下里面的读），池子被占满，AVFoundation 要的活排不上 → 全部卡死
    /// （12-01：长块里波形一直「正在计算」、频谱停在打开时那一屏）。
    static let decodeQueue = DispatchQueue(label: "clipkit.pcm-decode", qos: .userInitiated, attributes: .concurrent)

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var value: Bool { lock.lock(); defer { lock.unlock() }; return on }
        func set() { lock.lock(); on = true; lock.unlock() }
    }

    /// 流式解码 [from, to)：在 decodeQueue 上逐块把采样交给 `consume`（同一个读取器的回调按顺序来）。
    /// 外面的 Task 被取消就 `cancelReading()` 停下并抛 CancellationError。返回实际开始读的整场时间。
    static func decode(media: LocalMedia, from: Seconds, to: Seconds, sampleRate: Double,
                       consume: @escaping @Sendable (UnsafeBufferPointer<Float>) -> Void) async throws -> Seconds {
        let asset = AVURLAsset(url: media.url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw ClipError.missing("没有音轨：\(media.url.lastPathComponent)")
        }
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        let a = max(0, from - media.fileStart), b = max(a, to - media.fileStart)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: a, preferredTimescale: 1000),
                                       duration: CMTime(seconds: b - a, preferredTimescale: 1000))
        let cancelled = Flag()
        nonisolated(unsafe) let r = reader, o = out
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                decodeQueue.async {
                    guard r.startReading() else { cont.resume(throwing: r.error ?? ClipError.missing("读不了音频")); return }
                    var scratch: [Float] = []
                    while !cancelled.value, let sb = o.copyNextSampleBuffer() {
                        guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
                        var total = 0, contiguous = 0
                        var ptr: UnsafeMutablePointer<Int8>?
                        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguous, totalLengthOut: &total,
                                                          dataPointerOut: &ptr) == noErr, let ptr else { continue }
                        let n = total / MemoryLayout<Float>.size
                        if contiguous >= total {
                            ptr.withMemoryRebound(to: Float.self, capacity: n) { consume(UnsafeBufferPointer(start: $0, count: n)) }
                        } else {
                            // 分成几块存的：拷出来（只给连续那一段的指针会读过界）
                            scratch = [Float](repeating: 0, count: n)
                            scratch.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 4, destination: $0.baseAddress!) }
                            scratch.withUnsafeBufferPointer { consume($0) }
                        }
                    }
                    if cancelled.value { r.cancelReading(); cont.resume(throwing: CancellationError()); return }
                    if r.status == .failed { cont.resume(throwing: r.error ?? ClipError.missing("音频解码失败")); return }
                    cont.resume()
                }
            }
        } onCancel: { cancelled.set() }
        return media.fileStart + a
    }

    final class Sink: @unchecked Sendable { var samples: [Float] = [] }

    public static func read(media: LocalMedia, from: Seconds, to: Seconds, sampleRate: Double = 16000) async throws -> [Float] {
        let sink = Sink()
        sink.samples.reserveCapacity(Int(max(0, to - from) * sampleRate) + 1024)
        _ = try await decode(media: media, from: from, to: to, sampleRate: sampleRate) { sink.samples.append(contentsOf: $0) }
        return sink.samples
    }
}

/// 频谱：512 点 FFT + Hann 窗，纵轴对数频率（60 Hz–8 kHz），每列对应一个像素宽的时间片。
public struct Spectrogram: Sendable {
    public static let fftSize = 512
    public static let minHz: Double = 60
    public static let maxHz: Double = 8000

    public let start: Seconds
    public let end: Seconds
    public let columns: Int
    public let rows: Int
    /// 归一化后的强度（0–1），按行优先：rows × columns，第 0 行是最高频
    public let values: [Float]

    /// 计算 [from, to) 的频谱，宽 `columns` 列、高 `rows` 行
    public static func compute(samples: [Float], sampleRate: Double = 16000, from: Seconds, to: Seconds,
                               columns: Int, rows: Int = 96) -> Spectrogram {
        let n = fftSize, half = n / 2
        let log2n = vDSP_Length(log2(Double(n)))
        guard columns > 0, let fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else {
            return Spectrogram(start: from, end: to, columns: 0, rows: rows, values: [])
        }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        // 每一行对应的 FFT 频点（对数刻度）
        let binHz = sampleRate / Double(n)
        let rowBins: [Int] = (0..<rows).map { r in
            let f = minHz * pow(maxHz / minHz, Double(rows - 1 - r) / Double(rows - 1))
            return min(half - 1, max(1, Int((f / binHz).rounded())))
        }

        var mags = [Float](repeating: -120, count: rows * columns)
        var real = [Float](repeating: 0, count: half), imag = [Float](repeating: 0, count: half)
        var frame = [Float](repeating: 0, count: n)
        var power = [Float](repeating: 0, count: half)
        let total = samples.count
        for c in 0..<columns {
            // 这一列的中心采样点
            let center = Int((Double(c) + 0.5) / Double(columns) * Double(total))
            let s0 = center - half
            for i in 0..<n { let k = s0 + i; frame[i] = (k >= 0 && k < total) ? samples[k] : 0 }
            vDSP.multiply(frame, window, result: &frame)
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    frame.withUnsafeBufferPointer { fp in
                        fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    fft.forward(input: split, output: &split)
                    vDSP.squareMagnitudes(split, result: &power)
                }
            }
            for r in 0..<rows {
                mags[r * columns + c] = 10 * log10(max(power[rowBins[r]], 1e-12))
            }
        }
        // 归一化：最强处往下 70 dB 的范围映射到 0–1
        let top = mags.max() ?? 0, floor = top - 70
        let values = mags.map { Float(max(0, min(1, ($0 - floor) / 70))) }
        return Spectrogram(start: from, end: to, columns: columns, rows: rows, values: values)
    }

    /// 转成 CGImage（黑 → 深紫 → 橙 → 浅黄）
    public func image() -> CGImage? {
        guard columns > 0 else { return nil }
        let stops: [(Float, (Float, Float, Float))] = [
            (0.0, (0.02, 0.02, 0.05)), (0.35, (0.28, 0.07, 0.42)), (0.6, (0.78, 0.22, 0.32)),
            (0.8, (0.98, 0.55, 0.18)), (1.0, (0.99, 0.95, 0.65)),
        ]
        func color(_ v: Float) -> (UInt8, UInt8, UInt8) {
            var i = 0
            while i < stops.count - 2 && v > stops[i + 1].0 { i += 1 }
            let (a, ca) = stops[i], (b, cb) = stops[i + 1]
            let t = max(0, min(1, (v - a) / max(0.0001, b - a)))
            return (UInt8((ca.0 + (cb.0 - ca.0) * t) * 255), UInt8((ca.1 + (cb.1 - ca.1) * t) * 255), UInt8((ca.2 + (cb.2 - ca.2) * t) * 255))
        }
        var px = [UInt8](repeating: 255, count: columns * rows * 4)
        for i in 0..<(columns * rows) {
            let (r, g, b) = color(values[i])
            px[i * 4] = r; px[i * 4 + 1] = g; px[i * 4 + 2] = b
        }
        let data = Data(px) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: columns, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: columns * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// 某频率在第几行（测试、画刻度用）
    public static func row(of hz: Double, rows: Int) -> Int {
        Int(((1 - log(hz / minHz) / log(maxHz / minHz)) * Double(rows - 1)).rounded())
    }
}
