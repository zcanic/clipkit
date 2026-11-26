import AppKit
import ClipCore
import SwiftUI

/// 版面自检：`CLIPKIT_SNAPSHOT=<目录>` 启动时，把每场直播 × 每个工作区 × 几种窗口宽度
/// 渲染成 PNG（在进程内画，锁屏也能用），拍完退出。给人和 agent 检查「有没有被挤掉或拉伸」。
/// `CLIPKIT_SNAPSHOT_STREAM=<ID>` 只拍这一场；`CLIPKIT_SNAPSHOT_ADDCLIP=<序号>` 先把那个粗筛候选段加成块（只在数据副本上用）；`CLIPKIT_SNAPSHOT_BLOCK=<块>` 剪辑页打开这一块。
@MainActor
enum Snapshots {
    static let widths: [CGFloat] = [1920, 1440, 1180]

    static func runIfRequested(_ model: AppModel) async {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["CLIPKIT_SNAPSHOT"] else { return }
        let out = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try? await Task.sleep(for: .seconds(2))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { return }
        let ids = env["CLIPKIT_SNAPSHOT_STREAM"].map { [$0] } ?? model.streams.map(\.id)
        for id in ids {
            model.selectedID = id
            try? await Task.sleep(for: .seconds(3))
            // 只用于自检（请在数据副本上跑）：把第 N 个粗筛候选段加成剪辑块
            if let n = env["CLIPKIT_SNAPSHOT_ADDCLIP"].flatMap(Int.init) { model.addTriageClip(n) }
            for ws in Workspace.allCases {
                model.workspace = ws
                if ws == .cut, let b = env["CLIPKIT_SNAPSHOT_BLOCK"] { model.cutSelection = b }
                if ws == .cut, model.cutSelection == nil { model.cutSelection = model.cut?.segments.first?.id }
                if ws == .cut, let b = model.cut?.segments.first(where: { $0.id == model.cutSelection }) {
                    try? await Task.sleep(for: .seconds(1.5))
                    model.subs.seek(b.start + 45)
                }
                if ws == .scout, model.selection == nil, let p = model.loaded?.peaks.first { model.selection = p.first...p.last }
                for w in widths {
                    var f = window.frame
                    f.size = CGSize(width: w, height: 900)
                    window.setFrame(f, display: true)
                    let right = window.frame.size
                    try? await Task.sleep(for: .seconds(2.5))
                    if window.frame.size != f.size {
                        try? "asked \(f.size) got \(right) then \(window.frame.size) screen \(window.screen?.visibleFrame.size ?? .zero)\n".write(to: out.appendingPathComponent("resize-\(ws.rawValue)-\(Int(w)).txt"), atomically: true, encoding: .utf8)
                    }
                    save(window, to: out.appendingPathComponent("\(id)-\(ws.rawValue)-\(Int(w)).png"))
                    if ws == .cut {
                        model.previewingCut = true
                        try? await Task.sleep(for: .seconds(2.5))
                        model.cutPreview.seek(600)
                        try? await Task.sleep(for: .seconds(1))
                        save(window, to: out.appendingPathComponent("\(id)-成片-\(Int(w)).png"))
                        model.previewingCut = false
                    }
                }
            }
        }
        NSApp.terminate(nil)
    }

    static func save(_ window: NSWindow, to url: URL) {
        let info = "\(url.lastPathComponent)\twindow \(window.frame.size)\tcontent \(window.contentView?.frame.size ?? .zero)\tfitting \(window.contentView?.fittingSize ?? .zero)\tminSize \(window.contentMinSize)\n"
        let log = url.deletingLastPathComponent().appendingPathComponent("sizes.txt")
        if let h = try? FileHandle(forWritingTo: log) { h.seekToEndOfFile(); h.write(info.data(using: .utf8)!); try? h.close() }
        else { try? info.write(to: log, atomically: true, encoding: .utf8) }
        // 带上工具栏：画整个窗口的 frame view
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
