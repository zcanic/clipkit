import AVKit
import ClipCore
import SwiftUI

/// 预览播放：本地素材优先（video/manifest.json 覆盖到的时刻），否则串流 360p。
extension AppModel {
    func play(at t: Seconds) {
        guard let s = loaded else { return }
        playerError = nil
        let manifest = MediaManifest.load(from: s.data.dir)
        // 几个文件都盖住这一刻时挑往后伸得最远的，播得久一点
        if let f = manifest.files.filter({ $0.start <= t + 0.01 && $0.end >= t + 1 }).max(by: { $0.end < $1.end }) {
            let url = s.data.dir.appendingPathComponent("video/\(f.file)")
            startPlayer(url: url, at: t - f.start, origin: f.start)
            return
        }
        if let cached = streamURL, cached.id == s.data.id, Date().timeIntervalSince(cached.at) < 3 * 3600 {
            startPlayer(url: cached.url, at: t, origin: 0)
            return
        }
        let sidecar = self.sidecar, id = s.data.id
        playerLoading = true
        Task {
            let r: Result<URL, Error> = await Task.detached { Result { try sidecar.previewURL(id: id) } }.value
            self.playerLoading = false
            switch r {
            case .success(let u):
                self.streamURL = (id, u, Date())
                self.startPlayer(url: u, at: t, origin: 0)
            case .failure(let e):
                self.playerError = "\(e)"
            }
        }
    }

    private func startPlayer(url: URL, at offset: Seconds, origin: Seconds) {
        let p = AVPlayer(url: url)
        p.seek(to: CMTime(seconds: max(0, offset), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        p.play()
        dropPlayer()
        player = p
        playerOrigin = origin
        playerTime = origin + max(0, offset)
        playerObserver = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.player === p else { return }
                self.playerTime = self.playerOrigin + t.seconds
            }
        }
    }

    /// 已在播：跳到这一刻（本地文件覆盖不到就重新起播）；没在播：起播
    func seekOrPlay(_ t: Seconds) {
        if let p = player, let dur = p.currentItem?.duration.seconds, dur.isFinite, t - playerOrigin >= 0, t - playerOrigin < dur {
            p.seek(to: CMTime(seconds: t - playerOrigin, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            playerTime = t
            if p.rate == 0 { p.play() }
        } else {
            play(at: t)
        }
    }

    private func dropPlayer() {
        if let o = playerObserver, let p = player { p.removeTimeObserver(o) }
        playerObserver = nil
        player?.pause()
    }

    func stopPlayer() { dropPlayer(); player = nil; playerTime = nil }
}

/// 预览框：平时显示故事板画面，点 ▶ 播放（本地素材或串流）
struct PreviewPane: View {
    @Bindable var model: AppModel
    let time: Seconds

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let p = model.player {
                PlayerView(player: p)
            } else {
                FrameView(image: model.thumbs.frame(at: time, large: true))
                Button { model.play(at: time) } label: {
                    Image(systemName: model.playerLoading ? "hourglass" : "play.fill")
                        .font(.system(size: 18)).foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .help("播放：有本地素材就播本地，否则串流 360p")
            }
            HStack {
                Text(TimeFormat.hms(model.player != nil ? (model.playerTime ?? time) : time)).font(.caption.monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 3).background(.black.opacity(0.6))
                Spacer()
                if model.player != nil {
                    Button { model.stopPlayer() } label: { Image(systemName: "xmark").foregroundStyle(.white).padding(5).background(.black.opacity(0.6)) }
                        .buttonStyle(.plain).help("回到缩略图")
                }
            }
            .padding(6)
        }
        .overlay(alignment: .top) {
            if let e = model.playerError {
                Text(e).font(.caption).foregroundStyle(.white).padding(6).frame(maxWidth: .infinity)
                    .background(.orange.opacity(0.9)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(.black)
    }
}

/// AVPlayerView 的 SwiftUI 包装（handoff 路线 B 的做法；比 SwiftUI VideoPlayer 更可控）
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> FlexiblePlayerView {
        let v = FlexiblePlayerView()
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.player = player
        return v
    }

    func updateNSView(_ v: FlexiblePlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }
}
