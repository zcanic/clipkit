import Foundation

/// 混合检索：语义（嵌入）+ 词面（字符二元组覆盖率，台词和弹幕都算）。
///
/// 只靠嵌入不够：Apple 的模型对换说法的句子不敏感，ASR 还会听错（お馬さん→おおまさん）。
/// 弹幕是观众对画面的现场标注（「お馬さん落下死の危機！」），词面检索把它也纳入，正好补上。
public struct HybridSearch: Sendable {
    public struct Hit: Sendable, Codable, Equatable {
        public let minute: Int
        public let score: Double
        public let semantic: Double
        public let lexical: Double
    }

    let index: EmbeddingIndex?
    let speech: [String]
    let chat: [String]
    let speechChars: [Int]
    let idf: [String: Double]

    /// 语义分只用台词够多的分钟
    static let minSpeechChars = 40
    /// 弹幕在词面分里的权重
    static let chatWeight = 0.6

    public init(stream: StreamData, index: EmbeddingIndex?) {
        let n = max(1, Int((stream.duration / 60).rounded(.up)))
        var speech = [String](repeating: "", count: n), chat = speech
        for c in stream.transcript { speech[min(n - 1, max(0, Int(c.start / 60)))] += c.text }
        for m in stream.chat { chat[min(n - 1, max(0, Int(m.time / 60)))] += LiveChat.stripEmoji(m.text) + " " }
        self.index = index
        self.speech = speech
        self.chat = chat
        self.speechChars = speech.map { $0.filter { !$0.isWhitespace }.count }
        var df: [String: Int] = [:]
        for i in 0..<n { for g in Self.grams(speech[i] + chat[i]) { df[g, default: 0] += 1 } }
        self.idf = df.mapValues { log(Double(n + 1) / Double($0 + 1)) + 1 }
    }

    /// 字符二元组（去掉空白和标点）
    static func grams(_ s: String) -> Set<String> {
        let chars = Array(s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0) && !CharacterSet.symbols.contains($0) })
        guard chars.count >= 2 else { return [] }
        var out = Set<String>()
        for i in 0..<(chars.count - 1) { out.insert(String(String.UnicodeScalarView(chars[i...i + 1]))) }
        return out
    }

    public func search(_ q: String, k: Int = 8) -> [Hit] {
        let n = speech.count
        let qg = Self.grams(q)
        let qWeight = qg.reduce(0) { $0 + (idf[$1] ?? log(Double(n + 1)) + 1) }

        // 词面：查询二元组（按 idf 加权）在 ±1 分钟台词/弹幕里的覆盖率
        var lexical = [Double](repeating: 0, count: n)
        if qWeight > 0 {
            let sg = speech.map(Self.grams), cg = chat.map(Self.grams)
            for i in 0..<n {
                var s = 0.0
                for g in qg {
                    let w = idf[g] ?? 0
                    let inSpeech = (max(0, i - 1)...min(n - 1, i + 1)).contains { sg[$0].contains(g) }
                    let inChat = (max(0, i - 1)...min(n - 1, i + 1)).contains { cg[$0].contains(g) }
                    s += w * (inSpeech ? 1 : (inChat ? Self.chatWeight : 0))
                }
                lexical[i] = s / qWeight
            }
        }

        // 语义：台词够多的分钟，±1 分钟平滑
        var semantic = [Double](repeating: 0, count: n)
        if let idx = index, let qv = idx.query(q) {
            for i in 0..<n where speechChars[i] >= Self.minSpeechChars {
                if let w = idx.window(i - 1, i + 2) { semantic[i] = max(0, EmbeddingIndex.cos(qv, w)) }
            }
        }

        // 各自按最大值归一化后各占一半
        let lm = max(1e-9, lexical.max() ?? 0), sm = max(1e-9, semantic.max() ?? 0)
        let combined = (0..<n).map { 0.5 * lexical[$0] / lm + 0.5 * semantic[$0] / sm }
        var hits: [Hit] = []
        for i in combined.indices.sorted(by: { combined[$0] > combined[$1] }) where hits.count < k {
            if hits.allSatisfy({ abs($0.minute - i) > 3 }) {
                hits.append(Hit(minute: i, score: combined[i], semantic: semantic[i], lexical: lexical[i]))
            }
        }
        return hits
    }
}
