import Foundation

/// 弹幕里的反应词。和 Python 版 scout.py 的正则保持一致。
public enum Reaction: String, CaseIterable, Sendable, Codable {
    case laugh = "笑", cute = "可爱", surprise = "惊"

    var pattern: String {
        switch self {
        case .laugh: return "草|ｗ|w{2,}|W{2,}|笑|lol|LOL|🤣|😂"
        case .cute: return "かわい|可愛|カワイイ|kawaii|cute|てぇてぇ|尊|💕|❤"
        case .surprise: return "[?？]{2,}|[!！][?？]|えっ|ええ|まじ|マジ|嘘|やば|！！"
        }
    }
}

/// 一分钟的各轨数值。
public struct Minute: Sendable, Codable, Equatable {
    public var index: Int
    public var chars: Int            // 台词密度：字数（去空白）
    public var chat: Int             // 弹幕条数
    public var greetings: Int        // 其中的寒暄（こんまほ / きちゃ / お疲れ…），不参与评分
    public var paid: Int             // SC / 会员
    public var reactions: [Reaction: Int]
    public var heat: Double          // 0–1，没有热度数据时为 0
    /// 这一分钟里最响的一下比常态高出多少 dB（尖叫、大笑、爆发）；没有响度缓存时为 0
    public var loud: Double = 0
    public var score: Double         // 综合分（z 分数加权）

    public var start: Seconds { Double(index) * 60 }
    public var reactionTotal: Int { reactions.values.reduce(0, +) }
}

/// 候选高光：相邻高分分钟合并成的时段。
public struct Peak: Sendable, Codable, Equatable {
    public var first: Int   // 起始分钟
    public var last: Int    // 结束分钟（含）
    public var score: Double

    public init(first: Int, last: Int, score: Double) { self.first = first; self.last = last; self.score = score }

    public var start: Seconds { Double(first) * 60 }
    public var end: Seconds { Double(last + 1) * 60 }
}

public struct Signals: Sendable {
    public let minutes: [Minute]
    public let hasChat: Bool
    public let hasHeat: Bool
    public let hasLoud: Bool

    public init(minutes: [Minute], hasChat: Bool, hasHeat: Bool, hasLoud: Bool = false) {
        self.minutes = minutes
        self.hasChat = hasChat
        self.hasHeat = hasHeat
        self.hasLoud = hasLoud
    }

    /// 寒暄：开场和结尾的弹幕峰值大多是打招呼，没有内容。
    static let greetingPattern = "こんまほ|こんばんは|こんにちは|^こん|きちゃ|ｷﾀ|キタ|来た|おつ|お疲れ|おやすみ|おはよう|初見|ただいま|わこつ|^hi$|^hello"

    /// 按分钟汇总。`discountGreetings` 为 false 时与 scout.py 的 build() 完全一致，方便两边结果对照。
    /// `loudness` 给了就加一轨「声」：每分钟最响一下高出常态多少，按 0.5 的权重计入综合分。
    public static func compute(_ s: StreamData, discountGreetings: Bool = true, loudness: Loudness? = nil) -> Signals {
        let n = max(1, Int((s.duration / 60).rounded(.up)))
        func bucket(_ t: Seconds) -> Int { min(max(0, Int(t / 60)), n - 1) }

        var chars = [Int](repeating: 0, count: n)
        for c in s.transcript {
            chars[bucket(c.start)] += c.text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
        }

        let regexes = Reaction.allCases.map { ($0, try! NSRegularExpression(pattern: $0.pattern)) }
        let greetRx = try! NSRegularExpression(pattern: greetingPattern, options: [.caseInsensitive, .anchorsMatchLines])
        var chat = [Int](repeating: 0, count: n), paid = chat, greet = chat
        var react = [[Reaction: Int]](repeating: [:], count: n)
        for m in s.chat {
            let i = bucket(m.time)
            chat[i] += 1
            if m.paid { paid[i] += 1 }
            let range = NSRange(m.text.startIndex..., in: m.text)
            var reacted = false
            for (r, rx) in regexes where rx.firstMatch(in: m.text, range: range) != nil {
                react[i][r, default: 0] += 1
                reacted = true
            }
            if !reacted, !m.paid, greetRx.firstMatch(in: m.text, range: range) != nil { greet[i] += 1 }
        }

        var heat = [Double](repeating: 0, count: n)
        let hm = s.info.heatmap ?? []
        if !hm.isEmpty {
            var acc = [[Double]](repeating: [], count: n)
            for h in hm { acc[bucket((h.start + h.end) / 2)].append(h.value) }
            for i in 0..<n {
                if let mx = acc[i].max() { heat[i] = mx } else if i > 0 { heat[i] = heat[i - 1] }  // 热度格比 1 分钟粗时沿用上一格
            }
        }

        let hasChat = chat.contains { $0 > 0 }, hasHeat = heat.contains { $0 > 0 }
        let effective = discountGreetings ? zip(chat, greet).map { $0 - $1 } : chat
        let zr = zscores(effective.map(Double.init))
        let zx = zscores(react.map { Double($0.values.reduce(0, +)) })
        let zh = zscores(heat)
        let loud = loudness?.peakExcess(minutes: n) ?? []
        let hasLoud = loud.contains { $0 > 0 }
        let zl = hasLoud ? zscores(loud) : []
        let minutes = (0..<n).map { i -> Minute in
            var score = 0.0
            if hasChat { score += 0.4 * zr[i] + 0.6 * zx[i] }
            if hasHeat { score += zh[i] }
            if hasLoud { score += 0.5 * zl[i] }
            var m = Minute(index: i, chars: chars[i], chat: chat[i], greetings: greet[i], paid: paid[i], reactions: react[i], heat: heat[i], score: score)
            if hasLoud { m.loud = loud[i] }
            return m
        }
        return Signals(minutes: minutes, hasChat: hasChat, hasHeat: hasHeat, hasLoud: hasLoud)
    }

    /// 取综合分最高的若干分钟（分数 > 0.5），间隔 ≤2 分钟的合并成一个时段，按时段内最高分排序。
    public func peaks(top: Int = 10) -> [Peak] {
        let ranked = minutes.sorted { $0.score > $1.score }
        let picked = ranked.prefix(top * 2).filter { $0.score > 0.5 }.map(\.index).sorted()
        var spans: [(Int, Int)] = []
        for i in picked {
            if let last = spans.last, i - last.1 <= 2 { spans[spans.count - 1].1 = i } else { spans.append((i, i)) }
        }
        return spans
            .map { a, b in Peak(first: a, last: b, score: (a...b).map { minutes[$0].score }.max() ?? 0) }
            .sorted { $0.score > $1.score }
            .prefix(top)
            .map { $0 }
    }

    /// 总体 z 分数（与 Python 一样用总体标准差）。
    static func zscores(_ v: [Double]) -> [Double] {
        guard !v.isEmpty else { return [] }
        let mu = v.reduce(0, +) / Double(v.count)
        let sd = (v.map { ($0 - mu) * ($0 - mu) }.reduce(0, +) / Double(v.count)).squareRoot()
        let d = sd == 0 ? 1 : sd
        return v.map { ($0 - mu) / d }
    }
}
