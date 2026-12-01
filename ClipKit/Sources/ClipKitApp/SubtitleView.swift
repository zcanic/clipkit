import AVKit
import ClipCore
import SwiftUI

struct SubtitleView: View {
    @Bindable var model: AppModel
    @State private var barH: CGFloat = 40
    @State private var editH: CGFloat = 150
    private let timelineH: CGFloat = 236

    /// 台本栏宽度：窗口越宽给得越多，但画面至少留一半
    func listWidth(_ total: CGFloat) -> CGFloat { min(560, max(340, total * 0.38)) }

    var body: some View {
        let e = model.subs!
        if e.doc != nil, let seg = e.block, seg.id == model.cutSelection {
            // 按窗口实际高度分配：块条、编辑条、时间轴各取自己的高度，剩下的全给画面 + 台本
            GeometryReader { outer in
                // 空间紧时先让时间轴（波形那一道）让出高度，最多让到 200；画面 + 台本至少留 200
                let rest = outer.size.height - barH - editH - 3
                let tlH = min(timelineH, max(200, rest - 200))
                let top = max(200, rest - tlH)
                VStack(spacing: 0) {
                    BlockHeader(model: model, seg: seg)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barH = $0 }
                    Divider()
                    HStack(spacing: 0) {
                        SubtitleViewer(model: model, editor: e)
                            .frame(width: outer.size.width - listWidth(outer.size.width), height: top)
                        Divider()
                        VStack(spacing: 0) {
                            CueList(editor: e)
                                .frame(height: (top * 0.55).rounded())
                            Divider()
                            ChatFeed(editor: e)
                        }
                        .frame(width: listWidth(outer.size.width) - 1, height: top)
                    }
                    .frame(height: top)
                    Divider()
                    CueEditBar(editor: e)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { editH = $0 }
                    Divider()
                    SubtitleTimeline(editor: e, thumbs: model.thumbs)
                        .frame(height: tlH)
                }
                .frame(width: outer.size.width, height: outer.size.height, alignment: .top)
            }
            .onAppear { if !model.loading { e.open(e.blockID ?? model.cutSelection ?? model.cut?.enabled.first?.id) } }
            .background(EdgeNudgeKeys(editor: e))
        } else {
            ContentUnavailableView("选一块", systemImage: "captions.bubble",
                                   description: Text(model.cut?.segments.isEmpty ?? true ? "先在侦察里框选一段，⌘↩ 加入" : "点上面的卡片"))
                .onAppear { if !model.loading { e.open(model.cutSelection ?? model.cut?.enabled.first?.id) } }
        }
    }
}

// MARK: - 画面 + 叠字 + 播放控制

struct SubtitleViewer: View {
    @Bindable var model: AppModel
    @Bindable var editor: SubtitleEditor

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                Color.black
                // 画面常驻：换块 / 换文件时不重建视图，新播放器出第一帧才换掉旧画面（不淡入、不黑一下）
                PlayerHost(player: editor.media?.hasVideo == true ? editor.player : nil)
                if editor.media?.hasVideo != true {
                    // 只有音频：画面用故事板跟随播放头
                    FrameView(image: model.thumbs.frame(at: editor.time, large: true))
                }
                if let c = editor.current {
                    VStack(spacing: 4) {
                        if c.isTranslated {
                            Text(c.zh).font(.custom("Songti SC", size: 22)).foregroundStyle(.white)
                        }
                        Text(c.japanese).font(.custom(Palette.mincho, size: c.isTranslated ? 16 : 20)).foregroundStyle(.white.opacity(c.isTranslated ? 0.85 : 1))
                    }
                    .shadow(color: .black, radius: 3)
                    .shadow(color: .black, radius: 1)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 18).padding(.horizontal, 24)
                }
                if !editor.skipCuts, editor.removal(at: editor.time) != nil {
                    Label("已剪掉", systemImage: "scissors").font(.caption.weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if let m = editor.message {
                    Text(m).font(.caption).foregroundStyle(.white).padding(8).frame(maxWidth: .infinity)
                        .background(.orange.opacity(0.9)).frame(maxHeight: .infinity, alignment: .top)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .layoutPriority(-1)
            .background(.black)

            HStack(spacing: 14) {
                Button { editor.togglePlay() } label: { Image(systemName: editor.playing ? "pause.fill" : "play.fill") }
                    .buttonStyle(.quietCompact)
                Text(TimeFormat.hms(editor.time) + String(format: ".%02d", Int((editor.time.truncatingRemainder(dividingBy: 1)) * 100)))
                    .font(.callout.monospacedDigit()).fixedSize()
                if let m = editor.media {
                    Text(m.hasVideo ? (m.url.isFileURL ? "本地视频" : "串流 360p") : "本地音频")
                        .font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                Spacer()
                SkipCutsButton(editor: editor)
                ShortcutHelp(editor: editor)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
    }
}

/// 常驻的画面：两层 AVPlayerLayer 双缓冲。换播放器时新层垫在旧层下面，等它 `isReadyForDisplay`（第一帧解出来）
/// 再把旧层拿掉，整个过程关掉隐式动画：没有黑帧、没有淡入淡出，也不重建 NSView。
struct PlayerHost: NSViewRepresentable {
    let player: AVPlayer?
    func makeNSView(context: Context) -> PlayerLayerView { let v = PlayerLayerView(); v.show(player); return v }
    func updateNSView(_ v: PlayerLayerView, context: Context) { v.show(player) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PlayerLayerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320, height: proposal.height ?? 180)
    }
}

final class PlayerLayerView: NSView {
    private var shown: AVPlayerLayer?
    private var incoming: AVPlayerLayer?
    private var ready: NSKeyValueObservation?
    private var generation = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        root.backgroundColor = NSColor.black.cgColor
        layer = root; wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    func show(_ p: AVPlayer?) {
        if p === (incoming ?? shown)?.player { return }
        ready = nil
        still { incoming?.removeFromSuperlayer() }
        incoming = nil
        guard let p else {
            still { shown?.removeFromSuperlayer() }
            shown = nil
            return
        }
        let l = AVPlayerLayer(player: p)
        l.videoGravity = .resizeAspect
        l.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "opacity": NSNull()]
        still { l.frame = bounds; layer?.insertSublayer(l, at: 0) }   // 垫在旧画面下面
        if shown == nil || l.isReadyForDisplay { promote(l); return }
        incoming = l
        generation += 1
        let g = generation
        ready = l.observe(\.isReadyForDisplay, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.promoteIfReady(g) }
        }
        // 素材打不开也别一直挂着旧画面
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.promoteIfReady(g, force: true)
        }
    }

    private func promoteIfReady(_ g: Int, force: Bool = false) {
        guard g == generation, let l = incoming, force || l.isReadyForDisplay else { return }
        promote(l)
    }

    private func promote(_ l: AVPlayerLayer) {
        ready = nil
        let old = shown
        still { old?.removeFromSuperlayer() }
        shown = l; incoming = nil
    }

    override func layout() {
        super.layout()
        still { for s in layer?.sublayers ?? [] { s.frame = bounds } }
    }

    private func still(_ body: () -> Void) {
        CATransaction.begin(); CATransaction.setDisableActions(true); body(); CATransaction.commit()
    }
}

/// 没有控制条的 AVPlayerView（播放控制在下面自己的条里）
struct BarePlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> FlexiblePlayerView {
        let v = FlexiblePlayerView(); v.controlsStyle = .none; v.player = player; return v
    }
    func updateNSView(_ v: FlexiblePlayerView, context: Context) { if v.player !== player { v.player = player } }
    /// 完全听外面给的尺寸（画面在里面按 16:9 留黑边）
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FlexiblePlayerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320, height: proposal.height ?? 180)
    }
}

/// AVPlayerView 默认把视频原始尺寸（1920×1080）当作内在尺寸，SwiftUI 会把它当最小尺寸撑大整页。
/// 这里取消内在尺寸。
final class FlexiblePlayerView: AVPlayerView {
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
}

// MARK: - 编辑条：时间 + 日语校对 + 中文（全宽），下面一行是这一刻的弹幕

struct CueEditBar: View {
    @Bindable var editor: SubtitleEditor
    @FocusState private var jaFocus: Bool
    @FocusState private var zhFocus: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        if let c = editor.selectedCue, let doc = editor.doc {
            let issue = doc.issues()[c.id]
            let index = (doc.cues.firstIndex { $0.id == c.id } ?? 0) + 1
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("#\(index)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            Text(String(format: "%.2f 秒", c.duration)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            Text(String(format: "%.1f 字/秒", min(99, SubtitleDoc.cps(c)))).font(.callout.monospacedDigit())
                                .foregroundStyle(issue?.fast == true ? .orange : .secondary)
                        }
                        .fixedSize()
                        VStack(alignment: .leading, spacing: 4) {
                            TimeStepper(label: "起", value: c.start, step: 0.05, millis: true) { d in editor.nudge(start: true, by: d) }
                            TimeStepper(label: "止", value: c.end, step: 0.05, millis: true) { d in editor.nudge(start: false, by: d) }
                        }
                        if issue?.overlap == true { Text("与下一条重叠").font(.caption).foregroundStyle(.red) }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("日语").font(.caption).foregroundStyle(.secondary)
                            if c.isProofread {
                                Text("原文：\(c.asr)").font(.caption).foregroundStyle(.tertiary).strikethrough(color: .red.opacity(0.6))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        SoftField(placeholder: c.asr, text: Binding(get: { c.ja }, set: { v in editor.updateCue(c.id, undoable: false) { $0.ja = v; $0.draft = nil } }),
                                  font: .custom(Palette.mincho, size: 16), focus: $jaFocus) { zhFocus = true }
                    }
                    .frame(maxWidth: .infinity)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(c.isDraft ? "中文 · 草稿，回车确认并下一条" : "中文 · 回车下一条").font(.caption)
                                .foregroundStyle(c.isDraft ? AnyShapeStyle(Palette.draft) : AnyShapeStyle(.secondary))
                        }
                        SoftField(placeholder: "", text: Binding(get: { c.zh }, set: { v in editor.updateCue(c.id, undoable: false) { $0.zh = v; $0.draft = nil } }),
                                  font: .custom("Songti SC", size: 16), focus: $zhFocus) { editor.advance(); zhFocus = true }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .onChange(of: editor.focusZH) { _, v in if v { zhFocus = true; editor.focusZH = false } }
        } else {
            Text("在右边台本或下面时间轴里选一条").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 80)
        }
    }

}

// MARK: - 台本：整块字幕，日语 + 中文，可搜；跟着当前条滚动

struct CueList: View {
    @Bindable var editor: SubtitleEditor
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocus: Bool
    @State private var cache = LineCache<CueKey>()

    struct CueKey: Equatable { let cues: [SubCue]; let query: String; let block: CutSegment? }

    var body: some View {
        let cues = editor.doc?.cues ?? []
        let q = query.trimmingCharacters(in: .whitespaces)
        // 只在台词、搜索词或块的剪切变了时重排；播放头移动只改高亮
        let items = cache.get(CueKey(cues: cues, query: q, block: editor.block)) {
            let shown = q.isEmpty ? cues : cues.filter { $0.japanese.contains(q) || $0.zh.contains(q) || $0.asr.contains(q) }
            let issues = editor.doc?.issues() ?? [:]
            return shown.map { c in
                let gone = editor.isCut(c), issue = issues[c.id]
                let badge: LineItem.Badge = gone ? .cut : issue?.overlap == true ? .overlap
                    : issue?.fast == true ? .fast(Int(min(99, SubtitleDoc.cps(c)).rounded())) : .none
                let tip = gone ? "这一句已剪掉，成片里没有" : issue?.overlap == true ? "与下一条重叠" : issue?.fast == true ? "每秒字数过多" : nil
                return LineItem(id: c.id.uuidString, time: c.start, body: LineText.cue(c), badge: badge, gone: gone, tip: tip)
            }
        }
        let cur = editor.current?.id.uuidString
        VStack(spacing: 0) {
            // 和下面「弹幕」一样的小标题；搜索平时收起，点放大镜或 ⌘F 展开
            HStack(spacing: 8) {
                if searching {
                    SoftField(placeholder: "找台词或译文", text: $query, font: .callout, focus: $searchFocus)
                        .onExitCommand { query = ""; searching = false }
                    Text("\(items.count) 条").font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                    Button { query = ""; searching = false } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.tertiary).help("收起搜索（Esc）")
                } else {
                    Text("台本").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(cues.count) 句").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    Button { searching = true; searchFocus = true } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.quietCompact).help("找台词或译文（⌘F）")
                        .keyboardShortcut("f", modifiers: .command)
                }
            }
            .padding(.horizontal, searching ? 10 : 14).padding(.vertical, searching ? 8 : 6)
            Divider()
            // 选中的优先跟随；播放 / 跳转时跟着播放头处那一条（不改变选中，编辑框不受影响）
            LineList(items: items, version: "\(cache.version)",
                     current: cur, selected: editor.selected?.uuidString,
                     follow: cache.follow(selected: editor.selected?.uuidString, current: cur),
                     timeWidth: 52) { item in
                if let id = UUID(uuidString: item.id), id != editor.selected { editor.choose(id) }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
        }
    }
}

/// 列表内容缓存：key 没变就复用上次排好的行（数组 == 先比缓冲区地址，没改过时是 O(1)）
@MainActor final class LineCache<Key: Equatable> {
    private var key: Key?
    private(set) var items: [LineItem] = []
    private(set) var version = 0
    private var lastSelected: String?, lastCurrent: String?, target: String?

    func get(_ k: Key, build: () -> [LineItem]) -> [LineItem] {
        if k != key { key = k; items = build(); version += 1 }
        return items
    }

    /// 跟随谁：哪个刚变就跟哪个（选中变了跟选中，播放头换句了跟播放头）
    func follow(selected: String?, current: String?) -> String? {
        if selected != lastSelected { lastSelected = selected; if selected != nil { target = selected } }
        if current != lastCurrent { lastCurrent = current; if current != nil { target = current } }
        return target
    }
}

struct CueRow: View {
    let cue: SubCue
    let issue: SubtitleDoc.Issue?
    let current: Bool
    var gone = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(TimeFormat.hms(cue.start)).font(.caption.monospacedDigit())
                .foregroundStyle(current ? Color.red : Color.secondary).fixedSize()
            VStack(alignment: .leading, spacing: 3) {
                Text(cue.japanese).font(.custom(Palette.mincho, size: 14))
                    .foregroundStyle(cue.isTranslated ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                if cue.isTranslated {
                    Text(cue.zh).font(.custom("Songti SC", size: 14))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if gone {
                Image(systemName: "scissors").font(.caption).foregroundStyle(.secondary).help("这一句已剪掉，成片里没有")
            } else if issue?.overlap == true {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help("与下一条重叠")
            } else if issue?.fast == true {
                Text(String(format: "%.0f", min(99, SubtitleDoc.cps(cue)))).font(.caption.monospacedDigit()).foregroundStyle(.orange)
                    .help("每秒字数过多").fixedSize()
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .opacity(gone ? 0.4 : 1)
        .strikethrough(gone)
        .background(current ? Color.red.opacity(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - 块头：标题、入出点、长度、备注、字幕进度

struct BlockHeader: View {
    @Bindable var model: AppModel
    let seg: CutSegment
    @State private var editingNote = false
    @State private var tuning = false

    var body: some View {
        let e = model.subs!
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 14) { titleRow(e); trims; lengths; trailing(e) }
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 14) { titleRow(e); trailing(e) }
                HStack(spacing: 14) { trims; lengths }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .popover(isPresented: $editingNote, arrowEdge: .bottom) { noteEditor }
    }

    @ViewBuilder func titleRow(_ e: SubtitleEditor) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Text(seg.id).font(.title3.monospaced().weight(.medium)).foregroundStyle(Color.accentColor).fixedSize()
            SoftField(placeholder: "标题", text: Binding(get: { seg.title }, set: { v in model.updateSegment(seg.id) { $0.title = v } }),
                      font: .title3.weight(.semibold), quiet: true)
                // 按文字宽度来（打字时跟着长），入出点、长度紧跟在标题后面
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder func trailing(_ e: SubtitleEditor) -> some View {
        Spacer(minLength: 0)
        HStack(spacing: 12) {
                if let p = e.doc?.progress {
                    HStack(spacing: 6) {
                        ProgressView(value: Double(p.translated), total: Double(max(1, p.total))).frame(width: 56)
                        Text("\(p.translated)/\(p.total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                        if let d = e.doc?.drafts, d > 0 {
                            Button { e.selectNextDraft() } label: {
                                Text("待审 \(d)").font(.caption.monospacedDigit()).foregroundStyle(Palette.draft)
                            }
                            .buttonStyle(.plain)
                            .help("agent 写的草稿还有 \(d) 句没确认：点一下跳到下一句。改过或在中文框回车就算确认")
                        }
                    }
                    .fixedSize()
                    .help("中文 \(p.translated)/\(p.total) · 日语校对 \(p.proofread)/\(p.total)")
                }
                AgentMenu(model: model, seg: seg)
                Menu {
                    Button("在侦察里看这一块") { model.showInScout(seg.id) }
                    Button("备注…") { editingNote = true }
                    Divider()
                    Button("转写这一块（只补没转过的）") { model.transcribeCut([seg.id]) }
                    Divider()
                    Button("导出这一块的 SRT（⌘S）") { e.exportBlock() }
                    Button("从台词重新生成初稿") { e.redraft() }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .fixedSize()
    }

    @ViewBuilder var trims: some View {
        TimeStepper(label: "入", value: seg.start, step: 1) { d in model.updateSegment(seg.id) { $0.start = min($0.end - 1, max(0, $0.start + d)) } }
        TimeStepper(label: "出", value: seg.end, step: 1) { d in model.updateSegment(seg.id) { $0.end = max($0.start + 1, $0.end + d) } }
    }

    @ViewBuilder var lengths: some View {
        if let s = model.loaded {
            let rs = model.subs?.removals.filter(\.removes) ?? []
            let manual = rs.filter { $0.kind == .manual }.count
            HStack(spacing: 8) {
                let est = Speech.estimate(seg, stream: s.data, doc: model.subs?.doc)
                Text("\(TimeFormat.hms(seg.duration)) → \(TimeFormat.hms(est))")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: est))
                    .animation(.snappy(duration: 0.28), value: est)
                Button { tuning = true } label: {
                    Text("剪 \(rs.count) 处" + (manual > 0 ? "（手动 \(manual)）" : "") + " · 空档≥\(Self.num(seg.tightening.minGap))秒")
                        .font(.caption).foregroundStyle(.tertiary)
                        .contentTransition(.numericText())
                }
                .buttonStyle(QuietButtonStyle(compact: true))
                .help("点开调自动切空档的阈值（连续几秒没台词算空档、两头留多少）")
                .popover(isPresented: $tuning, arrowEdge: .bottom) { gapTuner }
            }
            .fixedSize()
            .help("原长 → 紧缩后（≥\(Self.num(seg.tightening.minGap)) 秒的空档 + 手动剪掉的）。时间轴上斜纹就是要剪掉的地方")
        }
    }

    static func num(_ x: Double) -> String { x == x.rounded() ? String(Int(x)) : String(format: "%g", (x * 100).rounded() / 100) }

    /// 自动切空档的阈值：改了时间轴斜纹、试看跳过、长度估算、预览、导出都马上照新的算
    var gapTuner: some View {
        let t = seg.tightening
        func set(_ change: @escaping (inout Tightening) -> Void) {
            model.updateSegment(seg.id) { g in
                var v = g.tightening; change(&v); v = v.clamped()
                g.tighten = v == .standard ? nil : v
            }
        }
        return VStack(alignment: .leading, spacing: 10) {
            Text("自动切空档 · \(seg.id) 块").font(.callout.weight(.medium))
            VStack(alignment: .leading, spacing: 6) {
                TimeStepper(label: "连续没台词", value: t.minGap, step: 0.5, format: { "\(Self.num($0)) 秒" }) { d in set { $0.minGap += d } }
                TimeStepper(label: "两头各留", value: t.pad, step: 0.1, format: { "\(Self.num($0)) 秒" }) { d in set { $0.pad += d } }
            }
            Text("阈值越小剪得越碎、成片越紧；留得越多切口越自然。已经送进达芬奇的时间线要重送才会变。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("恢复默认（4 秒 / 0.5 秒）") { model.updateSegment(seg.id) { $0.tighten = nil } }
                    .buttonStyle(.quietCompact).disabled(seg.tighten == nil)
                Spacer(minLength: 0)
                Button("用到所有块") {
                    guard let ids = model.cut?.segments.map(\.id) else { return }
                    for id in ids where id != seg.id { model.updateSegment(id) { $0.tighten = seg.tighten } }
                }
                .buttonStyle(.quietCompact)
            }
        }
        .padding(12).frame(width: 300)
    }

    /// 备注里不带时刻的文字（带时刻的是标记，画在胶片条上的黄旗）。平时收起来，标题旁的图标 / 「…」里打开
    var noteEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("备注 · 只给自己看（字卡、处理想法），不进成片").font(.caption).foregroundStyle(.secondary)
            SoftField(placeholder: "",
                      text: Binding(get: { Tighten.splitNote(seg.note).free },
                                    set: { v in model.updateSegment(seg.id) { $0.note = Tighten.joinNote(free: v, marks: Tighten.splitNote($0.note).marks) } }),
                      font: .callout)
        }
        .padding(12).frame(width: 340)
    }
}

/// Ctrl − / =：播放头处那一句的起点 早 / 晚 50 ms；⇧ − / =：终点。播放头不在任何一句里时调下一句。
/// 用本地按键监听（菜单快捷键认不准 ⇧− / ⇧=）；在文字框里打字时 ⇧ 组合照常输入 _ +。
struct EdgeNudgeKeys: View {
    let editor: SubtitleEditor
    @State private var monitor: Any?

    var body: some View {
        Color.clear
            .onAppear {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak editor] ev in
                    // 剪辑页常驻后台：只在剪辑页显示时才接
                    guard let editor, editor.app?.workspace == .cut, ev.keyCode == 27 || ev.keyCode == 24 else { return ev }   // − / =
                    let mods = ev.modifierFlags.intersection([.control, .shift, .command, .option])
                    let d: Seconds = ev.keyCode == 27 ? -0.05 : 0.05
                    if mods == .control { editor.nudgeAtPlayhead(start: true, by: d); return nil }
                    if mods == .shift, !(NSApp.keyWindow?.firstResponder is NSText) { editor.nudgeAtPlayhead(start: false, by: d); return nil }
                    return ev
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
    }
}

/// 播放时跳不跳过剪掉的部分。Toggle 套 ButtonStyle 拿不到开关状态，开 / 关看起来一样（用户以为没反应），
/// 所以做成按钮：开着是蓝底「跳过剪掉的」，关着是普通的「剪掉的也播」。
struct SkipCutsButton: View {
    @Bindable var editor: SubtitleEditor
    var body: some View {
        let on = editor.skipCuts
        Button { editor.skipCuts.toggle() } label: {
            // 两种状态同一个图标、同样字数、固定行高：切换时条的高度和按钮宽度都不变
            Label {
                Text(on ? "跳过剪掉的" : "剪掉的也播").contentTransition(.identity)
            } icon: {
                Image(systemName: "scissors")
                    .symbolEffect(.bounce.down, options: .speed(1.6), value: on)
            }
            .frame(height: 18)
        }
        .buttonStyle(QuietButtonStyle(prominent: on, compact: true))
        .fixedSize()
        .help(on ? "现在：播放时跳过斜纹里的部分，看到的就是成片的样子。点一下改成连剪掉的一起播"
                 : "现在：剪掉的部分也播（画面左上角标「已剪掉」）。点一下改成跳过")
        .accessibilityLabel("跳过剪掉的部分")
        .accessibilityValue(on ? "开" : "关")
    }
}

/// 快捷键一览（不常驻屏幕，点 ? 才出来）
struct ShortcutHelp: View {
    @Bindable var editor: SubtitleEditor
    @State private var open = false
    private let rows: [(String, String)] = [
        ("回车（中文框）", "定稿并跳到下一条"), ("⌘↑ / ⌘↓", "上一条 / 下一条"), ("⌘J", "重播当前条"),
        ("空格", "播放 / 暂停（时间轴）"), ("← →", "±1 秒，⇧ ±5 秒"), ("Q W / E R", "起点 / 终点 ∓50 ms"), ("⌃− ⌃=  /  ⇧− ⇧=", "播放头处那句（没有就下一句）的起点 / 终点 ∓50 ms"),
        ("[ ]", "起点 / 终点设到播放头"), ("N  K  M  ⌫", "新建 / 切分 / 合并 / 删除"),
        ("X", "剪掉 / 恢复选中这一句"), ("F", "播放头处加标记 / 去掉附近的标记"), ("⇧ 拖（频谱/波形）", "剪掉一段"), ("点「剪 / 留」小签", "切换这一处"), ("⌘Z  ⌘S", "撤销 / 导出 SRT"),
    ]
    var body: some View {
        Button { open.toggle() } label: { Image(systemName: "keyboard") }
            .buttonStyle(.quietCompact).help("快捷键 · 播放设置")
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("选中一句就从那里播", isOn: $editor.autoPlay)
                    Divider()
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        ForEach(rows, id: \.0) { k, v in
                            GridRow { Text(k).font(.callout.monospaced()); Text(v).font(.callout).foregroundStyle(.secondary) }
                        }
                    }
                }
                .padding(14)
            }
    }
}


// MARK: - 弹幕流：这一块前后的弹幕，跟着播放头滚动（已经过去的正常显示，还没到的淡一些）

struct ChatFeed: View {
    @Bindable var editor: SubtitleEditor
    @Environment(AppModel.self) private var model
    @State private var messages: [ChatMessage] = []
    @State private var items: [LineItem] = []
    @State private var key = ""

    var body: some View {
        let now = lastIndex(atOrBefore: editor.time)
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("弹幕").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(messages.count) 条").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            LineList(items: items, version: key, current: now >= 0 ? items[now].id : nil,
                     dimAfter: editor.time, follow: items.isEmpty ? nil : items[max(0, now)].id, followAt: .bottom,
                     timeWidth: 50) { item in editor.seek(item.time) }
                .padding(.horizontal, 6).padding(.bottom, 6)
        }
        .task(id: editor.blockID) { reload() }
        .onChange(of: model.cut) { _, _ in reload() }
    }

    /// 块的范围（前后各放宽 10 秒）里的弹幕；只在换块或块范围变了时重算
    private func reload() {
        guard let b = editor.block, let chat = model.loaded?.data.chat else { messages = []; items = []; return }
        let k = "\(b.id)-\(b.start)-\(b.end)"
        guard k != key else { return }
        key = k
        messages = chat.filter { $0.time >= b.start - 10 && $0.time <= b.end + 10 && !$0.text.isEmpty }
        items = messages.enumerated().map { i, m in LineItem(id: "\(k)#\(i)", time: m.time, body: LineText.chat(m)) }
    }

    /// 二分：最后一条 time ≤ t 的下标（没有返回 -1）
    private func lastIndex(atOrBefore t: Seconds) -> Int {
        var lo = 0, hi = messages.count
        while lo < hi { let m = (lo + hi) / 2; if messages[m].time <= t { lo = m + 1 } else { hi = m } }
        return lo - 1
    }
}
