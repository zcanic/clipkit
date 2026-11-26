import AppKit
import ClipCore
import SwiftUI

/// 字幕时间轴：全块概览 + 标尺 + 频谱 + 波形 + 字幕文字/块 + 播放头。
/// 鼠标：点字幕块=选中（不会挪动它）；拖块的边缘改起止（吸附相邻字幕和播放头）；⌥ 拖块整体平移；
/// 空白处拖动=平移视图，单击=定位；双击空白新建，双击块进中文框；
/// 顶部胶片条=整块（两边多看一点）：点 / 拖=播放头跳过去并把视图移到那里，拖蓝线=改入出点，黄旗=标记。
/// 剪切：灰色斜纹=要切掉的空档、红色斜纹=手动剪掉的，虚线框=留着的空档；点上面的「剪 / 留」小签切换；
/// ⇧ 在频谱 / 波形上拖=剪掉这一段；X=剪掉 / 恢复选中这一句。
/// 触控板：横向滑动平移、捏合缩放（⌘+滚轮也缩放）；
/// 键盘（时间轴获得焦点时）：空格 播放/暂停，← → ±1 秒（⇧ ±5），↑ ↓ 上/下一条，
/// Q/W 起点 ∓50ms，E/R 终点 ∓50ms，[ ] 起/终点设到播放头，L 播当前条，N 新建，K 切分，M 与下一条合并，⌫ 删除。
struct SubtitleTimeline: NSViewRepresentable {
    @Bindable var editor: SubtitleEditor
    var thumbs: Thumbnails? = nil

    func makeNSView(context: Context) -> TimelineNSView {
        let v = TimelineNSView()
        v.editor = editor
        v.thumbs = thumbs
        return v
    }

    func updateNSView(_ v: TimelineNSView, context: Context) {
        v.editor = editor
        v.thumbs = thumbs
        _ = thumbs?.revision
        // 读这些属性，让 SwiftUI 在它们变化时调用 updateNSView
        _ = (editor.doc, editor.time, editor.selected, editor.viewStart, editor.viewSpan, editor.wave, editor.spectro?.start,
             editor.block, editor.pendingCut)
        v.needsDisplay = true
        editor.requestSpectrogram(width: Int(v.bounds.width))
    }
}

final class TimelineNSView: NSView {
    weak var editor: SubtitleEditor?
    weak var thumbs: Thumbnails?

    /// 顶部全块胶片条（画面 + 下面一道台词分布）
    private let filmH: CGFloat = 48
    private let overviewH: CGFloat = 54
    private let rulerH: CGFloat = 74   // 含胶片条
    private let cueH: CGFloat = 52
    /// 字幕块本身的高度（上面 cueH - blockH 是文字行）
    private let blockH: CGFloat = 20
    private let spectroH: CGFloat = 56
    private enum Drag { case none, blockStart, blockEnd, start(UUID), end(UUID), move(UUID, Seconds), select(UUID), pan(CGFloat, Seconds, Bool), overview,
                        removal(Tighten.Removal), cutting(Seconds), filmStart, filmEnd }
    /// 上一次绘制时「剪 / 留」小签的位置
    private var pills: [(NSRect, Tighten.Removal)] = []
    private var drag: Drag = .none

    override var acceptsFirstResponder: Bool { true }

    /// 第一次布局前宽度是 0；尺寸确定（或变化）后再请求一次频谱
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        editor?.requestSpectrogram(width: Int(newSize.width))
    }
    override var isFlipped: Bool { true }

    private var span: Seconds { editor?.viewSpan ?? 30 }
    private var origin: Seconds { editor?.viewStart ?? 0 }
    private func x(_ t: Seconds) -> CGFloat { CGFloat((t - origin) / span) * bounds.width }
    private func t(_ x: CGFloat) -> Seconds { origin + Double(x / max(1, bounds.width)) * span }

    // MARK: 绘制

    override func draw(_ dirty: NSRect) {
        guard let e = editor else { return }
        let w = bounds.width, h = bounds.height
        let spectroTop = rulerH
        let waveTop = rulerH + spectroH + 2, waveBottom = h - cueH - 6
        NSColor.controlBackgroundColor.setFill(); bounds.fill()
        NSColor(white: 0.5, alpha: 0.07).setFill()
        NSRect(x: 0, y: waveTop, width: w, height: waveBottom - waveTop).fill()

        // 块的范围外加深
        if let b = e.block {
            NSColor(white: 0, alpha: 0.12).setFill()
            NSRect(x: 0, y: overviewH, width: max(0, x(b.start)), height: h - overviewH).fill()
            NSRect(x: x(b.end), y: overviewH, width: max(0, w - x(b.end)), height: h - overviewH).fill()
        }

        // 标尺：根据缩放挑合适的刻度
        let step = [0.5, 1, 2, 5, 10, 30, 60, 120, 300].first { span / $0 <= Double(w) / 70 } ?? 600
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]
        var tick = (origin / step).rounded(.down) * step
        while tick <= origin + span {
            let px = x(tick)
            NSColor.separatorColor.setFill(); NSRect(x: px, y: rulerH - 6, width: 1, height: 6).fill()
            let label = step < 1 ? String(format: "%@.%d", TimeFormat.hms(tick), Int((tick.truncatingRemainder(dividingBy: 1)) * 10)) : TimeFormat.hms(tick)
            (label as NSString).draw(at: NSPoint(x: px + 3, y: overviewH + 3), withAttributes: attrs)
            tick += step
        }

        drawOverview(e, width: w)

        // 频谱（≤3 分钟的可见范围；图按它自己的时间范围拉伸到对应位置）
        NSColor(red: 0.02, green: 0.02, blue: 0.05, alpha: 1).setFill()
        NSRect(x: 0, y: spectroTop, width: w, height: spectroH).fill()
        if let sp = e.spectro, let ctx = NSGraphicsContext.current?.cgContext {
            let r = NSRect(x: x(sp.start), y: spectroTop, width: x(sp.end) - x(sp.start), height: spectroH)
            ctx.saveGState()
            ctx.clip(to: NSRect(x: 0, y: spectroTop, width: w, height: spectroH))
            // 视图是翻转坐标，CGImage 要再翻一次才不会倒过来
            ctx.translateBy(x: 0, y: r.maxY + r.minY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.interpolationQuality = .medium
            ctx.draw(sp.image, in: r)
            ctx.restoreGState()
            // 频率刻度
            let lab: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.white.withAlphaComponent(0.6)]
            for hz in [200.0, 1000, 4000] {
                let y = spectroTop + CGFloat(Spectrogram.row(of: hz, rows: 96)) / 95 * spectroH
                ((hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))") as NSString).draw(at: NSPoint(x: 3, y: y - 6), withAttributes: lab)
            }
        } else {
            let lab: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.white.withAlphaComponent(0.55)]
            let msg = e.viewSpan > SubtitleEditor.spectroMaxSpan ? "放大到 3 分钟以内显示频谱" : (e.media?.url.isFileURL == true ? "正在计算频谱…" : "没有本地音频")
            (msg as NSString).draw(at: NSPoint(x: 10, y: spectroTop + 8), withAttributes: lab)
        }

        // 波形：每个像素列取这一列覆盖的 min/max
        if let wv = e.wave, !wv.mins.isEmpty {
            let mid = (waveTop + waveBottom) / 2, amp = (waveBottom - waveTop) / 2 - 2
            NSColor.systemBlue.withAlphaComponent(0.55).setFill()
            let cols = Int(w)
            for c in 0..<cols {
                let a = t(CGFloat(c)), b = t(CGFloat(c + 1))
                var i0 = Int((a - wv.start) / wv.bin), i1 = Int((b - wv.start) / wv.bin)
                guard i1 >= 0, i0 < wv.mins.count else { continue }
                i0 = max(0, i0); i1 = min(wv.mins.count - 1, max(i0, i1))
                var lo: Float = 0, hi: Float = 0
                for i in i0...i1 { lo = min(lo, wv.mins[i]); hi = max(hi, wv.maxs[i]) }
                let y0 = mid - CGFloat(hi) * amp, y1 = mid - CGFloat(lo) * amp
                NSRect(x: CGFloat(c), y: y0, width: 1, height: max(1, y1 - y0)).fill()
            }
        } else {
            let msg = (e.waveLoading ? "正在计算波形…" : "没有本地音频，无法显示波形") as NSString
            msg.draw(at: NSPoint(x: 10, y: waveTop + 8), withAttributes: attrs)
        }

        // 字幕块
        let issues = e.doc?.issues() ?? [:]
        var selectedLabel: (NSString, NSRect)?
        let cues = e.doc?.cues ?? []
        for c in cues where c.end >= origin && c.start <= origin + span {
            let r = NSRect(x: x(c.start), y: h - blockH - 2, width: max(2, x(c.end) - x(c.start)), height: blockH)
            let iss = issues[c.id]
            let color: NSColor = iss?.overlap == true ? .systemRed : (iss?.fast == true || iss?.tooShort == true ? .systemOrange : (c.isTranslated ? .systemGreen : .systemBlue))
            let gone = e.isCut(c)
            (c.id == e.selected ? color : color.withAlphaComponent(gone ? 0.2 : 0.6)).setFill()
            NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
            if c.id == e.selected {
                NSColor.white.setStroke(); let p = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2); p.lineWidth = 1.5; p.stroke()
            }
            // 文字行在块上方：可以用到下一条开始之前的空白；整句放得下才画（11pt→10pt，最多两行），
            // 放不下就不画，绝不出现半截字。选中的那条放不下时，单独浮出完整一行。
            let text = (c.isTranslated ? c.zh : c.japanese) as NSString
            let nextX = cues.first(where: { $0.start >= c.end - 0.001 && $0.id != c.id }).map { x($0.start) } ?? bounds.width
            let box = NSRect(x: r.minX + 1, y: h - cueH, width: max(0, min(nextX, bounds.width) - r.minX - 6), height: cueH - blockH - 6)
            var drawn = false
            if box.width > 10, text.length > 0 {
                for size in [11.0, 10.0] {
                    var a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size),
                                                            .foregroundColor: c.id == e.selected ? NSColor.labelColor : (gone ? NSColor.tertiaryLabelColor : NSColor.secondaryLabelColor)]
                    if gone { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                    let need = text.boundingRect(with: NSSize(width: box.width, height: .greatestFiniteMagnitude),
                                                 options: [.usesLineFragmentOrigin], attributes: a)
                    if need.height <= box.height + 0.5 {
                        text.draw(with: NSRect(x: box.minX, y: box.maxY - need.height, width: box.width, height: need.height),
                                  options: [.usesLineFragmentOrigin], attributes: a)
                        drawn = true
                        break
                    }
                }
            }
            if !drawn, c.id == e.selected, text.length > 0 {
                selectedLabel = (text, r)
            }
        }
        if let (text, r) = selectedLabel {
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor]
            let size = text.size(withAttributes: a)
            var lx = r.minX
            lx = min(max(2, lx), bounds.width - size.width - 10)
            let pill = NSRect(x: lx, y: h - cueH - size.height - 2, width: size.width + 8, height: size.height + 4)
            NSColor.windowBackgroundColor.withAlphaComponent(0.95).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 3, yRadius: 3).fill()
            NSColor.separatorColor.setStroke(); NSBezierPath(roundedRect: pill, xRadius: 3, yRadius: 3).stroke()
            text.draw(at: NSPoint(x: pill.minX + 4, y: pill.minY + 2), withAttributes: a)
        }

        drawRemovals(e, width: w, height: h)
        drawBlockHandles(e, width: w, height: h)

        // 播放头
        let px = x(e.time)
        NSColor.systemRed.setFill(); NSRect(x: px - 0.5, y: overviewH + 1, width: 1.5, height: h - overviewH - 1).fill()
    }

    /// 斜纹（剪切区域）
    private func hatch(_ r: NSRect, color: NSColor) {
        guard r.width > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.clip(to: r)
        color.setStroke()
        let path = NSBezierPath(); path.lineWidth = 1
        var x0 = r.minX - r.height
        while x0 < r.maxX { path.move(to: NSPoint(x: x0, y: r.maxY)); path.line(to: NSPoint(x: x0 + r.height, y: r.minY)); x0 += 7 }
        path.stroke()
        ctx.restoreGState()
    }

    /// 要剪掉的地方：盖在频谱、波形、字幕行上；每处一个「剪 Ns / 留 Ns」小签，点它切换
    private func drawRemovals(_ e: SubtitleEditor, width w: CGFloat, height h: CGFloat) {
        pills = []
        let top = rulerH, bottom = h
        let waveTop = rulerH + spectroH + 2
        for r in e.removals {
            let x0 = x(r.range.lowerBound), x1 = x(r.range.upperBound)
            guard x1 >= 0, x0 <= w else { continue }
            let rect = NSRect(x: x0, y: top, width: max(1, x1 - x0), height: bottom - top)
            switch r.kind {
            case .gap:
                NSColor(white: 0.1, alpha: 0.45).setFill(); rect.fill()
                hatch(rect, color: NSColor(white: 1, alpha: 0.12))
            case .manual:
                NSColor.systemRed.withAlphaComponent(0.22).setFill(); rect.fill()
                hatch(rect, color: NSColor.systemRed.withAlphaComponent(0.35))
            case .keptGap:
                let p = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)); p.lineWidth = 1
                p.setLineDash([4, 3], count: 2, phase: 0)
                NSColor.secondaryLabelColor.withAlphaComponent(0.6).setStroke(); p.stroke()
            }
            // 小签：放在波形区上沿；区域太窄就放在它左边贴着
            let label = (r.removes ? "剪 " : "留 ") + Self.short(r.duration)
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .medium),
                                                    .foregroundColor: r.removes ? NSColor.white : NSColor.labelColor]
            let size = (label as NSString).size(withAttributes: a)
            let pw = size.width + 10, ph = size.height + 4
            var px = max(x0, 0) + 4
            if x1 - x0 < pw + 8 { px = x0 + (x1 - x0 - pw) / 2 }
            px = min(max(2, px), w - pw - 2)
            let pill = NSRect(x: px, y: waveTop + 4, width: pw, height: ph)
            let color: NSColor = r.kind == .manual ? .systemRed : (r.kind == .gap ? NSColor(white: 0.25, alpha: 0.92) : NSColor.windowBackgroundColor.withAlphaComponent(0.95))
            color.setFill()
            NSBezierPath(roundedRect: pill, xRadius: ph / 2, yRadius: ph / 2).fill()
            if r.kind == .keptGap {
                NSColor.separatorColor.setStroke(); NSBezierPath(roundedRect: pill.insetBy(dx: 0.5, dy: 0.5), xRadius: ph / 2, yRadius: ph / 2).stroke()
            }
            (label as NSString).draw(at: NSPoint(x: pill.minX + 5, y: pill.minY + 2), withAttributes: a)
            pills.append((pill, r))
        }
        if let pc = e.pendingCut {
            let rect = NSRect(x: x(pc.lowerBound), y: top, width: max(1, x(pc.upperBound) - x(pc.lowerBound)), height: bottom - top)
            NSColor.systemRed.withAlphaComponent(0.3).setFill(); rect.fill()
            hatch(rect, color: NSColor.systemRed.withAlphaComponent(0.5))
        }
    }

    static func short(_ d: Seconds) -> String {
        d < 10 ? String(format: "%.1fs", d) : (d < 60 ? "\(Int(d.rounded()))s" : TimeFormat.hms(d))
    }

    /// 入点 / 出点把手：最后画，盖在频谱和波形上
    private func drawBlockHandles(_ e: SubtitleEditor, width w: CGFloat, height h: CGFloat) {
        guard let b = e.block else { return }
        // 入点 / 出点把手：可以直接拖
            for (edge, isStart) in [(b.start, true), (b.end, false)] {
                let ex = x(edge)
                guard ex >= -4, ex <= w + 4 else { continue }
                NSColor.controlAccentColor.setFill()
                NSRect(x: ex - 1, y: overviewH + 1, width: 2, height: h - overviewH - cueH - 2).fill()
                // 把手放在频谱上沿（不压标尺的时间字）
                let tx = isStart ? ex - 1 : ex - 15
                let tab = NSBezierPath(roundedRect: NSRect(x: tx, y: rulerH + 2, width: 16, height: 16), xRadius: 3, yRadius: 3)
                tab.fill()
                let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor.white]
                ((isStart ? "入" : "出") as NSString).draw(at: NSPoint(x: tx + 3, y: rulerH + 3), withAttributes: a)
            }
    }

    /// 概览条：整块的字幕分布（绿=已翻译）+ 当前视图框 + 播放头
    /// 胶片条的范围：整块，两边各多看一点（能把入出点往外拖）。拖入出点时冻结，免得刻度跟着跑
    private var frozenOverview: (Seconds, Seconds)?
    private var overviewRange: (Seconds, Seconds)? {
        if let f = frozenOverview { return f }
        guard let b = editor?.block else { return nil }
        let pad = max(5, b.duration * 0.04)
        return (max(0, b.start - pad), max(b.end, b.start + 1) + pad)
    }
    private func ox(_ t: Seconds) -> CGFloat {
        guard let (a, b) = overviewRange else { return 0 }
        return CGFloat((t - a) / (b - a)) * bounds.width
    }
    private func otime(_ x: CGFloat) -> Seconds {
        guard let (a, b) = overviewRange else { return 0 }
        return a + Double(x / max(1, bounds.width)) * (b - a)
    }

    private func drawOverview(_ e: SubtitleEditor, width w: CGFloat) {
        NSColor(white: 0.08, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: w, height: overviewH).fill()
        // 画面：每格严格 16:9，放得下几格取几帧，多出的宽度均分成间隙（不拉伸、不裁切）
        let fw = (filmH * 16 / 9).rounded(.down)
        let n = max(1, Int((w + 1) / (fw + 1)))
        let gap = n > 1 ? (w - CGFloat(n) * fw) / CGFloat(n - 1) : 0
        for i in 0..<n {
            let x0 = CGFloat(i) * (fw + gap)
            let r = NSRect(x: x0, y: 0, width: fw, height: filmH)
            if let img = thumbs?.frame(at: otime(x0 + fw / 2)) {
                img.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.medium.rawValue])
            }
        }
        // 块外压暗
        if let b = e.block {
            NSColor(white: 0, alpha: 0.6).setFill()
            NSRect(x: 0, y: 0, width: max(0, ox(b.start)), height: overviewH).fill()
            NSRect(x: ox(b.end), y: 0, width: max(0, w - ox(b.end)), height: overviewH).fill()
        }
        // 要剪掉的地方：画面上压暗 + 斜纹，一眼看出整块剪成什么样
        for r in e.removals where r.removes {
            let rect = NSRect(x: ox(r.range.lowerBound), y: 0, width: max(1, ox(r.range.upperBound) - ox(r.range.lowerBound)), height: filmH)
            (r.kind == .manual ? NSColor.systemRed.withAlphaComponent(0.45) : NSColor(white: 0, alpha: 0.6)).setFill(); rect.fill()
            hatch(rect, color: NSColor(white: 1, alpha: r.kind == .manual ? 0.35 : 0.18))
        }
        // 下面一道：台词分布（绿=已翻译）
        let barY = filmH + 1, barH = overviewH - filmH - 2
        for c in e.doc?.cues ?? [] {
            let gone = e.isCut(c)
            (c.isTranslated ? NSColor.systemGreen : NSColor.systemBlue).withAlphaComponent(gone ? 0.25 : (c.id == e.selected ? 1 : 0.75)).setFill()
            NSRect(x: ox(c.start), y: barY, width: max(1, ox(c.end) - ox(c.start)), height: barH).fill()
        }
        // 标记：小旗
        if let b = e.block {
            NSColor.systemYellow.setFill()
            for (t, _) in Tighten.splitNote(b.note).marks {
                let mx = ox(t)
                NSRect(x: mx - 0.5, y: 0, width: 1.5, height: filmH).fill()
                let flag = NSBezierPath(); flag.move(to: NSPoint(x: mx, y: 0)); flag.line(to: NSPoint(x: mx + 7, y: 3.5)); flag.line(to: NSPoint(x: mx, y: 7)); flag.close(); flag.fill()
            }
            // 入点 / 出点：可以在这里直接拖
            NSColor.controlAccentColor.setFill()
            for edge in [b.start, b.end] { NSRect(x: ox(edge) - 1.5, y: 0, width: 3, height: overviewH).fill() }
        }
        // 当前时间轴看到的范围
        let vr = NSRect(x: ox(origin), y: 1, width: max(4, ox(origin + span) - ox(origin)), height: overviewH - 2)
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let path = NSBezierPath(roundedRect: vr.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2); path.lineWidth = 1.5; path.stroke()
        NSColor.systemRed.setFill(); NSRect(x: ox(e.time) - 1, y: 0, width: 2, height: overviewH).fill()
        NSColor.separatorColor.setFill(); NSRect(x: 0, y: overviewH, width: w, height: 1).fill()
    }

    // MARK: 鼠标

    private var inCueLane: (NSPoint) -> Bool { { [unowned self] p in p.y >= self.bounds.height - self.cueH - 4 } }

    /// 点在哪：边缘（块够宽时两头各 6px）/ 块体 / 空白
    private func hit(_ p: NSPoint, option: Bool = false) -> Drag {
        guard let e = editor else { return .none }
        if p.y < overviewH {
            if let b = e.block {
                if abs(p.x - ox(b.start)) <= 5 { return .filmStart }
                if abs(p.x - ox(b.end)) <= 5 { return .filmEnd }
            }
            return .overview
        }
        if let (_, r) = pills.last(where: { $0.0.insetBy(dx: -2, dy: -2).contains(p) }) { return .removal(r) }
        // 块的入点 / 出点：字幕行以上的任意高度，6px 以内
        if !inCueLane(p), let b = e.block {
            if abs(p.x - x(b.start)) <= 6 { return .blockStart }
            if abs(p.x - x(b.end)) <= 6 { return .blockEnd }
        }
        guard inCueLane(p) else { return .pan(p.x, origin, false) }
        for c in (e.doc?.cues ?? []).reversed() {
            let x0 = x(c.start), x1 = x(c.end)
            let edge: CGFloat = x1 - x0 > 16 ? 6 : 3
            if abs(p.x - x0) <= edge { return .start(c.id) }
            if abs(p.x - x1) <= edge { return .end(c.id) }
            if p.x > x0 && p.x < x1 { return option ? .move(c.id, t(p.x) - c.start) : .select(c.id) }
        }
        return .pan(p.x, origin, false)
    }

    /// 拖边缘时吸附：相邻字幕的边、播放头（屏幕上 6px 以内）
    private func snap(_ tp: Seconds, excluding id: UUID) -> Seconds {
        guard let e = editor else { return tp }
        var targets = [e.time]
        for c in e.doc?.cues ?? [] where c.id != id { targets += [c.start, c.end] }
        let tol = Double(6 / max(1, bounds.width)) * span
        return targets.min { abs($0 - tp) < abs($1 - tp) }.flatMap { abs($0 - tp) <= tol ? $0 : nil } ?? tp
    }

    override func mouseDown(with ev: NSEvent) {
        window?.makeFirstResponder(self)
        guard let e = editor else { return }
        let p = convert(ev.locationInWindow, from: nil)
        // 只认落在自己范围里的点击（合成事件可能带着窗口原点之类的坐标进来）
        guard bounds.contains(p) else { drag = .none; return }
        drag = hit(p, option: ev.modifierFlags.contains(.option))
        // ⇧ 在频谱 / 波形上拖：剪掉一段
        if ev.modifierFlags.contains(.shift), p.y >= rulerH, !inCueLane(p) {
            switch drag { case .pan, .removal: drag = .cutting(t(p.x)); return; default: break }
        }
        if ev.clickCount == 2 {
            switch drag {
            case .select: e.focusZH = true
            case .pan where inCueLane(p): e.seek(t(p.x)); e.newCue()
            default: break
            }
            drag = .none
            return
        }
        switch drag {
        case .start(let id), .end(let id), .move(let id, _):
            e.selected = id; e.beginGesture()
        case .select(let id):
            e.choose(id)
        case .overview:
            scrub(to: otime(p.x))
        case .filmStart, .filmEnd:
            frozenOverview = overviewRange
        case .removal(let r):
            e.toggleRemoval(r); drag = .none
        case .pan, .none, .blockStart, .blockEnd, .cutting:
            break
        }
    }

    // FlowDown 的规则：连续输入先攒到下一帧，每帧最多处理一次。鼠标事件可以比屏幕刷新快很多
    // （高回报率鼠标 500–1000 Hz），每个事件都改模型、重画、写 cut.json 会越拖越卡。
    private var pendingDrag: NSEvent?
    private var dragLink: CADisplayLink?

    override func mouseDragged(with ev: NSEvent) {
        pendingDrag = ev
        if dragLink == nil {
            let l = displayLink(target: self, selector: #selector(dragTick))
            l.add(to: .main, forMode: .common)
            dragLink = l
        }
        dragLink?.isPaused = false
    }

    @objc private func dragTick() {
        guard let ev = pendingDrag else { dragLink?.isPaused = true; return }
        pendingDrag = nil
        applyDrag(ev)
    }

    /// 松手前把还没处理的最后一下补上，再停掉
    private func flushDrag() {
        if let ev = pendingDrag { pendingDrag = nil; applyDrag(ev) }
        dragLink?.isPaused = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { dragLink?.invalidate(); dragLink = nil; pendingDrag = nil }
    }

    private func applyDrag(_ ev: NSEvent) {
        guard let e = editor else { return }
        let p = convert(ev.locationInWindow, from: nil)
        let tp = t(p.x)
        switch drag {
        case .start(let id): e.updateCue(id, undoable: false) { $0.start = min($0.end - 0.05, max(0, self.snap(tp, excluding: id))) }
        case .end(let id): e.updateCue(id, undoable: false) { $0.end = max($0.start + 0.05, self.snap(tp, excluding: id)) }
        case .move(let id, let grab): e.updateCue(id, undoable: false) { c in let d = c.duration; c.start = max(0, tp - grab); c.end = c.start + d }
        case .pan(let x0, let start0, let moved):
            if moved || abs(p.x - x0) > 3 {
                drag = .pan(x0, start0, true)
                NSCursor.closedHand.set()
                e.viewStart = max(0, start0 - Double((p.x - x0) / max(1, bounds.width)) * span)
            }
        case .overview: scrub(to: otime(p.x))
        case .filmStart: e.moveBlockEdge(start: true, to: otime(p.x))
        case .filmEnd: e.moveBlockEdge(start: false, to: otime(p.x))
        case .blockStart: e.moveBlockEdge(start: true, to: tp)
        case .blockEnd: e.moveBlockEdge(start: false, to: tp)
        case .cutting(let a): e.pendingCut = min(a, tp)...max(a, tp)
        case .select, .none, .removal: break
        }
    }

    override func mouseUp(with ev: NSEvent) {
        flushDrag()
        // 空白处没拖动 = 单击定位
        if case .pan(let x0, _, false) = drag, let e = editor { e.seek(t(x0)) }
        if case .cutting = drag, let e = editor, let pc = e.pendingCut { e.pendingCut = nil; e.cut(pc.lowerBound, pc.upperBound) }
        drag = .none
        if frozenOverview != nil { frozenOverview = nil; needsDisplay = true }
        NSCursor.arrow.set()
    }

    /// 胶片条上点 / 拖：播放头跟过去，时间轴视图居中到那里
    private func scrub(to tc: Seconds) {
        guard let e = editor else { return }
        e.seek(tc)
        centerView(at: tc)
    }

    private func centerView(at tc: Seconds) {
        guard let e = editor else { return }
        e.viewStart = max(0, tc - e.viewSpan / 2)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func mouseMoved(with ev: NSEvent) {
        let h = hit(convert(ev.locationInWindow, from: nil), option: ev.modifierFlags.contains(.option))
        switch h {
        case .start, .end, .blockStart, .blockEnd, .filmStart, .filmEnd: NSCursor.resizeLeftRight.set()
        case .move, .pan: NSCursor.openHand.set()
        case .select, .overview, .removal: NSCursor.pointingHand.set()
        case .cutting, .none: NSCursor.arrow.set()
        }
        let tip: String?
        if case .removal(let r) = h {
            tip = r.kind == .manual ? "手动剪掉的，点一下恢复" : (r.removes ? "没台词的空档，紧缩时切掉；点一下留下" : "这段空档留着；点一下切掉")
        } else if case .overview = h, let e = editor {
            // 胶片条：时刻；靠近标记时显示标记文字
            let p = convert(ev.locationInWindow, from: nil)
            let tm = otime(p.x)
            let mark = e.block.flatMap { b in Tighten.splitNote(b.note).marks.first { abs(ox($0.0) - p.x) <= 5 } }
            tip = mark.map { "\(TimeFormat.hms($0.0))  \($0.1)" } ?? TimeFormat.hms(tm)
        } else if case .filmStart = h { tip = "拖动改入点" } else if case .filmEnd = h { tip = "拖动改出点" } else { tip = nil }
        if toolTip != tip { toolTip = tip }
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    // MARK: 平移与缩放

    override func scrollWheel(with ev: NSEvent) {
        guard let e = editor else { return }
        if ev.modifierFlags.contains(.command) { zoom(by: 1 - ev.scrollingDeltaY * 0.01, at: ev); return }
        let d = abs(ev.scrollingDeltaX) > abs(ev.scrollingDeltaY) ? ev.scrollingDeltaX : ev.scrollingDeltaY
        e.viewStart = max(0, e.viewStart - Double(d / bounds.width) * e.viewSpan)
    }

    override func magnify(with ev: NSEvent) { zoom(by: 1 - ev.magnification, at: ev) }

    private func zoom(by f: CGFloat, at ev: NSEvent) {
        guard let e = editor else { return }
        let anchor = t(convert(ev.locationInWindow, from: nil).x)
        let newSpan = min(1800, max(2, e.viewSpan * Double(f)))
        let ratio = (anchor - e.viewStart) / e.viewSpan
        e.viewSpan = newSpan
        e.viewStart = max(0, anchor - ratio * newSpan)
    }

    // MARK: 键盘

    override func keyDown(with ev: NSEvent) {
        guard let e = editor else { return super.keyDown(with: ev) }
        let shift = ev.modifierFlags.contains(.shift)
        switch ev.keyCode {
        case 49: e.togglePlay()                                  // 空格
        case 123: e.seek(e.time - (shift ? 5 : 1))               // ←
        case 124: e.seek(e.time + (shift ? 5 : 1))               // →
        case 126: e.select(offset: -1)                           // ↑
        case 125: e.select(offset: 1)                            // ↓
        case 51, 117: e.deleteSelected()                         // ⌫ / ⌦
        default:
            switch ev.charactersIgnoringModifiers?.lowercased() {
            case "q": e.nudge(start: true, by: -0.05)
            case "w": e.nudge(start: true, by: 0.05)
            case "e": e.nudge(start: false, by: -0.05)
            case "r": e.nudge(start: false, by: 0.05)
            case "[": e.setEdgeToPlayhead(start: true)
            case "]": e.setEdgeToPlayhead(start: false)
            case "l": e.playSelected()
            case "n": e.newCue()
            case "k": e.split()
            case "m": e.mergeNext()
            case "x": e.toggleCutSelected()
            case "f": e.toggleMarkHere()
            default: super.keyDown(with: ev)
            }
        }
    }
}
