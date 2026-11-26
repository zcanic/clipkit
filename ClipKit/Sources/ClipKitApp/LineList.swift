import AppKit
import ClipCore
import ListViewKit
import Litext
import SwiftUI

/// 跟着播放头滚的长列表（台本、弹幕）：ListViewKit 的原生列表 + Litext 的 CoreText 文本。
/// 内容只在真的变了时才交给列表（diff 只重量变了的行）；播放头每动一下只改屏幕上那十几行的
/// 底色 / 透明度，不重建任何东西；跟随滚动用列表自己的弹簧，用户正在滚就不抢。
struct LineItem: Identifiable, Hashable {
    enum Badge: Hashable { case none, cut, overlap, fast(Int) }
    let id: String
    let time: Seconds
    let body: NSAttributedString
    var badge: Badge = .none
    /// 整行变淡 + 删除线（已剪掉的句子）
    var gone = false
    var tip: String? = nil
    /// 左边的细竖条（YouTube 自动字幕：琥珀色）
    var bar: NSColor? = nil
    /// 代替时间码的左栏文字（候选：「名次  时:分」）
    var lead: NSAttributedString? = nil
    /// 左栏下面的一道细条，0–1（搜索结果的相关度）
    var meter: Double? = nil
}

struct LineList: NSViewRepresentable {
    enum Follow { case middle, bottom }

    let items: [LineItem]
    /// 内容版本：变了才重新 apply（避免每次播放头移动都比一遍整个数组）
    let version: String
    var current: String?
    var selected: String?
    /// 时刻晚于它的行变淡（弹幕：还没到的）
    var dimAfter: Seconds?
    /// 跟着滚到哪一行
    var follow: String?
    var followAt: Follow = .middle
    var timeWidth: CGFloat = 52
    var onTap: (LineItem) -> Void = { _ in }
    /// 鼠标移进某一行（移出列表时为 nil）
    var onHover: ((LineItem?) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> FollowListView {
        let list = FollowListView()
        let c = context.coordinator
        c.list = list
        list.rows {
            ListRow(LineRowView.self)
                .estimatedHeight(28)
                .height { [weak c] item, ctx in LineRowView.height(for: item, width: ctx.width, timeWidth: c?.timeWidth ?? 52) }
                .configure { [weak c] row, item, _ in
                    guard let c else { return }
                    row.show(item, timeWidth: c.timeWidth)
                    row.onTap = { [weak c] in c?.onTap(item) }
                    row.onHover = { [weak c] inside in c?.onHover?(inside ? item : nil) }
                    c.style(row)
                }
        }
        return list
    }

    func updateNSView(_ list: FollowListView, context: Context) {
        let c = context.coordinator
        c.onTap = onTap
        c.onHover = onHover
        c.current = current; c.selected = selected; c.dimAfter = dimAfter
        if c.timeWidth != timeWidth { c.timeWidth = timeWidth; list.invalidateLayout() }
        let fresh = c.version != version
        if fresh {
            c.version = version
            list.apply(items)
        }
        for case let row as LineRowView in list.visibleRowViews { c.style(row) }
        // 换了内容又没有要跟随的行：回到顶上，别停在上一份内容的滚动位置
        if fresh, follow == nil, !items.isEmpty { list.follow(items[0].id, at: .top, animated: false) }
        // 跟随：目标变了（或内容刚换）才滚；用户手上正在滚就不抢
        if let f = follow, f != c.followed || fresh {
            c.followed = f
            if !list.isUserInteractingWithScroll {
                list.follow(f, at: followAt == .middle ? .middle : .bottom, animated: !fresh)
            }
        }
    }

    @MainActor final class Coordinator {
        weak var list: ListView<LineItem>?
        var version: String?
        var followed: String?
        var current: String?, selected: String?, dimAfter: Seconds?
        var timeWidth: CGFloat = 52
        var onTap: (LineItem) -> Void = { _ in }
        var onHover: ((LineItem?) -> Void)?

        func style(_ row: LineRowView) {
            guard let item = row.item else { return }
            row.apply(current: item.id == current, selected: item.id == selected,
                      future: dimAfter.map { item.time > $0 } ?? false)
        }
    }
}

/// 还没排版（第一次出现、尺寸为 0）时先记下要跟随的行，等有了尺寸再跳过去
final class FollowListView: ListView<LineItem> {
    private var pending: (String, ListRowPosition)?
    /// 停在最顶上：ListViewKit 是聊天列表的脾气，变矮时会把内容钉在底边（内容不满一屏时就跳到末尾）；
    /// 我们的列表从第一句读起，所以除非用户自己滚过，变尺寸后都回到顶上
    private var pinTop = false

    func follow(_ id: String, at position: ListRowPosition, animated: Bool) {
        if bounds.height < 1 || window == nil { pending = (id, position); return }
        pending = nil
        go(id, position, animated: animated)
        // 第一次跳是按估算行高算的；路过的行量完后再对一次，落点才准
        if !animated { DispatchQueue.main.async { [weak self] in self?.go(id, position, animated: false) } }
    }

    private func go(_ id: String, _ p: ListRowPosition, animated: Bool) {
        // 第一行放顶上 = 回到最顶（不依赖行高估算）
        if p == .top, content.first?.id == id { pinTop = true; setContentOffset(.zero, animated: animated); return }
        pinTop = false
        scrollToRow(with: id, at: p, animated: animated)
    }

    // 尺寸变了的那一趟排版在这里（不一定经过 NSView.layout）
    override func layoutContent() {
        super.layoutContent()
        if pinTop, contentOffset.y != 0 { setContentOffset(.zero, animated: false) }
    }

    // 用户自己滚了（滚轮 / 触控板 / 拖滚动条）就不再贴顶
    override func scrollWheel(with event: NSEvent) { pinTop = false; super.scrollWheel(with: event) }
    override func mouseDown(with event: NSEvent) { pinTop = false; super.mouseDown(with: event) }

    override func layout() {
        super.layout()
        if let (id, p) = pending, bounds.height >= 1, window != nil {
            pending = nil
            go(id, p, animated: false)
            DispatchQueue.main.async { [weak self] in self?.go(id, p, animated: false) }
        }
    }
}

/// 一行：左边时间码，右边正文（Litext 排版），最右一个小标记
final class LineRowView: ListRowView {
    static let inset = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
    static let gap: CGFloat = 8
    static let badgeW: CGFloat = 22

    private let time = TextLabelView()
    private let text = TextLabelView()
    private let badge = TextLabelView()
    private let bg = CALayer()
    private let barLayer = CALayer()
    private let meterTrack = CALayer()
    private let meterFill = CALayer()
    private(set) var item: LineItem?
    private var timeWidth: CGFloat = 52
    var onTap: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        bg.cornerRadius = 5
        layer?.addSublayer(bg)
        for l in [barLayer, meterTrack, meterFill] { layer?.addSublayer(l) }
        meterTrack.cornerRadius = 1.5; meterFill.cornerRadius = 1.5
        for v in [time, text, badge] { v.isSelectable = false; addSubview(v) }
    }

    @MainActor required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        item = nil
        onHover = { _ in }
        toolTip = nil
        text.attributedText = .init()
    }

    // 整行是一个点击目标：标签不吃鼠标
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) { onHover(false) }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }

    func show(_ item: LineItem, timeWidth: CGFloat) {
        self.item = item
        self.timeWidth = timeWidth
        time.attributedText = item.lead ?? NSAttributedString(string: TimeFormat.hms(item.time), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        barLayer.backgroundColor = item.bar?.cgColor
        barLayer.isHidden = item.bar == nil
        meterTrack.isHidden = item.meter == nil; meterFill.isHidden = item.meter == nil
        meterTrack.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.15).cgColor
        meterFill.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
        if item.gone {
            let m = NSMutableAttributedString(attributedString: item.body)
            m.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: m.length))
            text.attributedText = m
        } else {
            text.attributedText = item.body
        }
        badge.attributedText = Self.badgeText(item.badge)
        toolTip = item.tip
        needsLayout = true
    }

    func apply(current: Bool, selected: Bool, future: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        bg.backgroundColor = selected ? NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
            : current ? NSColor.systemRed.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
        CATransaction.commit()
        let a: CGFloat = (item?.gone ?? false) ? 0.4 : future ? 0.35 : 1
        if alphaValue != a { alphaValue = a }
        // 时间码：播放头处那一条标红（自定义左栏的不动）
        if let t = item?.time, item?.lead == nil {
            time.attributedText = NSAttributedString(string: TimeFormat.hms(t), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: current ? .medium : .regular),
                .foregroundColor: current ? NSColor.systemRed : NSColor.secondaryLabelColor,
            ])
        }
    }

    override func layout() {
        super.layout()
        let i = Self.inset
        bg.frame = bounds.insetBy(dx: 2, dy: 1)
        let tw = timeWidth
        let ts = time.sizeThatFits(CGSize(width: tw, height: .greatestFiniteMagnitude))
        let bodyX = i.left + tw + Self.gap
        let bodyW = max(10, bounds.width - bodyX - Self.badgeW - i.right)
        let bs = text.sizeThatFits(CGSize(width: bodyW, height: .greatestFiniteMagnitude))
        // 时间码和正文第一行大致对齐基线
        time.frame = CGRect(x: i.left, y: i.top + 2, width: tw, height: ts.height)
        text.frame = CGRect(x: bodyX, y: i.top, width: bodyW, height: bs.height)
        barLayer.frame = CGRect(x: bodyX - 6, y: i.top, width: 2, height: bs.height)
        let mw: CGFloat = 40
        meterTrack.frame = CGRect(x: i.left, y: time.frame.maxY + 4, width: mw, height: 3)
        meterFill.frame = CGRect(x: i.left, y: time.frame.maxY + 4, width: mw * CGFloat(min(1, max(0, item?.meter ?? 0))), height: 3)
        let gs = badge.sizeThatFits(CGSize(width: Self.badgeW, height: 40))
        badge.frame = CGRect(x: bounds.width - i.right - gs.width, y: i.top + 1, width: gs.width, height: gs.height)
    }

    private static let measurer = TextLabelView()

    static func height(for item: LineItem, width: CGFloat, timeWidth: CGFloat) -> CGFloat {
        let bodyW = max(10, width - inset.left - timeWidth - gap - badgeW - inset.right)
        measurer.attributedText = item.body
        let h = measurer.sizeThatFits(CGSize(width: bodyW, height: .greatestFiniteMagnitude)).height
        let left: CGFloat = item.meter != nil ? 24 : 16   // 左栏有相关度细条时至少这么高
        return ceil(max(h, left) + inset.top + inset.bottom)
    }

    static func badgeText(_ b: LineItem.Badge) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        switch b {
        case .none: return .init()
        case .cut: return NSAttributedString(string: "✂︎", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
        case .overlap: return NSAttributedString(string: "⚠︎", attributes: [.font: font, .foregroundColor: NSColor.systemRed])
        case .fast(let n): return NSAttributedString(string: "\(n)", attributes: [.font: font, .foregroundColor: NSColor.systemOrange])
        }
    }
}

// MARK: - 正文排版

enum LineText {
    static func para(_ spacing: CGFloat = 2) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = 1
        p.paragraphSpacing = spacing
        return p
    }

    /// 台本一句：日语（明朝）+ 有译文时下面一行中文（宋体）
    static func cue(_ c: SubCue) -> NSAttributedString {
        let m = NSMutableAttributedString()
        let ja = NSFont(name: Palette.mincho, size: 14) ?? .systemFont(ofSize: 14)
        let zh = NSFont(name: "Songti SC", size: 14) ?? .systemFont(ofSize: 14)
        m.append(NSAttributedString(string: c.japanese, attributes: [
            .font: ja, .foregroundColor: c.isTranslated ? NSColor.secondaryLabelColor : NSColor.labelColor, .paragraphStyle: para(3),
        ]))
        if c.isTranslated {
            // agent 草稿用草稿色，一眼看出哪些还没人确认
            m.append(NSAttributedString(string: "\n" + c.zh, attributes: [
                .font: zh, .foregroundColor: c.isDraft ? NSColor(Palette.draft) : NSColor.labelColor, .paragraphStyle: para(),
            ]))
        }
        return m
    }

    /// 侦察页一句台词：明朝体；YouTube 自动字幕用琥珀色
    static func transcript(_ text: String, youtube: Bool, size: CGFloat = 16) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont(name: Palette.mincho, size: size) ?? .systemFont(ofSize: size),
            .foregroundColor: youtube ? NSColor(Palette.youtubeText) : NSColor.labelColor, .paragraphStyle: para(),
        ])
    }

    /// 候选 / 搜索结果：一句「钩子」，次要色
    static func hook(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont(name: Palette.mincho, size: 13) ?? .systemFont(ofSize: 13),
            .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para(),
        ])
    }

    /// 粗筛候选：第一行「为什么」（小字），然后是钩子台词，最后是刷得最多的弹幕
    static func candidate(_ p: TriagePeak, hook: String) -> NSAttributedString {
        let m = NSMutableAttributedString()
        if !p.why.isEmpty {
            m.append(NSAttributedString(string: p.why.joined(separator: " · "), attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para(2),
            ]))
        }
        let line = hook.isEmpty ? (p.line ?? "") : hook
        if !line.isEmpty {
            m.append(NSAttributedString(string: (m.length > 0 ? "\n" : "") + line, attributes: [
                .font: NSFont(name: Palette.mincho, size: 13) ?? .systemFont(ofSize: 13),
                .foregroundColor: NSColor.labelColor, .paragraphStyle: para(2),
            ]))
        }
        if let c = p.chat, p.chatCount >= 2 {
            m.append(NSAttributedString(string: (m.length > 0 ? "\n" : "") + "弹幕「\(c)」×\(p.chatCount)", attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(Palette.chat), .paragraphStyle: para(),
            ]))
        }
        for c in p.comments.prefix(1) {
            m.append(NSAttributedString(string: "\n评论 " + c, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor, .paragraphStyle: para(),
            ]))
        }
        return m
    }

    /// 左栏：「名次  时:分」
    static func lead(rank: Int?, time: String) -> NSAttributedString {
        let m = NSMutableAttributedString()
        let mono = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        if let rank {
            m.append(NSAttributedString(string: "\(rank)  ", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor]))
        }
        m.append(NSAttributedString(string: time, attributes: [.font: mono, .foregroundColor: NSColor.labelColor]))
        return m
    }

    /// 一条弹幕：SC / 会员橙色，只有表情的更淡
    static func chat(_ m: ChatMessage) -> NSAttributedString {
        let d = LiveChat.display(m.text)
        let color: NSColor = m.paid ? .systemOrange : d.emojiOnly ? .tertiaryLabelColor : .secondaryLabelColor
        return NSAttributedString(string: d.text, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .regular)), .foregroundColor: color, .paragraphStyle: para(),
        ])
    }
}
