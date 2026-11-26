import ClipCore
import SwiftUI

/// 一条信号轨道。
struct Lane: Identifiable {
    enum Style { case line, bars }
    let id: String
    let color: Color
    let values: [Double]
    let style: Style
    let caption: String
    /// 低于它的不画（声轨：大多数分钟都有十几 dB 的小起伏，只看突出的）
    var base: Double = 0
}

enum Palette {
    static let speech = Color(red: 0.35, green: 0.61, blue: 0.94)
    static let chat = Color(red: 0.23, green: 0.71, blue: 0.54)
    static let laugh = Color(red: 0.91, green: 0.51, blue: 0.31)
    static let heat = Color(red: 0.86, green: 0.36, blue: 0.52)
    static let loud = Color(red: 0.85, green: 0.70, blue: 0.20)
    static let drift = Color(red: 0.62, green: 0.56, blue: 0.94)
    /// 粗筛分和候选段（和图标里的入出点同一个橙）
    static let triage = Color(red: 1.0, green: 0.62, blue: 0.04)
    static let cutBlock = Color(red: 0.16, green: 0.66, blue: 0.70)
    /// YouTube 自动字幕（相对 ASR）
    static let youtube = Color(red: 0.88, green: 0.62, blue: 0.24)
    static let youtubeText = Color(red: 0.72, green: 0.50, blue: 0.22)
    static let mincho = "Hiragino Mincho ProN"
    /// agent 写的、还没人确认的译文（系统靛蓝，深浅色自动适配）
    static let draft = Color(nsColor: .systemIndigo)
}

struct ScoutView: View {
    @Bindable var model: AppModel

    var body: some View {
        if let s = model.loaded {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Color.clear.frame(width: 112)
                    Filmstrip(thumbs: model.thumbs, from: 0, to: s.data.duration, height: 44) { t in
                        let m = Int(t / 60); model.selection = max(0, m - 1)...(m + 1)
                    }
                }
                .frame(height: 44)
                .background(.black.opacity(0.85))
                TracksView(stream: s, selection: $model.selection, cut: model.cut, thumbs: model.thumbs,
                           now: model.playerTime ?? model.previewTime,
                           addClip: { model.addTriageClip($0) }, coveredBy: { model.blockCovering(clip: $0) })
                Divider()
                SelectionDetail(model: model)
                    .frame(maxHeight: .infinity)
            }
            .background(ScoutKeys(model: model))
            .onChange(of: model.selection) { _, r in
                // 换了一段：预览回到这段开头；正在播的不在新范围里就停掉，免得画面和下面的台词对不上
                guard let r else { return }
                let a = Double(r.lowerBound) * 60, b = Double(r.upperBound + 1) * 60
                if let t = model.playerTime, !(a...b).contains(t) { model.stopPlayer() }
                if let t = model.previewTime, (a...b).contains(t) { return }
                model.previewTime = a
            }
        } else if model.loading {
            ProgressView()
        } else {
            ContentUnavailableView("粘贴一个直播链接", systemImage: "antenna.radiowaves.left.and.right")
        }
    }
}

// MARK: - 多轨

struct TracksView: View {
    let stream: LoadedStream
    @Binding var selection: ClosedRange<Int>?
    /// 割点表：在轨道上画成青色块，方便对着信号试切
    var cut: Cut? = nil
    var thumbs: Thumbnails? = nil
    /// 下面预览 / 台词正在看的那一刻：轨道上画一根红竖线，上下对得上
    var now: Seconds? = nil
    /// 粗筛候选段 → 剪辑块；nil = 不显示「+」
    var addClip: ((Int) -> Void)? = nil
    /// 候选段已经被哪一块盖住
    var coveredBy: ((TriageClip) -> String?)? = nil
    @State private var hover: CGPoint?

    private let header: CGFloat = 112
    private let ruler: CGFloat = 46
    private let laneH: CGFloat = 76
    @State private var dragStart: Int?

    var lanes: [Lane] {
        let m = stream.signals.minutes
        var lanes: [Lane] = []
        if let t = stream.triage {
            // 30 秒一格的粗筛分，按分钟取较高的一格；只画正分（高于局部常态的部分）
            let perMin = max(1, Int(60 / t.options.bin))
            let vals = (0..<m.count).map { i in
                (i * perMin..<min(t.bins, (i + 1) * perMin)).map { t.score[$0] }.max().map { max(0, $0) } ?? 0
            }
            lanes.append(Lane(id: "粗筛", color: Palette.triage, values: vals, style: .line, caption: "z 分"))
        }
        lanes += [
            Lane(id: "台词", color: Palette.speech, values: m.map { Double($0.chars) }, style: .line, caption: "字/分"),
            Lane(id: "弹幕", color: Palette.chat, values: m.map { Double($0.chat - $0.greetings) }, style: .line, caption: "条/分"),
            Lane(id: "笑", color: Palette.laugh, values: m.map { Double($0.reactions[.laugh, default: 0]) }, style: .bars, caption: "条/分"),
        ]
        if stream.signals.hasLoud {
            lanes.append(Lane(id: "声", color: Palette.loud, values: m.map(\.loud), style: .bars, caption: "dB 突增", base: 15))
        }
        if stream.signals.hasHeat {
            lanes.append(Lane(id: "热度", color: Palette.heat, values: m.map(\.heat), style: .line, caption: "重播"))
        }
        if !stream.drift.isEmpty {
            lanes.append(Lane(id: "漂移", color: Palette.drift, values: stream.drift, style: .line, caption: "5 分钟窗"))
        }
        return lanes
    }

    var body: some View {
        let n = stream.signals.minutes.count
        GeometryReader { geo in
            let plotW = geo.size.width - header
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    // 旗子那一行的说明
                    VStack(alignment: .leading, spacing: 2) {
                        Text("候选").font(.callout)
                        Text(stream.notes.isEmpty ? "按热度排名" : "按粗筛排名").font(.caption2).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .frame(width: header, height: ruler, alignment: .leading)
                    .help("粗筛（弹幕 + 字幕 + 评论，30 秒一格，相对前后 10 分钟的稳健 z 分数）最高的几段，数字是名次；点旗子选中那一段（和右边候选栏同一份，那里写着为什么）。↑ ↓ 换上一个 / 下一个候选，空格播放 / 暂停预览")
                    ForEach(lanes) { lane in
                        VStack(alignment: .leading) {
                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 1).fill(lane.color).frame(width: 3, height: 12)
                                Text(lane.id).font(.callout)
                            }
                            Spacer()
                            Text(lane.id == "漂移" ? lane.caption
                                 : lane.id == "粗筛" ? "\(stream.triage?.clips.count ?? 0) 个候选段"
                                 : "\(Int(lane.values.max() ?? 0)) \(lane.caption)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .frame(width: header, height: laneH, alignment: .leading)
                        .overlay(alignment: .bottom) { Divider() }
                    }
                }
                .frame(width: header)
                .background(.background.secondary)
                .overlay(alignment: .trailing) { Divider() }

                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        draw(ctx: ctx, size: size, n: n)
                        if let t = now {
                            let px = CGFloat(t / 60 / Double(n)) * size.width
                            ctx.fill(Path(CGRect(x: px - 0.75, y: ruler, width: 1.5, height: size.height - ruler)), with: .color(.red.opacity(0.85)))
                        }
                    }
                    .gesture(selectGesture(width: plotW, n: n))
                    .onContinuousHover { phase in
                        if case .active(let p) = phase { hover = p } else { hover = nil }
                    }
                    .overlay(alignment: .topLeading) {
                        // 悬停预览：光标处那一刻的画面（sb0，没拉到时先用 sb1）
                        if let p = hover, let thumbs {
                            let t = Double(p.x / plotW) * Double(n) * 60
                            VStack(alignment: .leading, spacing: 4) {
                                FrameView(image: thumbs.frame(at: t, large: true)).frame(width: 224, height: 126)
                                Text(TimeFormat.hms(t)).font(.caption.monospacedDigit()).foregroundStyle(.white)
                                    .padding(.horizontal, 6).padding(.bottom, 4)
                            }
                            .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 4))
                            .shadow(radius: 6)
                            // 留在轨道区内：下方放不下就翻到光标上方
                            .offset(x: p.x + 246 > plotW ? max(0, p.x - 246) : p.x + 16,
                                    y: p.y + 170 > geo.size.height ? max(ruler + 4, p.y - 166) : max(ruler + 4, p.y + 18))
                            .allowsHitTesting(false)
                        }
                    }

                    // 候选小旗：可点击
                    // 割点段号：点一下把选区设成这一块
                    ForEach(cut?.enabled ?? []) { seg in
                        let x0 = CGFloat(seg.start / 60 / Double(n)) * plotW
                        Button { selection = Int(seg.start / 60)...max(Int(seg.start / 60), Int((seg.end - 0.01) / 60)) } label: {
                            Text(seg.id)
                                .font(.system(size: 10, weight: .semibold).monospaced())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Palette.cutBlock, in: RoundedRectangle(cornerRadius: 2))
                        }
                        .buttonStyle(.plain)
                        .position(x: min(x0 + 9, plotW - 9), y: ruler + 11)
                        .help("\(seg.id) \(seg.title) · \(TimeFormat.hms(seg.start))–\(TimeFormat.hms(seg.end))")
                    }
                    // 粗筛的 11–24 分钟候选段：画在「粗筛」轨上。标签和「+」是一组，挨太近的错到上一行，不互相压
                    if let t = stream.triage, lanes.first?.id == "粗筛" {
                        let clipRows = clipLabelRows(t.clips, n: n, width: plotW)
                        ForEach(Array(t.clips.enumerated()), id: \.offset) { i, c in
                            let x0 = CGFloat(c.start / 60 / Double(n)) * plotW
                            HStack(spacing: 4) {
                                Button { selection = Int(c.start / 60)...max(Int(c.start / 60), Int((c.end - 0.01) / 60)) } label: {
                                    Text("段\(i + 1) · \(Int(((c.end - c.start) / 60).rounded())) 分")
                                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                                        .foregroundStyle(Palette.triage)
                                }
                                .buttonStyle(.plain)
                                .help("候选段 \(i + 1) · \(TimeFormat.hms(c.start))–\(TimeFormat.hms(c.end)) · 段内 \(c.peaks) 个峰 · 起止吸到 \(c.startSnap) / \(c.endSnap)")
                                // 一键变成剪辑块；已被某块盖住大半就只标出是哪块
                                if let blk = coveredBy?(c) {
                                    Text("已在 \(blk)")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(Palette.cutBlock)
                                        .help("这一段大半已经在剪辑块 \(blk) 里")
                                } else if let addClip {
                                    Button { addClip(i) } label: {
                                        Image(systemName: "plus")
                                            .font(.system(size: 8, weight: .bold))
                                            .foregroundStyle(.white)
                                            .frame(width: 14, height: 14)
                                            .background(Palette.triage, in: RoundedRectangle(cornerRadius: 3))
                                    }
                                    .buttonStyle(.plain)
                                    .help("把候选段 \(i + 1) 加成剪辑块：用吸附后的起止，段里的峰写成标记")
                                }
                            }
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(.background.opacity(0.88), in: RoundedRectangle(cornerRadius: 3))
                            .fixedSize()
                            .offset(x: min(max(0, x0), plotW - Self.clipLabelW), y: ruler + laneH - 22 - CGFloat(clipRows[i]) * 20)
                        }
                    }
                    let rows = flagRows(n, width: plotW)
                    ForEach(Array(stream.peaks.enumerated()), id: \.offset) { i, p in
                        let x = (Double(p.first) + Double(p.last - p.first + 1) / 2) / Double(n) * plotW
                        let on = selection == p.first...p.last
                        Button { selection = p.first...p.last } label: {
                            Text("\(i + 1)")
                                .font(.system(size: 9, weight: .medium).monospacedDigit())
                                .frame(minWidth: 15, minHeight: 15)
                                .background(on ? Color.accentColor : Color.secondary.opacity(0.25), in: RoundedRectangle(cornerRadius: 3))
                                .foregroundStyle(on ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                        .position(x: x, y: 10 + CGFloat(min(rows[i], 1)) * 17 - (rows[i] > 0 ? 3 : 0))
                        .help("候选第 \(i + 1) 名 · \(TimeFormat.hms(p.start)) · 综合热度 \(String(format: "%+.1f", p.score))")
                    }
                }
            }
        }
        .frame(height: ruler + laneH * CGFloat(lanes.count))
        .clipped()
        .background(.background)
    }

    /// 候选段标签组（「段N · 24 分」+「+」或「已在 X」）的大致宽度，用来判断会不会压到相邻的
    static let clipLabelW: CGFloat = 112

    private func clipLabelRows(_ clips: [TriageClip], n: Int, width: CGFloat) -> [Int] {
        var placed: [(CGFloat, Int)] = []
        return clips.map { c in
            let x = min(max(0, CGFloat(c.start / 60 / Double(n)) * width), width - Self.clipLabelW)
            var row = 0
            while placed.contains(where: { $0.1 == row && abs($0.0 - x) < Self.clipLabelW + 4 }) { row += 1 }
            placed.append((x, row))
            return min(row, 2)
        }
    }

    /// 小旗挨得太近时往下错开一行
    private func flagRows(_ n: Int, width: CGFloat) -> [Int] {
        var placed: [(CGFloat, Int)] = []
        return stream.peaks.map { p in
            let x = (Double(p.first) + Double(p.last - p.first + 1) / 2) / Double(n) * width
            var row = 0
            while placed.contains(where: { $0.1 == row && abs($0.0 - x) < 18 }) { row += 1 }
            placed.append((x, row))
            return row
        }
    }

    private func minute(at x: CGFloat, width: CGFloat, n: Int) -> Int {
        min(n - 1, max(0, Int(x / width * CGFloat(n))))
    }

    private func selectGesture(width: CGFloat, n: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let a = dragStart ?? minute(at: v.startLocation.x, width: width, n: n)
                dragStart = a
                let b = minute(at: v.location.x, width: width, n: n)
                selection = min(a, b)...max(a, b)
            }
            .onEnded { _ in dragStart = nil }
    }

    private func draw(ctx: GraphicsContext, size: CGSize, n: Int) {
        let w = size.width
        let x = { (i: Double) in CGFloat(i / Double(n)) * w }

        // 标尺：每 30 分钟一格
        for m in stride(from: 0, to: n, by: 30) {
            let px = x(Double(m))
            ctx.stroke(Path { $0.move(to: CGPoint(x: px, y: ruler - 12)); $0.addLine(to: CGPoint(x: px, y: ruler)) },
                       with: .color(.secondary.opacity(0.5)), lineWidth: 1)
            ctx.draw(Text(String(format: "%d:%02d", m / 60, m % 60)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary),
                     at: CGPoint(x: px + 3, y: ruler - 7), anchor: .leading)
        }
        ctx.stroke(Path { $0.move(to: CGPoint(x: 0, y: ruler)); $0.addLine(to: CGPoint(x: w, y: ruler)) }, with: .color(.secondary.opacity(0.3)))

        // 割点块（在选区下面）
        for seg in cut?.enabled ?? [] {
            let r = CGRect(x: x(seg.start / 60), y: ruler, width: max(2, x(seg.end / 60) - x(seg.start / 60)), height: size.height - ruler)
            ctx.fill(Path(r), with: .color(Palette.cutBlock.opacity(0.13)))
            ctx.fill(Path(CGRect(x: r.minX, y: ruler, width: r.width, height: 3)), with: .color(Palette.cutBlock))
        }

        // 选区
        if let s = selection {
            let r = CGRect(x: x(Double(s.lowerBound)), y: ruler, width: max(2, x(Double(s.upperBound + 1)) - x(Double(s.lowerBound))), height: size.height - ruler)
            ctx.fill(Path(r), with: .color(.accentColor.opacity(0.16)))
            ctx.stroke(Path(r), with: .color(.accentColor.opacity(0.8)), lineWidth: 1)
        }

        // 话题断点：贯穿所有轨道的细虚线
        for c in stream.chapters {
            let px = x(Double(c))
            ctx.stroke(Path { $0.move(to: CGPoint(x: px, y: ruler)); $0.addLine(to: CGPoint(x: px, y: size.height)) },
                       with: .color(Palette.drift.opacity(0.55)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }

        if let t = stream.triage, lanes.first?.id == "粗筛" {
            for c in t.clips {
                let a = x(c.start / 60), b = x(c.end / 60), top = ruler + 4, bot = ruler + laneH - 4
                ctx.fill(Path(CGRect(x: a, y: top, width: b - a, height: bot - top)), with: .color(Palette.triage.opacity(0.08)))
                var br = Path()
                br.move(to: CGPoint(x: a + 5, y: top)); br.addLine(to: CGPoint(x: a, y: top)); br.addLine(to: CGPoint(x: a, y: bot)); br.addLine(to: CGPoint(x: a + 5, y: bot))
                br.move(to: CGPoint(x: b - 5, y: top)); br.addLine(to: CGPoint(x: b, y: top)); br.addLine(to: CGPoint(x: b, y: bot)); br.addLine(to: CGPoint(x: b - 5, y: bot))
                ctx.stroke(br, with: .color(Palette.triage), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }

        for (k, lane) in lanes.enumerated() {
            let top = ruler + CGFloat(k) * laneH
            let mx = max(lane.base + 1, lane.values.max() ?? 1)
            let y = { (v: Double) in top + laneH - CGFloat(max(0, v - lane.base) / (mx - lane.base)) * (laneH - 8) }
            switch lane.style {
            case .line:
                var line = Path()
                for (i, v) in lane.values.enumerated() {
                    let p = CGPoint(x: x(Double(i) + 0.5), y: y(v))
                    i == 0 ? line.move(to: p) : line.addLine(to: p)
                }
                var area = line
                area.addLine(to: CGPoint(x: x(Double(n) - 0.5), y: top + laneH))
                area.addLine(to: CGPoint(x: x(0.5), y: top + laneH))
                area.closeSubpath()
                ctx.fill(area, with: .color(lane.color.opacity(0.16)))
                ctx.stroke(line, with: .color(lane.color), style: StrokeStyle(lineWidth: 1.25, lineJoin: .round))
            case .bars:
                let bw = max(1, w / CGFloat(n) * 0.7)
                for (i, v) in lane.values.enumerated() where v > lane.base {
                    ctx.fill(Path(CGRect(x: x(Double(i)), y: y(v), width: bw, height: top + laneH - y(v))), with: .color(lane.color))
                }
            }
            ctx.stroke(Path { $0.move(to: CGPoint(x: 0, y: top + laneH)); $0.addLine(to: CGPoint(x: w, y: top + laneH)) },
                       with: .color(.secondary.opacity(0.15)))
            // 台词轨底部的来源条：琥珀 = YouTube 字幕，蓝 = ASR
            if lane.id == "台词" {
                let src = stream.data.transcriptSource
                let y0 = top + laneH - 3
                if src == .youtube || src == .mixed {
                    ctx.fill(Path(CGRect(x: 0, y: y0, width: w, height: 3)), with: .color(Palette.youtube.opacity(0.8)))
                }
                let spans: [ClosedRange<Seconds>] = src == .asr ? [0...stream.data.duration] : stream.data.asrCoverage
                for r in spans {
                    ctx.fill(Path(CGRect(x: x(r.lowerBound / 60), y: y0, width: max(2, x(r.upperBound / 60) - x(r.lowerBound / 60)), height: 3)), with: .color(Palette.speech))
                }
            }
        }
    }
}

// MARK: - 选区内容

struct SelectionDetail: View {
    @Bindable var model: AppModel
    @State private var lineCache = LineCache<LineKey>()
    @State private var chatCache = LineCache<LineKey>()

    struct LineKey: Equatable { let stream: String; let range: ClosedRange<Int>; let cues: Int }

    var body: some View {
        if let s = model.selection, let st = model.loaded {
            let a = Double(s.lowerBound) * 60, b = Double(s.upperBound + 1) * 60
            let key = LineKey(stream: st.data.id, range: s, cues: st.data.transcript.count)
            let lines = lineCache.get(key) {
                model.lines(in: s).enumerated().map { i, c in
                    let yt = model.origin(c) == .youtube
                    return LineItem(id: "l\(i)-\(c.start)", time: c.start, body: LineText.transcript(c.text, youtube: yt),
                                    tip: yt ? "YouTube 自动字幕" : nil, bar: yt ? NSColor(Palette.youtube).withAlphaComponent(0.9) : nil)
                }
            }
            let chat = chatCache.get(key) {
                model.chat(in: s).enumerated().map { i, m in LineItem(id: "c\(i)-\(m.time)", time: m.time, body: LineText.chat(m)) }
            }
            // 「现在」：在播就是播放头，没在播就是悬停 / 点过的那一刻
            let now = model.playerTime ?? model.previewTime
            let curLine = now.flatMap { t in lines.last { $0.time <= t + 0.05 }?.id }
            let curChat = now.flatMap { t in chat.last { $0.time <= t + 0.05 }?.id }
            let playing = model.player != nil
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    // 头部固定：滚台词时「加入剪辑」一直在手边
                    VStack(alignment: .leading, spacing: 10) {
                        Filmstrip(thumbs: model.thumbs, from: a, to: b, height: 72) { t in model.previewTime = t; if playing { model.seekOrPlay(t) } }
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                        header(s, a: a, b: b)
                    }
                    .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 8)
                    Divider()
                    LineList(items: lines, version: "\(lineCache.version)", current: curLine,
                             follow: playing ? curLine : nil, timeWidth: 56,
                             onTap: { model.previewTime = $0.time; model.seekOrPlay($0.time) },
                             onHover: { item in if !playing, let item { model.previewTime = item.time } })
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .help("悬停看画面 · 点一下从这句开始播")
                }
                Divider()
                VStack(spacing: 0) {
                    let t = model.previewTime.flatMap { $0 >= a - 30 && $0 <= b + 30 ? $0 : nil } ?? a
                    PreviewPane(model: model, time: t)
                        .frame(width: 280, height: 158)
                    Divider()
                    LineList(items: chat, version: "\(chatCache.version)", current: curChat,
                             dimAfter: playing ? now : nil, follow: playing ? curChat : nil, followAt: .bottom, timeWidth: 50,
                             onTap: { model.previewTime = $0.time; model.seekOrPlay($0.time) },
                             onHover: { item in if !playing, let item { model.previewTime = item.time } })
                        .padding(.horizontal, 4).padding(.vertical, 4)
                }
                .frame(width: 280)
            }
        } else {
            Color.clear
        }
    }

    @ViewBuilder private func header(_ s: ClosedRange<Int>, a: Seconds, b: Seconds) -> some View {
        HStack {
            Text("\(TimeFormat.hms(a)) – \(TimeFormat.hms(b))")
                .font(.callout.monospacedDigit()).fixedSize()
                .foregroundStyle(Color.accentColor)
            Spacer()
            if let blk = model.blockAtSelection {
                // 选区和已有块重叠：点开去剪辑页；「…」把块改成这个范围或另加一块
                Button { model.cutSelection = blk.id; model.workspace = .cut } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(blk.id).font(.callout.monospaced().weight(.semibold))
                        Text(blk.title).font(.callout).lineLimit(1)
                        Image(systemName: "arrow.right").font(.caption)
                    }
                }
                .buttonStyle(.quietProminent)
                .help("这段已在剪辑里 · 点开（\(blk.title)）")
                Menu {
                    Button("把 \(blk.id) 改成这个范围") { model.setBlockRangeToSelection(blk.id) }
                    Button("另加一块") { model.addSelectionToCut() }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            } else {
                Button { model.addSelectionToCut() } label: { Label("加入剪辑", systemImage: "plus") }
                    .buttonStyle(.quietProminent)
                    .help("⌘↩")
            }
        }
    }
}

// MARK: - 候选

struct CandidatesInspector: View {
    @Bindable var model: AppModel
    @State private var cache = LineCache<String>()

    var body: some View {
        if !model.results.isEmpty {
            SearchResults(model: model)
        } else if let s = model.loaded {
            let items = cache.get(s.data.id + s.peaks.map { "\($0.first)-\($0.last)" }.joined(separator: ",")) {
                s.peaks.enumerated().map { i, p in
                    LineItem(id: "p\(p.first)-\(p.last)", time: p.start,
                             body: i < s.notes.count ? LineText.candidate(s.notes[i], hook: hook(p)) : LineText.hook(hook(p)),
                             tip: "候选第 \(i + 1) 名 · \(TimeFormat.hms(p.start))–\(TimeFormat.hms(p.end)) · 综合热度 \(String(format: "%+.1f", p.score))",
                             lead: LineText.lead(rank: i + 1, time: TimeFormat.hm(p.start)))
                }
            }
            let sel = model.selection.map { "p\($0.lowerBound)-\($0.upperBound)" }
            LineList(items: items, version: "\(cache.version)", selected: sel, timeWidth: 58) { item in
                if let p = s.peaks.first(where: { "p\($0.first)-\($0.last)" == item.id }) { model.selection = p.first...p.last }
            }
            .padding(.horizontal, 4).padding(.vertical, 6)
        }
    }

    /// 候选里最长的一句台词，当作这一段的「钩子」
    func hook(_ p: Peak) -> String {
        model.lines(in: p.first...p.last).map(\.text).max { $0.count < $1.count } ?? ""
    }
}

// MARK: - 搜索结果

struct SearchResults: View {
    @Bindable var model: AppModel
    @State private var cache = LineCache<[HybridSearch.Hit]>()

    var body: some View {
        let items = cache.get(model.results) {
            let top = max(0.001, model.results.map(\.score).max() ?? 1)
            return model.results.map { h in
                // 这一分钟里最长的一句，整句显示
                let text = model.lines(in: h.minute...h.minute).map(\.text).max { $0.count < $1.count } ?? ""
                return LineItem(id: "m\(h.minute)", time: Double(h.minute) * 60, body: LineText.hook(text),
                                tip: String(format: "语义 %.2f · 词面 %.2f", h.semantic, h.lexical),
                                lead: LineText.lead(rank: nil, time: TimeFormat.hm(Double(h.minute) * 60)), meter: h.score / top)
            }
        }
        let sel = model.selection.map { "m\(($0.lowerBound + $0.upperBound) / 2)" }
        LineList(items: items, version: "\(cache.version)", selected: sel, timeWidth: 52) { item in
            if let m = Int(item.id.dropFirst()) { model.selection = max(0, m - 1)...(m + 1) }
        }
        .padding(.horizontal, 4).padding(.vertical, 6)
    }
}

/// 侦察页键盘：空格 播放 / 暂停预览，↑ ↓ 上一个 / 下一个候选（或搜索结果）。文字框里打字时不拦。
struct ScoutKeys: View {
    let model: AppModel
    @State private var monitor: Any?

    var body: some View {
        Color.clear
            .onAppear {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] ev in
                    guard let model, model.workspace == .scout,
                          ev.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                          !(NSApp.keyWindow?.firstResponder is NSText),
                          !(NSApp.keyWindow?.firstResponder is NSTableView) else { return ev }   // 侧边栏列表自己用 ↑ ↓
                    switch ev.keyCode {
                    case 49:  // 空格
                        model.togglePreview(); return nil
                    case 125, 126:  // ↓ ↑
                        model.stepCandidate(ev.keyCode == 125 ? 1 : -1); return nil
                    default: return ev
                    }
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
    }
}

extension AppModel {
    /// 空格：在播就暂停 / 继续；没在播就从预览那一刻（没有就选区开头）起播
    func togglePreview() {
        if let p = player {
            if p.rate == 0 { p.play() } else { p.pause() }
            return
        }
        guard let s = selection else { return }
        play(at: previewTime ?? Double(s.lowerBound) * 60)
    }

    /// ↑ ↓：在候选（有搜索结果时在搜索结果）里上下走
    func stepCandidate(_ d: Int) {
        let ranges: [ClosedRange<Int>] = results.isEmpty
            ? (loaded?.peaks ?? []).map { $0.first...$0.last }
            : results.map { max(0, $0.minute - 1)...($0.minute + 1) }
        guard !ranges.isEmpty else { return }
        let i = selection.flatMap { ranges.firstIndex(of: $0) }
        let j = i.map { min(ranges.count - 1, max(0, $0 + d)) } ?? (d > 0 ? 0 : ranges.count - 1)
        selection = ranges[j]
    }
}
