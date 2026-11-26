import AppKit
import QuartzCore
import SwiftUI

/// 切页卡顿自测：`CLIPKIT_BENCH_SWITCH=<输出文件>` 启动时，打开 `CLIPKIT_SNAPSHOT_STREAM`（或第一场），
/// 在侦察 / 剪辑之间来回切 10 次，记下每次：赋值本身花多久（同步），切换后 0.8 秒内最长的一帧间隔，
/// 以及切换后第一帧多久才出来。跑完退出。
@MainActor
enum SwitchBench {
    final class FrameClock: NSObject {
        var stamps: [CFTimeInterval] = []
        @objc func tick(_ link: CADisplayLink) { stamps.append(CACurrentMediaTime()) }
    }

    static func runIfRequested(_ model: AppModel) async {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CLIPKIT_BENCH_SWITCH"] else { return }
        try? await Task.sleep(for: .seconds(2))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }), let view = window.contentView else { return }
        model.selectedID = env["CLIPKIT_SNAPSHOT_STREAM"] ?? model.streams.first?.id
        try? await Task.sleep(for: .seconds(4))
        let clock = FrameClock()
        let link = view.displayLink(target: clock, selector: #selector(FrameClock.tick(_:)))
        link.add(to: .main, forMode: .common)
        var lines = ["# 第几次\t切到\t同步赋值ms\t第一帧ms\t最长帧间隔ms\t掉帧数(>25ms)"]
        for i in 0..<10 {
            let ws: Workspace = model.workspace == .scout ? .cut : .scout
            try? await Task.sleep(for: .seconds(1.2))
            clock.stamps.removeAll()
            let t0 = CACurrentMediaTime()
            model.workspace = ws
            let sync = CACurrentMediaTime() - t0
            try? await Task.sleep(for: .seconds(0.8))
            let frames = clock.stamps.filter { $0 > t0 }
            let first = (frames.first ?? t0) - t0
            var gaps: [Double] = []
            var prev = t0
            for f in frames { gaps.append(f - prev); prev = f }
            let worst = gaps.max() ?? 0
            let dropped = gaps.filter { $0 > 0.025 }.count
            lines.append(String(format: "%d\t%@\t%.1f\t%.1f\t%.1f\t%d", i + 1, ws.rawValue, sync * 1000, first * 1000, worst * 1000, dropped))
        }
        link.invalidate()
        try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }
}
