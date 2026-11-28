import AppKit
import ClipCore
import SwiftUI

// 全 app 统一的输入框、按钮、时间调节。目标：安静、原生、不抢画面；不用系统默认的带框小按钮。

/// 安静按钮：平时只有文字/图标，悬停才出现浅底；`prominent` 用强调色（一页最多一个）
struct QuietButtonStyle: ButtonStyle {
    var prominent = false
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        QuietButtonBody(configuration: configuration, prominent: prominent, compact: compact)
    }

    private struct QuietButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        let compact: Bool
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .font(compact ? .callout : .body)
                .foregroundStyle(prominent ? Color.accentColor : Color.primary)
                .padding(.horizontal, compact ? 6 : 10)
                .padding(.vertical, compact ? 3 : 5)
                .background {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(prominent ? Color.accentColor.opacity(configuration.isPressed ? 0.24 : hover ? 0.16 : 0.10)
                                        : Color.primary.opacity(configuration.isPressed ? 0.12 : hover ? 0.07 : 0))
                }
                .opacity(enabled ? 1 : 0.4)
                .contentShape(RoundedRectangle(cornerRadius: 6))
                // 微交互：按下轻轻一沉（只缩放、不改透明度不加模糊），松手弹回；悬停的浅底立刻出现，不做渐变
                .scaleEffect(configuration.isPressed ? 0.95 : 1)
                .animation(.spring(response: 0.18, dampingFraction: 0.7), value: configuration.isPressed)
                .onHover { hover = $0 }
        }
    }
}

extension ButtonStyle where Self == QuietButtonStyle {
    static var quiet: QuietButtonStyle { QuietButtonStyle() }
    static var quietCompact: QuietButtonStyle { QuietButtonStyle(compact: true) }
    static var quietProminent: QuietButtonStyle { QuietButtonStyle(prominent: true) }
}

/// 输入框：浅底圆角，聚焦时强调色细边；可多行（自动换行，不横向滚动）
struct SoftField: View {
    let placeholder: String
    @Binding var text: String
    var font: Font = .body
    var focus: FocusState<Bool>.Binding? = nil
    var onSubmit: () -> Void = {}
    /// 平时看起来就是文字（标题这类），悬停或编辑时才露出输入框
    var quiet = false
    @FocusState private var ownFocus: Bool
    @State private var hover = false

    var body: some View {
        let focused = focus?.wrappedValue ?? ownFocus
        let fill = quiet ? (focused ? 0.03 : hover ? 0.05 : 0) : (focused ? 0.03 : 0.055)
        field
            .textFieldStyle(.plain)
            .font(font)
            .padding(.horizontal, quiet ? 6 : 10).padding(.vertical, quiet ? 4 : 7)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(fill)))
            .onHover { hover = $0 }
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(focused ? Color.accentColor.opacity(0.8) : Color.clear, lineWidth: 1.5))
            // 高度永远按内容来：多行就长高，绝不被压扁
            .fixedSize(horizontal: false, vertical: true)
            .onSubmit(onSubmit)
    }

    @ViewBuilder var field: some View {
        let tf = TextField(placeholder, text: $text, axis: .vertical)
        if let focus { tf.focused(focus) } else { tf.focused($ownFocus) }
    }
}

/// 时间调节：‹ 08:20.487 ›。在数字上左右拖动微调（每 4px 一步，⇧ 十倍），两侧箭头单步。
struct TimeStepper: View {
    let label: String
    let value: Seconds
    /// 单步（秒）：字幕用 0.05，块用 1
    let step: Seconds
    var millis = false
    /// 读数的写法（默认 时:分:秒）
    var format: ((Seconds) -> String)? = nil
    let nudge: (Seconds) -> Void
    @State private var dragged: CGFloat = 0
    @State private var hover = false

    private var reading: String {
        if let format { return format(value) }
        return millis ? TimeFormat.hms(value) + String(format: ".%03d", Int((value.truncatingRemainder(dividingBy: 1)) * 1000)) : TimeFormat.hms(value)
    }
    /// 鼠标在整个控件上：这时才露出 ‹ ›（位置一直留着，出现时不挤动别的东西）
    @State private var near = false

    var body: some View {
        HStack(spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary).padding(.trailing, 4)
            Text(reading)
                .font(.callout.monospacedDigit())
                .padding(.horizontal, 6).padding(.vertical, 3)
                // 读数，不像输入框：悬停才有底色（光标变成左右箭头，提示能拖）
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hover ? 0.08 : 0)))
                .onHover { h in hover = h; if h { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                    let fine = NSEvent.modifierFlags.contains(.shift) ? 10.0 : 1.0
                    let steps = Int(((g.translation.width - dragged) / 4).rounded(.towardZero))
                    if steps != 0 { nudge(Double(steps) * step * fine); dragged += CGFloat(steps) * 4 }
                }.onEnded { _ in dragged = 0 })
                .help("左右拖动微调（⇧ 十倍）")
            Button { nudge(-step) } label: { Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold)) }
                .buttonStyle(.quietCompact).opacity(near ? 1 : 0)
            Button { nudge(step) } label: { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)) }
                .buttonStyle(.quietCompact).opacity(near ? 1 : 0)
        }
        .fixedSize()
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { near = h } }
    }
}

/// 自动换行排列（放不下就折到下一行，不挤压任何一项）
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0, maxX: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += lineH + lineSpacing; lineH = 0 }
            x += s.width + spacing; lineH = max(lineH, s.height); maxX = max(maxX, x - spacing)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + lineH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX { x = bounds.minX; y += lineH + lineSpacing; lineH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; lineH = max(lineH, s.height)
        }
    }
}
