import ClipCore
import SwiftUI

/// 一行台词。来源不同用颜色区分：ASR 正常色；YouTube 自动字幕琥珀色 + 左侧细条。
struct TranscriptLine: View {
    let cue: Cue
    let origin: TranscriptSource
    var size: CGFloat = 18
    var dimmed = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(TimeFormat.hms(cue.start)).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                .frame(width: 56, alignment: .trailing)
            Text(cue.text)
                .font(.custom(Palette.mincho, size: size))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .padding(.leading, 8)
                .overlay(alignment: .leading) {
                    if origin == .youtube {
                        Rectangle().fill(Palette.youtube.opacity(dimmed ? 0.4 : 0.9)).frame(width: 2)
                    }
                }
        }
        .help(origin == .youtube ? "YouTube 自动字幕" : "ASR")
    }

    var color: Color {
        switch (origin, dimmed) {
        case (.youtube, false): return Palette.youtubeText
        case (.youtube, true): return Palette.youtubeText.opacity(0.45)
        case (_, true): return Color.primary.opacity(0.35)
        default: return Color.primary
        }
    }
}

/// 一条弹幕。只有频道表情的弹幕显示表情名（`:_ｗｗｗ:` → ｗｗｗ），颜色更淡。
struct ChatLine: View {
    let message: ChatMessage

    var body: some View {
        let d = LiveChat.display(message.text)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(TimeFormat.hms(message.time)).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
            Text(d.text)
                .font(.callout)
                .foregroundStyle(message.paid ? AnyShapeStyle(.orange) : (d.emojiOnly ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary)))
        }
    }
}
