import AVFoundation
import AVKit
import ClipCore
import SwiftUI

/// 成片预览：把割点表按完整或紧缩拼起来直接播，带字幕。不用进达芬奇就能看节奏。
@MainActor @Observable
final class CutPreviewModel {
    var tight = true { didSet { if tight != oldValue { rebuildKeepingPlace() } } }
    private(set) var built: CutPreview.Built?
    private(set) var player = AVPlayer()
    var time: Seconds = 0
    var playing = false
    var error: String?
    var loading = false
    private var observer: Any?
    private var source: (Cut, StreamData)?

    init() {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.time = t.seconds.isFinite ? t.seconds : 0
                self.playing = self.player.rate != 0
            }
        }
    }

    /// 割点表或素材变了就重拼（0.2 秒级），播放位置按「整场时刻」保持
    func load(cut: Cut, stream: StreamData) {
        source = (cut, stream)
        rebuildKeepingPlace()
    }

    private func rebuildKeepingPlace() {
        guard let (cut, stream) = source else { return }
        let keep = built?.sourceTime(time)
        let tight = tight
        loading = true
        Task {
            do {
                let b = try await CutPreview.build(cut: cut, stream: stream, tight: tight)
                self.built = b
                self.error = nil
                let wasPlaying = self.playing
                self.player.replaceCurrentItem(with: AVPlayerItem(asset: b.composition))
                if let keep, let c = b.clips.first(where: { $0.srcStart <= keep && keep < $0.srcEnd }) {
                    self.seek(c.offset + keep - c.srcStart)
                } else {
                    self.seek(0)
                }
                if wasPlaying { self.player.play() }
            } catch {
                self.built = nil
                self.error = "\(error)"
            }
            self.loading = false
        }
    }

    func seek(_ t: Seconds) {
        time = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func seek(toBlock id: String) {
        if let c = built?.clips.first(where: { $0.segID == id }) { seek(c.offset) }
    }

    func toggle() { player.rate == 0 ? player.play() : player.pause() }
    func stop() { player.pause() }
}

struct CutPreviewPane: View {
    @Bindable var model: AppModel
    @Bindable var preview: CutPreviewModel

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                Color.black
                BarePlayerView(player: preview.player)
                if let c = preview.built?.cue(at: preview.time) {
                    Text(c.text)
                        .font(.custom("Songti SC", size: 22)).foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .shadow(color: .black, radius: 3).shadow(color: .black, radius: 1)
                        .padding(.horizontal, 40).padding(.bottom, 22)
                }
                if let e = preview.error {
                    Text(e).font(.callout).foregroundStyle(.white).padding(10)
                        .background(.orange.opacity(0.9), in: RoundedRectangle(cornerRadius: 4))
                        .frame(maxHeight: .infinity)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)

            Divider()
            controls
                .padding(.horizontal, 16).padding(.top, 10)
            PreviewTrack(preview: preview, cut: model.cut)
                .frame(height: 30)
                .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .task(id: model.cut) {
            if let cut = model.cut, let s = model.loaded { preview.load(cut: cut, stream: s.data) }
        }
        .onDisappear { preview.stop() }
    }

    var controls: some View {
        let b = preview.built
        let clip = b?.clip(at: preview.time)
        let seg = clip.flatMap { c in model.cut?.segments.first { $0.id == c.segID } }
        return HStack(alignment: .firstTextBaseline, spacing: 14) {
            Button { preview.toggle() } label: { Image(systemName: preview.playing ? "pause.fill" : "play.fill") }
                .buttonStyle(.quietCompact)
            Text("\(TimeFormat.hms(preview.time)) / \(TimeFormat.hms(b?.duration ?? 0))")
                .font(.callout.monospacedDigit()).fixedSize()
            Picker("", selection: $preview.tight) {
                Text("完整").tag(false)
                Text("紧缩").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if let seg {
                Text(seg.id).font(.callout.monospaced()).foregroundStyle(Color.accentColor).fixedSize()
                Text(seg.title).font(.callout).fixedSize(horizontal: false, vertical: true)
                if let clip {
                    Text(TimeFormat.hms(clip.srcStart + preview.time - clip.offset))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                        .help("在整场直播里的时刻")
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// 成片进度条：按块着色，紧缩时能看到被切掉空档的缝；点哪里跳到哪里
struct PreviewTrack: View {
    @Bindable var preview: CutPreviewModel
    let cut: Cut?

    var body: some View {
        GeometryReader { geo in
            let total = max(1, preview.built?.duration ?? 1)
            let w = geo.size.width
            Canvas { ctx, size in
                let ids = cut?.enabled.map(\.id) ?? []
                for c in preview.built?.clips ?? [] {
                    let i = ids.firstIndex(of: c.segID) ?? 0
                    let r = CGRect(x: c.offset / total * w, y: 8, width: max(1, c.duration / total * w - (preview.tight ? 0.5 : 0)), height: size.height - 8)
                    ctx.fill(Path(r), with: .color(Color.accentColor.opacity(i % 2 == 0 ? 0.55 : 0.35)))
                    if c.first {
                        ctx.fill(Path(CGRect(x: r.minX, y: 0, width: 1.5, height: size.height)), with: .color(.primary.opacity(0.7)))
                    }
                }
                let x = preview.time / total * w
                ctx.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)), with: .color(.red))
            }
            .overlay(alignment: .topLeading) {
                // 块字母：放得下才画
                ForEach(preview.built?.clips.filter(\.first) ?? [], id: \.offset) { c in
                    Text(c.segID).font(.system(size: 9, weight: .semibold).monospaced()).foregroundStyle(.secondary)
                        .fixedSize()
                        .offset(x: c.offset / total * w + 3, y: -4)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                preview.seek(max(0, min(total, Double(v.location.x / w) * total)))
            })
        }
    }
}
