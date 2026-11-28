import AVFoundation
import Foundation

/// 成片预览：按时间线片段（完整或紧缩）把本地素材拼成一条 AVComposition，不渲染、不落盘。
public enum CutPreview {
    public struct Missing: Error, CustomStringConvertible {
        public let ids: [String]
        public var description: String { "这些块还没有本地素材：\(ids.joined(separator: " "))" }
    }

    public struct Built: @unchecked Sendable {
        public let composition: AVComposition
        public let clips: [TimelineClip]
        /// 成片时间线上的字幕（中文优先，没翻的用日语）
        public let cues: [Cue]
        public var duration: Seconds { clips.last.map { $0.offset + $0.duration } ?? 0 }

        /// 成片时刻 t 落在哪个片段里
        public func clip(at t: Seconds) -> TimelineClip? {
            clips.last { $0.offset <= t + 0.001 }
        }
        public func cue(at t: Seconds) -> Cue? {
            cues.first { $0.start <= t && t < $0.end }
        }
        /// 成片时刻 → 整场时刻
        public func sourceTime(_ t: Seconds) -> Seconds? {
            clip(at: t).map { $0.srcStart + (t - $0.offset) }
        }
    }

    public static func build(cut: Cut, stream: StreamData, tight: Bool) async throws -> Built {
        let manifest = MediaManifest.load(from: stream.dir)
        let missing = cut.enabled.filter { !manifest.covers($0.start, $0.end) }.map(\.id)
        guard missing.isEmpty else { throw Missing(ids: missing) }
        let fps = manifest.files.first?.fps ?? 60
        let clips = Timeline.clips(cut: cut, transcript: Speech.transcript(cut: cut, stream: stream), tighten: tight, fps: fps)

        let comp = AVMutableComposition()
        let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var tracks: [String: (AVAssetTrack?, AVAssetTrack?)] = [:]
        // 轨道不持有它的 asset：asset 要留到拼完为止
        var assets: [AVURLAsset] = []
        let scale: CMTimeScale = 600
        func cm(_ s: Seconds) -> CMTime { CMTime(seconds: s, preferredTimescale: scale) }

        for c in clips {
          for p in manifest.pieces(c.srcStart, c.srcEnd, fps: fps) ?? [] {
            let f = p.file
            if tracks[f.file] == nil {
                let asset = AVURLAsset(url: stream.dir.appendingPathComponent("video").appendingPathComponent(f.file))
                assets.append(asset)
                let v = try await asset.loadTracks(withMediaType: .video).first
                let a = try await asset.loadTracks(withMediaType: .audio).first
                tracks[f.file] = (v, a)
            }
            let (v, a) = tracks[f.file]!
            let range = CMTimeRange(start: cm(p.start - f.start), duration: cm(p.end - p.start))
            let at = cm(c.offset + p.start - c.srcStart)
            if let v { try vTrack?.insertTimeRange(range, of: v, at: at) }
            if let a { try aTrack?.insertTimeRange(range, of: a, at: at) }
          }
        }
        withExtendedLifetime(assets) {}
        return Built(composition: comp, clips: clips, cues: SubtitleDoc.timelineCues(clips: clips, cut: cut, stream: stream, lang: .zh))
    }
}
