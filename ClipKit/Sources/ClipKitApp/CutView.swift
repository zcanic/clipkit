import ClipCore
import SwiftUI
import UniformTypeIdentifiers

/// 剪辑页：一排块卡片（成片顺序，拖动排序）+ 选中块的编辑器（字幕、入出点、备注），或成片预览。
/// 块在整场里的位置去侦察页看（块头里有按钮直达）。
struct CutView: View {
    @Bindable var model: AppModel
    /// 块卡片：auto = 窗口够高（≥ 1000）才摆出来；on / off = 用户点过
    @AppStorage("cutCards") private var cardsPref = "auto"
    @State private var height: CGFloat = 1000

    var cardsShown: Bool { cardsPref == "auto" ? height >= 1000 : cardsPref == "on" }

    var body: some View {
        if let cut = model.cut, model.loaded != nil {
            VStack(spacing: 0) {
                if cardsShown { BlockCards(model: model, cut: cut) }
                HStack(alignment: .top, spacing: 10) {
                    EpisodeBar(model: model, cut: cut)
                    // 卡片收起时：没放进成片的块在这里，点一下放回去
                    if !cardsShown {
                        ForEach(cut.segments.filter { !$0.enabled }) { seg in
                            Button { model.updateSegment(seg.id) { $0.enabled = true } } label: { Label(seg.id, systemImage: "plus") }
                                .buttonStyle(.quietCompact).fixedSize()
                                .help("放回成片：\(seg.title)")
                        }
                    }
                    Button { cardsPref = cardsShown ? "off" : "on" } label: {
                        Label("卡片", systemImage: cardsShown ? "chevron.up" : "chevron.down")
                    }
                    .buttonStyle(.quietCompact).fixedSize()
                    .help(cardsShown ? "收起块卡片，给编辑器多留空间" : "展开块卡片（拖动排序、勾选是否入片）")
                }
                .padding(.horizontal, 16).padding(.top, cardsShown ? 0 : 10).padding(.bottom, 8)
                Divider()
                if model.previewingCut {
                    CutPreviewPane(model: model, preview: model.cutPreview)
                } else {
                    SubtitleView(model: model)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .onAppear {
                if model.cutSelection == nil { model.cutSelection = cut.enabled.first?.id ?? cut.segments.first?.id }
                else { model.subs.open(model.cutSelection) }
            }
        } else {
            ContentUnavailableView("还没有块", systemImage: "scissors",
                                   description: Text("在侦察里框选一段，按 ⌘↩ 加入剪辑"))
        }
    }
}

// MARK: - 成片条：每块按紧缩后的长度占位，一眼看出整集节奏和离 11–24 分钟目标多远

struct EpisodeBar: View {
    @Bindable var model: AppModel
    let cut: Cut
    @State private var hover: String?
    /// 正在拖动排序的块和指针位置
    @State private var dragID: String?
    @State private var dragX: CGFloat?

    private let barH: CGFloat = 18
    private let target: (Seconds, Seconds) = (11 * 60, 24 * 60)

    var body: some View {
        let data = model.loaded?.data
        let parts = cut.enabled.map { seg in (seg, data.map { Speech.estimate(seg, stream: $0) } ?? Tighten.estimate(seg, transcript: [])) }
        let total = parts.reduce(0) { $0 + $1.1 }
        // 刻度至少到 24 分钟：短了看得出空着多少，长了看得出超出多少
        let scale = max(total, target.1) * 1.02
        Canvas { ctx, size in
            let w = size.width
            func x(_ t: Seconds) -> CGFloat { CGFloat(t / scale) * w }
            // 底：目标区间
            ctx.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: barH), cornerRadius: 4), with: .color(.primary.opacity(0.05)))
            var acc: Seconds = 0
            for (i, (seg, len)) in parts.enumerated() {
                let r = CGRect(x: x(acc) + 0.5, y: 0, width: max(1, x(acc + len) - x(acc) - 1), height: barH)
                let sel = seg.id == model.cutSelection
                var base = Color.accentColor.opacity(sel ? 0.9 : (hover == seg.id ? 0.45 : (i % 2 == 0 ? 0.3 : 0.22)))
                if dragX != nil, dragID == seg.id { base = Color.accentColor.opacity(0.12) }
                ctx.fill(Path(roundedRect: r, cornerRadius: 3), with: .color(base))
                // 标签：「A 3:12」放得下才画，放不下只画字母，再放不下不画
                for label in ["\(seg.id)  \(TimeFormat.hms(len))", seg.id] {
                    let t = ctx.resolve(Text(label).font(.system(size: 11, weight: sel ? .semibold : .regular).monospacedDigit())
                        .foregroundColor(sel ? .white : .primary))
                    let m = t.measure(in: CGSize(width: 1000, height: barH))
                    if m.width + 8 <= r.width {
                        ctx.draw(t, at: CGPoint(x: r.minX + 5, y: r.midY), anchor: .leading)
                        break
                    }
                }
                acc += len
            }
            // 目标刻度
            for (t, label) in [(target.0, "11 分"), (target.1, "24 分")] {
                let tx = x(t)
                ctx.fill(Path(CGRect(x: tx - 0.5, y: -2, width: 1, height: barH + 6)), with: .color(.green.opacity(0.8)))
                ctx.draw(ctx.resolve(Text(label).font(.system(size: 10)).foregroundColor(.secondary)),
                         at: CGPoint(x: tx + 3, y: barH + 3), anchor: .topLeading)
            }
            // 拖动排序：插入位置画一道竖线
            if let dx = dragX, let id = dragID {
                let ix = x(insertionTime(at: dx, moving: id, parts: parts, scale: scale, width: w))
                ctx.fill(Path(roundedRect: CGRect(x: ix - 1.5, y: -3, width: 3, height: barH + 6), cornerRadius: 1.5), with: .color(.accentColor))
            }
            // 结尾：总长
            let over = total > target.1 || total < target.0
            let end = x(total)
            ctx.draw(ctx.resolve(Text(TimeFormat.hms(total)).font(.system(size: 10).monospacedDigit())
                        .foregroundColor(over ? .orange : .secondary)),
                     at: CGPoint(x: min(end, w), y: barH + 3), anchor: .topTrailing)
        }
        .frame(height: barH + 16)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case .active(let p) = phase { hover = block(at: p.x, parts: parts, scale: scale) } else { hover = nil }
        }
        // 点 = 选中这一块；左右拖 = 调整成片顺序
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in
                if dragID == nil { dragID = block(at: v.startLocation.x, parts: parts, scale: scale) }
                if abs(v.translation.width) > 4, dragID != nil { dragX = v.location.x }
            }
            .onEnded { v in
                defer { dragID = nil; dragX = nil }
                guard let id = dragID else { return }
                if dragX == nil { model.cutSelection = id; return }
                model.moveSegment(id, before: insertionBefore(at: v.location.x, moving: id, parts: parts, scale: scale))
            })
        .contextMenu {
            if let id = hover, let seg = cut.segments.first(where: { $0.id == id }) {
                Text("\(seg.id) \(seg.title)")
                Button("在侦察里看") { model.showInScout(id) }
                Button("不放进成片") { model.updateSegment(id) { $0.enabled = false } }
                Divider()
                Button("删除这一块", role: .destructive) { model.removeSegment(id) }
            }
        }
        .help(hover.flatMap { id in parts.first { $0.0.id == id } }.map { "\($0.0.id) \($0.0.title) · 紧缩后 \(TimeFormat.hms($0.1))" }
              ?? "成片：每块按紧缩后的长度排开，点选中、左右拖排序、右键更多 · 绿线是 11 / 24 分钟目标")
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    @State private var width: CGFloat = 1

    /// 拖到 px 处松手，放在哪一块前面（nil = 最后）：按其余各块的中点判断
    private func insertionBefore(at px: CGFloat, moving id: String, parts: [(CutSegment, Seconds)], scale: Seconds) -> String? {
        let t = Double(px / max(1, width)) * scale
        var acc: Seconds = 0
        for (seg, len) in parts {
            defer { acc += len }
            if seg.id == id { continue }
            if t < acc + len / 2 { return seg.id }
        }
        return nil
    }

    /// 插入竖线的位置（成片时间）
    private func insertionTime(at px: CGFloat, moving id: String, parts: [(CutSegment, Seconds)], scale: Seconds, width w: CGFloat) -> Seconds {
        let before = insertionBefore(at: px * width / max(1, w), moving: id, parts: parts, scale: scale)
        var acc: Seconds = 0
        for (seg, len) in parts { if seg.id == before { return acc }; acc += len }
        return acc
    }

    private func block(at px: CGFloat, parts: [(CutSegment, Seconds)], scale: Seconds) -> String? {
        let t = Double(px / max(1, width)) * scale
        var acc: Seconds = 0
        for (seg, len) in parts { if t >= acc && t < acc + len { return seg.id }; acc += len }
        return nil
    }
}

// MARK: - 时长读数（工具栏）

struct CutLength: View {
    let total: Seconds
    /// 紧缩空档后的估算长度（长块方案按它判断是否在目标区间）
    var estimate: Seconds? = nil

    var body: some View {
        let shown = estimate ?? total
        let mins = shown / 60
        let ok = mins >= 11 && mins <= 24
        // 两行：上面是成片长度（紧缩后）和原长，下面一根细刻度：绿段是 11–24 分钟的目标区间，竖线是现在的位置。
        // 刻度画得很细、没有圆钮，免得被当成能拖的滑块
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(TimeFormat.hms(shown)).font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(ok ? Color.primary : Color.orange)
                    .contentTransition(.numericText(value: shown))
                if let e = estimate, abs(e - total) > 1 {
                    Text("原 \(TimeFormat.hms(total))").font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text("目标 11–24 分").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .fixedSize()
            Canvas { ctx, size in
                let w = size.width, h = size.height
                ctx.fill(Path(roundedRect: CGRect(x: 0, y: h / 2 - 1, width: w, height: 2), cornerRadius: 1), with: .color(.secondary.opacity(0.3)))
                ctx.fill(Path(roundedRect: CGRect(x: w * 11 / 30, y: h / 2 - 1.5, width: w * 13 / 30, height: 3), cornerRadius: 1.5), with: .color(.green.opacity(0.6)))
                let x = min(w - 1.5, max(0, w * mins / 30 - 0.75))
                ctx.fill(Path(CGRect(x: x, y: 0, width: 1.5, height: h)), with: .color(ok ? .primary : .orange))
            }
            .frame(width: 84, height: 6)
        }
        // 剪一刀、拖一下入出点，数字逐位滚到新值（不是硬跳），一眼看出变长还是变短
        .animation(.snappy(duration: 0.28), value: shown)
        .help(estimate == nil ? "成片长度 · 目标 11–24 分钟" : "原长 → 紧缩空档后的估算（阈值在块头「剪 N 处」里调）· 目标 11–24 分钟")
    }
}

// MARK: - 块卡片：成片顺序，一张卡一个块

struct BlockCards: View {
    @Bindable var model: AppModel
    let cut: Cut
    @State private var dropTarget: String?
    @State private var available: CGFloat = 1200

    /// 放得下就全部摆开（每张 124–220），放不下才横向滚动
    var cardWidth: CGFloat {
        let n = CGFloat(max(1, cut.segments.count))
        let w = (available - 32 - 12 * (n - 1) - 12 * n - 40) / n
        return min(184, max(124, w.rounded(.down)))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(cut.segments) { seg in
                        BlockCard(model: model, seg: seg, selected: seg.id == model.cutSelection,
                                  estimate: model.loaded.map { Speech.estimate(seg, stream: $0.data) },
                                  width: cardWidth)
                            .id(seg.id)
                            .overlay(alignment: .leading) {
                                if dropTarget == seg.id {
                                    Rectangle().fill(Color.accentColor).frame(width: 3).offset(x: -8)
                                }
                            }
                            .onTapGesture { model.cutSelection = seg.id }
                            .draggable(seg.id)
                            .dropDestination(for: String.self) { ids, _ in
                                guard let id = ids.first else { return false }
                                model.moveSegment(id, before: seg.id)
                                return true
                            } isTargeted: { on in dropTarget = on ? seg.id : (dropTarget == seg.id ? nil : dropTarget) }
                    }
                    // 拖到最后
                    Color.clear.frame(width: 40, height: 100)
                        .dropDestination(for: String.self) { ids, _ in
                            guard let id = ids.first else { return false }
                            model.moveSegment(id, before: nil)
                            return true
                        }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
            .onChange(of: model.cutSelection) { _, id in
                if let id { withAnimation { proxy.scrollTo(id) } }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
    }
}

struct BlockCard: View {
    @Bindable var model: AppModel
    let seg: CutSegment
    let selected: Bool
    let estimate: Seconds?
    var width: CGFloat = 196

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            FrameView(image: model.thumbs.frame(at: (seg.start + seg.end) / 2))
                .frame(width: width, height: width * 9 / 16)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(alignment: .topLeading) {
                    Toggle("", isOn: Binding(get: { seg.enabled }, set: { v in model.updateSegment(seg.id) { $0.enabled = v } }))
                        .toggleStyle(.checkbox).labelsHidden()
                        .padding(6)
                        .help(seg.enabled ? "放进成片" : "不放进成片")
                }
                .opacity(seg.enabled ? 1 : 0.4)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(seg.id).font(.caption.monospaced().weight(.semibold)).foregroundStyle(Color.accentColor)
                Text(TimeFormat.hms(seg.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if let e = estimate, abs(e - seg.duration) > 1 {
                    Text("→ \(TimeFormat.hms(e))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .fixedSize()
            Text(seg.title)
                .font(.caption)
                .foregroundStyle(seg.enabled ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: width, alignment: .leading)
        .padding(6)
        .background(selected ? Color.accentColor.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1.5))
        .contentShape(Rectangle())
        .contextMenu {
            Button("在侦察里看") { model.showInScout(seg.id) }
            Button("删除", role: .destructive) { model.removeSegment(seg.id) }
        }
    }
}

