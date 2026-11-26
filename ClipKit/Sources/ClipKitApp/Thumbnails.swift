import AppKit
import ClipCore
import Observation
import SwiftUI

/// 故事板缩略图：从本地缓存的拼图里裁出单帧。
/// sb1（胶片条）打开一场时整场拉好；sb0（大预览）看到哪拉到哪。
@MainActor @Observable
final class Thumbnails {
    private(set) var streamDir: URL?
    private var boards: [String: Storyboard] = [:]
    private let sheets = NSCache<NSString, NSImage>()
    private let frames = NSCache<NSString, NSImage>()
    /// 已经请求过下载的 sb0 图，避免重复排任务
    private var requested = Set<String>()
    /// 每当有新图落盘，自增一次，让视图重画
    private(set) var revision = 0
    var requestFetch: ((String, Seconds, Seconds) -> Void)?

    func attach(_ dir: URL) {
        guard dir != streamDir else { return }
        streamDir = dir
        boards = Dictionary(uniqueKeysWithValues: Storyboard.available(in: dir).map { ($0.level, $0) })
        sheets.removeAllObjects(); frames.removeAllObjects(); requested.removeAll()
        revision += 1
    }

    func board(_ level: String) -> Storyboard? { boards[level] }

    var hasFilmstrip: Bool {
        guard let dir = streamDir, let sb = boards["sb1"] else { return false }
        return FileManager.default.fileExists(atPath: sb.cacheURL(streamDir: dir, sheet: 0).path)
    }

    func refresh() { sheets.removeAllObjects(); frames.removeAllObjects(); revision += 1 }

    /// 某时刻的一帧。`large` 用 sb0（没有就先拿 sb1 顶上，并在后台请求 sb0）
    func frame(at t: Seconds, large: Bool = false) -> NSImage? {
        _ = revision
        if large {
            if let img = image("sb0", t) { return img }
            if let sb = boards["sb0"], let dir = streamDir, let loc = sb.locate(t) {
                let key = "sb0-\(loc.sheet)"
                if !requested.contains(key), !FileManager.default.fileExists(atPath: sb.cacheURL(streamDir: dir, sheet: loc.sheet).path) {
                    requested.insert(key)
                    // 一次多拉相邻两张，拖动时更顺
                    let span = sb.interval * Double(sb.framesPerSheet)
                    requestFetch?("sb0", max(0, t - span), t + span)
                }
            }
        }
        return image("sb1", t)
    }

    private func image(_ level: String, _ t: Seconds) -> NSImage? {
        guard let sb = boards[level], let dir = streamDir, let loc = sb.locate(t) else { return nil }
        let fkey = "\(level)-\(loc.sheet)-\(loc.row)-\(loc.column)" as NSString
        if let f = frames.object(forKey: fkey) { return f }
        let skey = "\(level)-\(loc.sheet)" as NSString
        var sheet = sheets.object(forKey: skey)
        if sheet == nil {
            let url = sb.cacheURL(streamDir: dir, sheet: loc.sheet)
            guard let img = NSImage(contentsOf: url) else { return nil }
            sheets.setObject(img, forKey: skey)
            sheet = img
        }
        guard let cg = sheet?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        // 拼图像素尺寸可能和标称不同（最后一张可能更小），按实际宽度换算
        let fw = CGFloat(cg.width) / CGFloat(sb.columns), fh = CGFloat(sb.frameHeight) * fw / CGFloat(sb.frameWidth)
        let rect = CGRect(x: CGFloat(loc.column) * fw, y: CGFloat(loc.row) * fh, width: fw, height: fh)
        guard rect.maxY <= CGFloat(cg.height) + 1, let crop = cg.cropping(to: rect) else { return nil }
        let out = NSImage(cgImage: crop, size: NSSize(width: fw, height: fh))
        frames.setObject(out, forKey: fkey)
        return out
    }
}

/// 一格画面：有图显示图，没有显示深色占位
struct FrameView: View {
    let image: NSImage?
    var body: some View {
        ZStack {
            Rectangle().fill(Color.black.opacity(0.85))
            if let image { Image(nsImage: image).resizable().aspectRatio(16 / 9, contentMode: .fill) }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipped()
    }
}

/// 一排胶片：每格严格 16:9，宽度放几格就取几帧，多出的宽度均分成间隙（不拉伸、不裁切）
struct Filmstrip: View {
    let thumbs: Thumbnails
    let from: Seconds
    let to: Seconds
    var height: CGFloat = 54
    var onPick: ((Seconds) -> Void)? = nil

    var body: some View {
        GeometryReader { geo in
            let w = (height * 16 / 9).rounded(.down)
            let n = max(1, Int((geo.size.width + 2) / (w + 2)))
            let gap = n > 1 ? (geo.size.width - CGFloat(n) * w) / CGFloat(n - 1) : 0
            HStack(spacing: gap) {
                ForEach(0..<n, id: \.self) { i in
                    let t = from + (to - from) * (Double(i) + 0.5) / Double(n)
                    FrameView(image: thumbs.frame(at: t))
                        .frame(width: w, height: height)
                        .contentShape(Rectangle())
                        .onTapGesture { onPick?(t) }
                        .help(TimeFormat.hms(t))
                }
            }
            .frame(width: geo.size.width, alignment: n > 1 ? .leading : .center)
        }
        .frame(height: height)
    }
}
