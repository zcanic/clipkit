import Foundation

// 粗筛：只用文字（自动字幕 + 聊天回放 + 视频评论），不下载音视频，就能给一场直播排出候选高光和 11–24 分钟的候选段。
// 思路参考 highlight-clipper（hlclip.py）：30 秒一格、弹幕整体前移（打字延迟）、相对局部基线的稳健 z 分数、
// 字符 n-gram 的新颖度 / 惊奇度，以及用评论里的时间戳当弱标签检验分数靠不靠谱。

/// 一条信号轨。
public enum TriageFeature: String, CaseIterable, Sendable, Codable {
    case msgs, authors, react, repeats, novelty, surprisal, echo, readsChat, paid, speech, heat, loud, comments

    public var label: String {
        switch self {
        case .msgs: return "弹幕量"
        case .authors: return "发言人数"
        case .react: return "反应词"
        case .repeats: return "刷屏"
        case .novelty: return "弹幕突变"
        case .surprisal: return "弹幕罕见"
        case .echo: return "复读台词"
        case .readsChat: return "念弹幕"
        case .paid: return "SC"
        case .speech: return "语速"
        case .heat: return "热度"
        case .loud: return "音量"
        case .comments: return "评论点名"
        }
    }

    /// 弹幕 / 字幕 / 评论 / 其他
    public var channel: String {
        switch self {
        case .msgs, .authors, .react, .repeats, .novelty, .surprisal, .paid: return "chat"
        case .echo: return "chat+subs"
        case .speech, .readsChat: return "subs"
        case .comments: return "comments"
        case .heat, .loud: return "other"
        }
    }

    public var weight: Double {
        switch self {
        case .msgs: return 1.0
        case .authors: return 0.5
        case .react: return 1.0
        case .repeats: return 0.5
        case .novelty: return 0.5
        case .surprisal: return 0.25
        case .echo: return 0.5
        case .readsChat: return 0.25
        case .paid: return 0.3
        case .speech: return 0.25
        case .heat: return 0.75
        case .loud: return 0.5
        case .comments: return 0.35   // 加分项，不进平均（见 compute）
        }
    }
}

public struct TriageOptions: Sendable {
    /// 一格多少秒
    public var bin: Seconds = 30
    /// 弹幕整体往前挪多少秒（观众看到 → 打完字的延迟）；nil = 用「复读台词」自动估
    public var chatLag: Seconds?
    /// 稳健 z 分数的局部基线窗口（分钟）
    public var baselineMinutes: Double = 10
    public var topPeaks = 15
    public var clipCount = 3
    public var minClip: Seconds = 11 * 60
    public var maxClip: Seconds = 24 * 60
    /// 评论计不计入综合分（false 时评论只拿来检验）
    public var useComments = true
    public init() {}
}

public struct TriagePeak: Sendable, Codable, Equatable {
    public var time: Seconds
    public var start: Seconds
    public var end: Seconds
    public var score: Double
    /// 贡献最大的几条轨（权重 × z）
    public var why: [String]
    /// 这里刷得最多的一句弹幕（和条数）
    public var chat: String?
    public var chatCount: Int
    /// 这一刻的台词
    public var line: String?
    /// 点到这里的评论（赞数高的在前）
    public var comments: [String]
}

public struct TriageClip: Sendable, Codable, Equatable {
    public var start: Seconds
    public var end: Seconds
    /// 段内正分的平均（每分钟）
    public var density: Double
    public var peaks: Int
    /// 评论点到段内的次数
    public var commentHits: Int
    /// 起止点落在哪里（台词空档 / 章节 / 原样）
    public var startSnap: String
    public var endSnap: String
}

/// 拿评论时间戳当弱标签检验「不看评论」的分数。
public struct TriageEval: Sendable, Codable, Equatable {
    public var labels: Int
    public var labelSource: String
    /// 被标记的格子占比（随机命中的基准）
    public var positiveRate: Double
    /// 综合分（不含评论）的 AUC；0.5 = 和随机一样
    public var auc: Double?
    public var featureAUC: [String: Double]
    /// 前若干个峰里有多少被评论点到（±60 秒）
    public var peakPrecision: Double?
    /// 峰整体随机平移后的平均命中率
    public var peakPrecisionRandom: Double?
    /// 随机平移命中率 ≥ 实际的比例（越小越不是巧合）
    public var p: Double?
}

public struct TriageStats: Sendable, Codable, Equatable {
    public var duration: Seconds
    public var transcript: String
    public var chat: Int
    public var authors: Int
    public var chatPerMinuteMedian: Double
    public var chatPerMinuteP95: Double
    public var comments: Int
    public var commentStamps: Int
    public var groundedComments: Int
    public var chapters: Int
    /// 反应词的峰谷比：每分钟反应数 p95 / 中位数。越高越「有爆点」，可跨场比较
    public var spikiness: Double
}

public struct Triage: Sendable {
    public let options: TriageOptions
    public let lag: Seconds
    public let lagAuto: Bool
    public let available: [TriageFeature]
    public let raw: [TriageFeature: [Double]]
    public let z: [TriageFeature: [Double]]
    /// 综合分（平滑后）
    public let score: [Double]
    /// 不含评论的综合分（检验用）
    public let scoreBlind: [Double]
    /// 台词话题变化（前后 2 分钟的 TF-IDF 余弦距离）：高 = 候选切点
    public let boundary: [Double]
    public let peaks: [TriagePeak]
    public let clips: [TriageClip]
    public let eval: TriageEval?
    public let stats: TriageStats

    public var bins: Int { score.count }
    public func time(_ i: Int) -> Seconds { Double(i) * options.bin }
}

// MARK: - 计算

extension Triage {
    public static func compute(_ s: StreamData, loudness: Loudness? = nil, options o: TriageOptions = TriageOptions()) -> Triage {
        let bin = o.bin
        let n = max(1, Int((s.duration / bin).rounded(.up)))
        func idx(_ t: Seconds) -> Int { min(max(0, Int(t / bin)), n - 1) }

        // ---- 预处理弹幕
        let greetRx = try! NSRegularExpression(pattern: Signals.greetingPattern, options: [.caseInsensitive, .anchorsMatchLines])
        struct Msg { var t: Seconds; var norm: String; var codes: [UInt32]; var author: String?; var paid: Bool; var react: Bool; var greet: Bool; var text: String }
        var msgs: [Msg] = []
        msgs.reserveCapacity(s.chat.count)
        for m in s.chat where m.time >= 0 {
            let norm = TextNorm.normalize(m.text)
            let react = TextNorm.isReaction(norm)
            let greet = !react && greetRx.firstMatch(in: norm, range: NSRange(location: 0, length: (norm as NSString).length)) != nil
            msgs.append(Msg(t: m.time, norm: norm, codes: TextNorm.codes(norm), author: m.author, paid: m.paid, react: react, greet: greet, text: m.text))
        }
        let hasChat = msgs.contains { !$0.paid }

        // ---- 台词：每格文字、内容二元组
        let subs = s.transcript
        let subCodes = subs.map { TextNorm.contentBigrams(TextNorm.codes(TextNorm.normalize($0.text))) }

        // ---- 弹幕延迟：复读台词的比例在哪个延迟最高
        var lag = o.chatLag ?? 8
        var lagAuto = false
        if o.chatLag == nil, !subs.isEmpty, hasChat {
            if let est = estimateLag(msgs: msgs.map { ($0.t, TextNorm.contentBigrams($0.codes)) }, subs: subs, subCodes: subCodes) {
                lag = est; lagAuto = true
            }
        }
        func cbin(_ t: Seconds) -> Int { idx(max(0, t - lag)) }

        var raw: [TriageFeature: [Double]] = [:]
        var available: [TriageFeature] = []
        let nan = Double.nan

        // ---- 弹幕各轨
        var count = [Double](repeating: 0, count: n), react = count, paid = count
        var authorsSets = [Set<String>](repeating: [], count: n)
        var texts = [[String]](repeating: [], count: n)
        var codesByBin = [[[UInt32]]](repeating: [], count: n)
        var echoHit = [Double](repeating: 0, count: n), echoN = echoHit
        let echoIndex = SubIndex(subs: subs, bigrams: subCodes)
        for m in msgs {
            let b = cbin(m.t)
            if m.paid { paid[b] += 1 }
            if m.paid && m.norm.isEmpty { continue }
            if m.greet { continue }
            count[b] += 1
            if m.react { react[b] += 1 }
            if let a = m.author { authorsSets[b].insert(a) }
            texts[b].append(m.norm)
            codesByBin[b].append(m.codes)
            let cb = TextNorm.contentBigrams(m.codes)
            if !cb.isEmpty, !subs.isEmpty {
                echoN[b] += 1
                if echoIndex.echoes(cb, from: m.t - lag - 6, to: m.t - lag + 2) { echoHit[b] += 1 }
            }
        }
        if hasChat {
            raw[.msgs] = count.map { log1p($0) }
            let totalReact = react.reduce(0, +), total = max(1, count.reduce(0, +))
            let g = totalReact / total
            // 带先验平滑的比例：消息少的格子不会 1/1 = 100%
            raw[.react] = zip(react, count).map { ($0 + 5 * g) / ($1 + 5) }
            raw[.repeats] = texts.map { t in t.count < 3 ? nan : 1 - Double(Set(t).count) / Double(t.count) }
            raw[.novelty] = novelty(codesByBin, context: Int((5 * 60 / bin).rounded()))
            raw[.surprisal] = surprisal(codesByBin)
            available += [.msgs, .react, .repeats, .novelty, .surprisal]
            if msgs.contains(where: { $0.author != nil }) {
                raw[.authors] = authorsSets.map { log1p(Double($0.count)) }
                available.append(.authors)
            }
            if paid.contains(where: { $0 > 0 }) { raw[.paid] = paid; available.append(.paid) }
            if echoN.reduce(0, +) > 50 {
                let g = echoHit.reduce(0, +) / max(1, echoN.reduce(0, +))
                raw[.echo] = zip(echoHit, echoN).map { ($0 + 5 * g) / ($1 + 5) }
                available.append(.echo)
            }
        }

        // ---- 台词
        var chars = [Double](repeating: 0, count: n)
        var lineAt = [String?](repeating: nil, count: n)
        for c in subs {
            let b = idx(c.start)
            chars[b] += Double(c.text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count)
            if c.text.count > (lineAt[b]?.count ?? 0) { lineAt[b] = c.text }   // 一格里取最长的一句
        }
        if !subs.isEmpty {
            raw[.speech] = chars.map { $0 / bin }
            available.append(.speech)
        }
        // 念弹幕：这句台词的内容词在前 2–14 秒的弹幕里出现过（雑談里的问答、接梗）
        if !subs.isEmpty, hasChat {
            let content = msgs.filter { !$0.paid }.map { ($0.t, TextNorm.contentBigrams($0.codes)) }.filter { !$0.1.isEmpty }
            let chatIdx = SubIndex(times: content.map(\.0), bigrams: content.map(\.1))
            var hit = [Double](repeating: 0, count: n), tot = hit
            for (c, b) in zip(subs, subCodes) where b.count >= 2 {
                let i = idx(c.start)
                tot[i] += 1
                if chatIdx.echoes(b, from: c.start - 14, to: c.start - 2) { hit[i] += 1 }
            }
            if tot.reduce(0, +) > 50 {
                let g = hit.reduce(0, +) / tot.reduce(0, +)
                raw[.readsChat] = zip(hit, tot).map { ($0 + 5 * g) / ($1 + 5) }
                available.append(.readsChat)
            }
        }
        let boundary = subs.isEmpty ? [Double](repeating: 0, count: n) : topicShift(subs: subs, bigrams: subCodes, n: n, bin: bin)

        // ---- 热度 / 音量
        if let hm = s.info.heatmap, !hm.isEmpty {
            var heat = [Double](repeating: 0, count: n)
            for h in hm {
                for b in idx(h.start)...idx(max(h.start, h.end - 0.001)) { heat[b] = max(heat[b], h.value) }
            }
            raw[.heat] = heat; available.append(.heat)
        }
        if let l = loudness {
            let ex = l.excess()
            var loud = [Double](repeating: 0, count: n)
            for (i, e) in ex.enumerated() { loud[idx(Double(i))] = max(loud[idx(Double(i))], Double(e)) }
            if loud.contains(where: { $0 > 0 }) { raw[.loud] = loud; available.append(.loud) }
        }

        // ---- 评论：时间戳（赞数加权，目录型降权）+ 没写时间戳但说的话能对上某段台词 / 弹幕的
        var cmt = [Double](repeating: 0, count: n)
        var cmtRefs = [[(Int, String)]](repeating: [], count: n)  // (赞, 文字)
        var labelTimes: [(Seconds, Bool)] = []   // (时刻, 是不是目录型)
        var grounded = 0
        func deposit(_ t: Seconds, _ w: Double) {
            let c = idx(t)
            for d in -2...2 where c + d >= 0 && c + d < n { cmt[c + d] += w * exp(-0.5 * Double(d * d)) }
        }
        for c in s.comments {
            let w = (1 + log1p(Double(max(0, c.likes)))) * (c.isTOC ? 0.3 : 1) * (c.isReply ? 0.7 : 1)
            let short = String(c.text.replacingOccurrences(of: "\n", with: " ").prefix(60))
            for t in c.stamps {
                deposit(t, w)
                labelTimes.append((t, c.isTOC))
                if !c.isTOC { cmtRefs[idx(t)].append((c.likes, short)) }
            }
        }
        if !s.comments.isEmpty {
            let ground = Grounder(n: n, subs: subs, subBigrams: subCodes, bin: bin, chat: codesByBin)
            // 寒暄（お疲れ様 / おつかの / 配信ありがとう）不算：结尾的弹幕也全是这些，一对就对到片尾
            let farewell = try! NSRegularExpression(pattern: Signals.greetingPattern + "|お疲れ|おつか|乙|配信|マイクラ|ありがと|楽しかった|おやすみ|次回", options: [.caseInsensitive])
            let edge = Int(5 * 60 / bin)
            for c in s.comments where c.stamps.isEmpty && !c.isReply {
                let norm = TextNorm.normalize(c.text)
                let core = farewell.stringByReplacingMatches(in: norm, range: NSRange(location: 0, length: (norm as NSString).length), withTemplate: " ")
                guard let b = ground.locate(TextNorm.contentBigrams(TextNorm.codes(core))), b >= edge, b < n - edge else { continue }
                grounded += 1
                deposit(Double(b) * bin + bin / 2, 0.5 * (1 + log1p(Double(max(0, c.likes)))))
                cmtRefs[b].append((c.likes, "≈ " + String(c.text.replacingOccurrences(of: "\n", with: " ").prefix(58))))
            }
        }
        if cmt.contains(where: { $0 > 0 }) { raw[.comments] = cmt; available.append(.comments) }

        // ---- 稳健 z 分数 → 综合分
        let win = max(5, Int(o.baselineMinutes * 60 / bin))
        var z: [TriageFeature: [Double]] = [:]
        for f in available { z[f] = f == .comments ? cappedEvidence(raw[f]!) : robustZ(raw[f]!, window: win) }
        func combine(_ feats: [TriageFeature]) -> [Double] {
            let wsum = feats.map(\.weight).reduce(0, +)
            guard wsum > 0 else { return [Double](repeating: 0, count: n) }
            var tot = [Double](repeating: 0, count: n)
            for f in feats { for i in 0..<n { tot[i] += f.weight * z[f]![i] } }
            var sm = gaussSmooth(tot.map { $0 / wsum }, sigma: 1)
            if hasChat {
                // 冷场（几乎没弹幕）的格子不算高光
                let med = median(count)
                for i in 0..<n where count[i] < max(2, 0.1 * med) { sm[i] = min(sm[i], 0) }
            }
            return sm
        }
        let blindFeats = available.filter { $0 != .comments }
        let scoreBlind = combine(blindFeats)
        // 评论当加分，不进平均：小频道评论少，进了分母会把所有格子一起拉低
        var score = scoreBlind
        if o.useComments, let cz = z[.comments] {
            let bonus = gaussSmooth(cz.map { 0.35 * $0 }, sigma: 1)
            for i in 0..<n { score[i] += bonus[i] }
        }

        // ---- 峰
        let peakIdx = pickPeaks(score, threshold: 1.0, minSep: max(1, Int(90 / bin)), top: o.topPeaks)
        let peaks = peakIdx.map { i -> TriagePeak in
            var lo = i, hi = i
            while lo > 0, i - lo < 6, score[lo - 1] > 0.5 * score[i] { lo -= 1 }
            while hi < n - 1, hi - i < 6, score[hi + 1] > 0.5 * score[i] { hi += 1 }
            let contrib = available.map { ($0, $0.weight * z[$0]![i]) }.filter { $0.1 > 0.3 && z[$0.0]![i] > 1 }.sorted { $0.1 > $1.1 }
            let why = contrib.prefix(3).map { f, _ in describe(f, raw: raw[f]![i], z: z[f]![i], bin: bin) }
            // 刷得最多的一句：峰和后一格合并看
            var tally: [String: Int] = [:]
            for b in i...min(n - 1, i + 1) { for t in texts[b] where !t.isEmpty { tally[t, default: 0] += 1 } }
            // 有带内容（汉字 / 片假名）的句子刷了 2 次以上就优先给它，比满屏 www 更能说明这里发生了什么
            func better(_ a: (key: String, value: Int), _ b: (key: String, value: Int)) -> Bool { a.value < b.value || (a.value == b.value && a.key > b.key) }
            let contentful = tally.filter { $0.value >= 2 && !TextNorm.contentBigrams(TextNorm.codes($0.key)).isEmpty }
            let top = contentful.max(by: better) ?? tally.max(by: better)
            let refs = (max(0, i - 2)...min(n - 1, i + 2)).flatMap { cmtRefs[$0] }.sorted { $0.0 > $1.0 }.prefix(3).map { "\($0.1)（\($0.0)赞）" }
            let line = lineAt[i] ?? (i > 0 ? lineAt[i - 1] : nil)
            return TriagePeak(time: Double(i) * bin, start: Double(lo) * bin, end: Double(hi + 1) * bin,
                              score: score[i], why: why, chat: top.map { LiveChat.display($0.key).text }, chatCount: top?.value ?? 0,
                              line: line, comments: Array(refs))
        }

        // ---- 11–24 分钟候选段
        let gaps = silenceGaps(subs)
        let chapterTimes = s.chapters.map(\.start)
        let clips = pickClips(score: score, bin: bin, options: o, peaks: peakIdx, gaps: gaps, chapters: chapterTimes, boundary: boundary,
                              duration: s.duration, labels: labelTimes.map(\.0))

        // ---- 检验
        let eval = evaluate(scoreBlind: scoreBlind, z: z, features: blindFeats, labels: labelTimes, bin: bin, n: n, duration: s.duration)

        // ---- 概况
        let perMin = minuteCounts(count, bin: bin)
        let reactPerMin = minuteCounts(react, bin: bin)
        let allAuthors = Set(msgs.compactMap(\.author)).count
        let rmed = max(1, median(reactPerMin))
        let stats = TriageStats(duration: s.duration, transcript: s.transcriptSource.rawValue, chat: msgs.count, authors: allAuthors,
                                chatPerMinuteMedian: median(perMin), chatPerMinuteP95: percentile(perMin, 0.95),
                                comments: s.comments.count, commentStamps: labelTimes.count, groundedComments: grounded,
                                chapters: s.chapters.count, spikiness: percentile(reactPerMin, 0.95) / rmed)

        return Triage(options: o, lag: lag, lagAuto: lagAuto, available: available, raw: raw, z: z, score: score, scoreBlind: scoreBlind,
                      boundary: boundary, peaks: peaks, clips: clips, eval: eval, stats: stats)
    }

    static func describe(_ f: TriageFeature, raw r: Double, z: Double, bin: Seconds) -> String {
        let perMin = 60 / bin
        switch f {
        case .msgs: return "弹幕 \(Int((expm1(r) * perMin).rounded()))/分"
        case .authors: return "\(Int(expm1(r).rounded())) 人发言"
        case .react: return "反应词 \(Int((r * 100).rounded()))%"
        case .repeats: return "刷屏 \(Int((r * 100).rounded()))%"
        case .novelty: return "弹幕突变"
        case .surprisal: return "弹幕少见"
        case .echo: return "复读台词 \(Int((r * 100).rounded()))%"
        case .readsChat: return "念弹幕 \(Int((r * 100).rounded()))%"
        case .paid: return "SC \(Int(r))"
        case .speech: return "语速 \(String(format: "%.1f", r)) 字/秒"
        case .heat: return "热度 \(Int((r * 100).rounded()))%"
        case .loud: return "声 +\(Int(r)) dB"
        case .comments: return "评论点名"
        }
    }
}

// MARK: - 文本

enum TextNorm {
    static let repeatRx = try! NSRegularExpression(pattern: #"(.)\1{3,}"#)
    static let reactRx = try! NSRegularExpression(pattern: [
        #"草|w{2,}|^w$|[^a-z]w$|笑|lol|lmao|kusa|ワロ|わろ|🤣|😂"#,                       // 笑
        #"かわい|可愛|かわよ|カワイ|kawai|cute|てぇてぇ|てぇて|尊|すこ|💕|❤"#,               // 可爱
        #"^え[ぇえっ]*[?!]*$|えっ|え[?!]|まじ|マジ|やば|ヤバ|うそ|嘘|まって|待って|wtf|omg|[!?]{2,}|ファッ"#, // 惊
        #"ナイス|nice|うま[いすっ]|上手|すご|凄|gg|888|天才|clap|うおお|おおお|かっこ|かっけ"#,  // 称赞
    ].joined(separator: "|"))

    /// NFKC + 小写 + 4 个以上重复字压成 3 个（ｗｗｗｗｗ → www）
    static func normalize(_ s: String) -> String {
        var t = s.precomposedStringWithCompatibilityMapping.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        t = repeatRx.stringByReplacingMatches(in: t, range: NSRange(location: 0, length: (t as NSString).length), withTemplate: "$1$1$1")
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func isReaction(_ norm: String) -> Bool {
        reactRx.firstMatch(in: norm, range: NSRange(location: 0, length: (norm as NSString).length)) != nil
    }

    /// 字符编码序列；频道表情 `:_kusa:` 收成一个私用区字符，免得 n-gram 被表情名撑满
    static func codes(_ norm: String) -> [UInt32] {
        var out: [UInt32] = []
        out.reserveCapacity(norm.unicodeScalars.count)
        var i = norm.unicodeScalars.startIndex
        let us = norm.unicodeScalars
        while i < us.endIndex {
            let c = us[i]
            if c == ":", let close = us[us.index(after: i)...].firstIndex(of: ":"),
               us.distance(from: i, to: close) <= 40, !us[us.index(after: i)..<close].contains(where: { $0 == " " }), us.index(after: i) < close {
                var h: UInt32 = 2166136261
                for x in us[us.index(after: i)..<close] { h = (h ^ x.value) &* 16777619 }
                out.append(0xE000 + h % 6000)
                i = us.index(after: close)
                continue
            }
            if c != " " { out.append(c.value) }
            i = us.index(after: i)
        }
        return out
    }

    static func isContent(_ c: UInt32) -> Bool {
        (0x4E00...0x9FFF).contains(c) || (0x30A1...0x30FA).contains(c)   // 汉字、片假名
    }

    /// 至少有一个字是汉字 / 片假名的二元组：只靠平假名的组合（てる、ます）太常见，算不上「说了同样的话」
    static func contentBigrams(_ codes: [UInt32]) -> Set<UInt64> {
        guard codes.count >= 2 else { return [] }
        var out = Set<UInt64>()
        for i in 0..<(codes.count - 1) where isContent(codes[i]) || isContent(codes[i + 1]) {
            if codes[i] == 0x30FC && codes[i + 1] == 0x30FC { continue }
            out.insert(UInt64(codes[i]) << 21 | UInt64(codes[i + 1]))
        }
        return out
    }
}

/// 按开始时间排好的台词，用来查「某段时间里说过的内容二元组」。
struct SubIndex {
    let starts: [Seconds]
    let bigrams: [Set<UInt64>]
    init(subs: [Cue], bigrams: [Set<UInt64>]) { starts = subs.map(\.start); self.bigrams = bigrams }
    init(times: [Seconds], bigrams: [Set<UInt64>]) { starts = times; self.bigrams = bigrams }

    func lower(_ t: Seconds) -> Int {
        var lo = 0, hi = starts.count
        while lo < hi { let m = (lo + hi) / 2; if starts[m] < t { lo = m + 1 } else { hi = m } }
        return lo
    }

    /// 弹幕里有没有一个二元组在 [from, to) 的台词里出现过
    func echoes(_ msg: Set<UInt64>, from: Seconds, to: Seconds) -> Bool {
        var i = lower(from)
        while i < starts.count, starts[i] < to {
            if !bigrams[i].isDisjoint(with: msg) { return true }
            i += 1
        }
        return false
    }
}

// MARK: - 统计

extension Triage {
    /// 弹幕复读台词的比例对延迟作图，取最高点；比 2 分钟外（无关）的基线高不到 30% 就不信，退回 8 秒
    static func estimateLag(msgs: [(Seconds, Set<UInt64>)], subs: [Cue], subCodes: [Set<UInt64>]) -> Seconds? {
        let idx = SubIndex(subs: subs, bigrams: subCodes)
        let sample = msgs.filter { !$0.1.isEmpty }
        guard sample.count >= 200 else { return nil }
        let stride_ = max(1, sample.count / 20000)
        func rate(_ lag: Seconds) -> Double {
            var hit = 0, tot = 0
            for k in Swift.stride(from: 0, to: sample.count, by: stride_) {
                let (t, b) = sample[k]
                tot += 1
                if idx.echoes(b, from: t - lag - 4, to: t - lag) { hit += 1 }
            }
            return Double(hit) / Double(max(1, tot))
        }
        // 负延迟那边（弹幕在前、主播后说）是主播在念弹幕，不算。正向的「复读」是一个 4–24 秒的宽包，
        // 最高点很飘，取包的重心更稳；再夹到 4–20 秒
        let lags = Swift.stride(from: 0.0, through: 40, by: 2).map { $0 }
        let rates = lags.map(rate)
        let far = median(Array(rates[15...]))   // 30–40 秒：已经和当下无关
        let ex = zip(lags, rates).filter { $0.0 <= 28 }.map { ($0.0, max(0, $0.1 - far)) }
        let mass = ex.map(\.1).reduce(0, +)
        if ProcessInfo.processInfo.environment["CLIPKIT_DEBUG_LAG"] != nil {
            FileHandle.standardError.write(Data(("lag " + zip(lags, rates).map { String(format: "%.0f:%.3f", $0, $1) }.joined(separator: " ") + String(format: " far %.3f\n", far)).utf8))
        }
        guard mass > 0, (rates.prefix(15).max() ?? 0) > 1.3 * far else { return nil }
        let centroid = ex.map { $0.0 * $0.1 }.reduce(0, +) / mass
        return min(20, max(4, (centroid + 2).rounded()))
    }

    /// 当前格弹幕的字符二元组在「前 context 格」分布下的平均交叉熵（bits）。逐 token 平均，不受消息数影响
    static func novelty(_ codes: [[[UInt32]]], context: Int) -> [Double] {
        let n = codes.count
        var bg = [[UInt64: Int]](repeating: [:], count: n)
        for b in 0..<n {
            for c in codes[b] where c.count >= 2 { for i in 0..<(c.count - 1) { bg[b][UInt64(c[i]) << 21 | UInt64(c[i + 1]), default: 0] += 1 } }
        }
        var out = [Double](repeating: .nan, count: n)
        var ctx: [UInt64: Int] = [:]
        var ctxTot = 0
        for b in 0..<n {
            if b > 0 {
                for (k, v) in bg[b - 1] { ctx[k, default: 0] += v }
                ctxTot += bg[b - 1].values.reduce(0, +)
                if b - 1 - context >= 0 {
                    for (k, v) in bg[b - 1 - context] { ctx[k]! -= v; if ctx[k]! == 0 { ctx[k] = nil } }
                    ctxTot -= bg[b - 1 - context].values.reduce(0, +)
                }
            }
            let tok = bg[b].values.reduce(0, +)
            guard tok >= 10, ctxTot >= 30 else { continue }
            let unseen = bg[b].keys.filter { ctx[$0] == nil }.count
            let V = Double(ctx.count + unseen + 1), a = 0.5
            var h = 0.0
            for (k, c) in bg[b] { h += Double(c) * -log2((Double(ctx[k] ?? 0) + a) / (Double(ctxTot) + a * V)) }
            out[b] = h / Double(tok)
        }
        return out
    }

    /// 整场弹幕训练的字符 3-gram 模型（插值平滑），每格留一法打分（bits/字）：高 = 这里在说平时不说的话
    static func surprisal(_ codes: [[[UInt32]]]) -> [Double] {
        var lm = TrigramLM()
        for b in codes { for c in b { lm.add(c, 1) } }
        return codes.map { msgs in
            guard msgs.count >= 3 else { return .nan }
            for c in msgs { lm.add(c, -1) }
            defer { for c in msgs { lm.add(c, 1) } }
            return lm.bitsPerChar(msgs)
        }
    }

    /// 前后各 2 分钟台词的 TF-IDF（内容二元组）余弦距离
    static func topicShift(subs: [Cue], bigrams: [Set<UInt64>], n: Int, bin: Seconds) -> [Double] {
        var vecs = [[UInt64: Double]](repeating: [:], count: n)
        for (c, b) in zip(subs, bigrams) {
            let i = min(n - 1, max(0, Int(c.start / bin)))
            for k in b { vecs[i][k, default: 0] += 1 }
        }
        var df: [UInt64: Int] = [:]
        for v in vecs { for k in v.keys { df[k, default: 0] += 1 } }
        let idf = df.mapValues { log(Double(n + 1) / Double($0 + 1)) + 1 }
        let w = max(2, Int(120 / bin))
        var out = [Double](repeating: 0, count: n)
        for b in 1..<max(1, n) {
            var a: [UInt64: Double] = [:], p: [UInt64: Double] = [:]
            for j in b..<min(n, b + w) { for (k, c) in vecs[j] { a[k, default: 0] += c * idf[k]! } }
            for j in max(0, b - w)..<b { for (k, c) in vecs[j] { p[k, default: 0] += c * idf[k]! } }
            guard !a.isEmpty, !p.isEmpty else { continue }
            let dot = a.reduce(0.0) { $0 + $1.value * (p[$1.key] ?? 0) }
            let na = a.values.reduce(0) { $0 + $1 * $1 }.squareRoot(), np = p.values.reduce(0) { $0 + $1 * $1 }.squareRoot()
            out[b] = 1 - dot / (na * np + 1e-9)
        }
        return out
    }

    /// 相对局部基线的稳健 z：(x − 滚动中位数) / (1.4826 × 滚动 MAD)。
    /// 开场和后半段的弹幕量差很多，用全场均值会把整段开场判成高光。缺值（nan）给 0。
    static func robustZ(_ x: [Double], window: Int) -> [Double] {
        let valid = x.filter { !$0.isNaN }
        guard !valid.isEmpty else { return [Double](repeating: 0, count: x.count) }
        let gmed = median(valid)
        let xs = x.map { $0.isNaN ? gmed : $0 }
        let gmad = median(xs.map { abs($0 - gmed) })
        let mean = xs.reduce(0, +) / Double(xs.count)
        let sd = (xs.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(xs.count)).squareRoot()
        let half = window / 2
        return xs.indices.map { i in
            if x[i].isNaN { return 0 }
            let w = Array(xs[max(0, i - half)..<min(xs.count, i + half + 1)])
            let med = median(w)
            let mad = median(w.map { abs($0 - med) })
            var scale = 1.4826 * max(mad, 0.25 * gmad)
            if scale < 1e-9 { scale = sd > 1e-9 ? sd : 1 }
            return min(6, max(-3, (xs[i] - med) / scale))
        }
    }

    /// 稀疏轨（评论）：大部分是 0，中位数 / MAD 没意义；也不能按最大值放大（只有一条弱评论时会压过弹幕）。
    /// 直接用证据量：一条 0 赞的时间戳评论 ≈ 1，赞多的 ≈ 1 + ln(1+赞)，几条叠加，封顶 4
    static func cappedEvidence(_ x: [Double]) -> [Double] { x.map { min(4, $0) } }

    static func gaussSmooth(_ x: [Double], sigma: Double) -> [Double] {
        guard sigma > 0, x.count > 1 else { return x }
        let r = Int(3 * sigma) + 1
        let k = (-r...r).map { exp(-0.5 * pow(Double($0) / sigma, 2)) }
        return x.indices.map { i in
            var s = 0.0, w = 0.0
            for (j, kv) in zip(-r...r, k) { let p = min(max(0, i + j), x.count - 1); s += x[p] * kv; w += kv }
            return s / w
        }
    }

    static func pickPeaks(_ s: [Double], threshold: Double, minSep: Int, top: Int) -> [Int] {
        let cand = s.indices.filter { i in
            s[i] > threshold && (i == 0 || s[i] >= s[i - 1]) && (i == s.count - 1 || s[i] >= s[i + 1])
        }.sorted { s[$0] > s[$1] }
        var out: [Int] = []
        for i in cand where !out.contains(where: { abs($0 - i) < minSep }) {
            out.append(i)
            if out.count == top { break }
        }
        return out
    }

    /// 台词之间的空档（中点, 长度），≥1.2 秒
    static func silenceGaps(_ subs: [Cue]) -> [(Seconds, Seconds)] {
        guard subs.count > 1 else { return [] }
        var out: [(Seconds, Seconds)] = []
        var end = subs[0].end
        for c in subs.dropFirst() {
            if c.start - end >= 1.2 { out.append(((c.start + end) / 2, c.start - end)) }
            end = max(end, c.end)
        }
        return out
    }

    /// 枚举 11–24 分钟的窗口，价值 = 段内正分总量 / √分钟数（偏好密的，但不至于只挑最短的）；
    /// 贪心挑互不重叠的几段，起止点就近吸到章节或台词空档上
    static func pickClips(score: [Double], bin: Seconds, options o: TriageOptions, peaks: [Int], gaps: [(Seconds, Seconds)],
                          chapters: [Seconds], boundary: [Double], duration: Seconds, labels: [Seconds]) -> [TriageClip] {
        let n = score.count
        let minL = Int(o.minClip / bin), maxL = Int(o.maxClip / bin)
        guard n >= minL, minL > 0 else { return [] }
        var prefix = [0.0]
        for v in score { prefix.append(prefix.last! + max(0, v)) }
        var cands: [(Int, Int, Double)] = []
        for a in 0..<n {
            var best: (Int, Double)? = nil
            for L in Swift.stride(from: minL, through: min(maxL, n - a), by: 2) {
                let mass = prefix[a + L] - prefix[a]
                let v = mass / (Double(L) * bin / 60).squareRoot()
                if best == nil || v > best!.1 { best = (L, v) }
            }
            if let b = best { cands.append((a, a + b.0, b.1)) }
        }
        cands.sort { $0.2 > $1.2 }
        var picked: [(Int, Int, Double)] = []
        for c in cands where c.2 > 0 && !picked.contains(where: { $0.0 < c.1 && c.0 < $0.1 }) {
            picked.append(c)
            if picked.count == o.clipCount { break }
        }
        func snap(_ t: Seconds) -> (Seconds, String) {
            if let ch = chapters.filter({ abs($0 - t) <= 90 }).min(by: { abs($0 - t) < abs($1 - t) }) { return (ch, "章节") }
            let near = gaps.filter { abs($0.0 - t) <= 45 }
            if let g = near.max(by: { $0.1 - abs($0.0 - t) / 30 < $1.1 - abs($1.0 - t) / 30 }) {
                return (g.0, String(format: "空档 %.1f 秒", g.1))
            }
            // 自动字幕首尾相接、没有空档时：吸到附近话题变化最大的格子
            let c = Int(t / bin), r = Int(60 / bin)
            let range = max(0, c - r)...min(boundary.count - 1, c + r)
            if let b = range.max(by: { boundary[$0] < boundary[$1] }), boundary[b] > 0.5 {
                return (Double(b) * bin, String(format: "话题切换 %.2f", boundary[b]))
            }
            return (t, "原样")
        }
        return picked.sorted { $0.0 < $1.0 }.map { a, b, _ in
            let (s, ss) = snap(Double(a) * bin), (e, es) = snap(min(duration, Double(b) * bin))
            let mins = Double(b - a) * bin / 60
            return TriageClip(start: s, end: e, density: (prefix[b] - prefix[a]) / mins,
                              peaks: peaks.filter { $0 >= a && $0 < b }.count,
                              commentHits: labels.filter { $0 >= s && $0 < e }.count, startSnap: ss, endSnap: es)
        }
    }

    static func evaluate(scoreBlind: [Double], z: [TriageFeature: [Double]], features: [TriageFeature],
                         labels: [(Seconds, Bool)], bin: Seconds, n: Int, duration: Seconds) -> TriageEval? {
        let reaction = labels.filter { !$0.1 }.map(\.0)
        let src = reaction.count >= 5 ? "reaction" : "all"
        let T = reaction.count >= 5 ? reaction : labels.map(\.0)
        guard T.count >= 5 else { return nil }
        let tol = 60.0
        var y = [Bool](repeating: false, count: n)
        for t in T { for i in 0..<n where abs((Double(i) + 0.5) * bin - t) <= tol { y[i] = true } }
        var fa: [String: Double] = [:]
        for f in features { if let a = auc(z[f]!, y) { fa[f.rawValue] = (a * 1000).rounded() / 1000 } }
        let pk = pickPeaks(scoreBlind, threshold: 1.0, minSep: max(1, Int(90 / bin)), top: 15).map { (Double($0) + 0.5) * bin }
        func hit(_ ps: [Seconds]) -> Double? {
            ps.isEmpty ? nil : Double(ps.filter { p in T.contains { abs($0 - p) <= tol } }.count) / Double(ps.count)
        }
        var pp: Double? = nil, rnd: Double? = nil, p: Double? = nil
        if let h = hit(pk), duration > 0 {
            // 峰整体循环平移 200 次当零分布
            let null = (1..<201).map { k in hit(pk.map { ($0 + duration * Double(k) / 201).truncatingRemainder(dividingBy: duration) })! }
            pp = h; rnd = null.reduce(0, +) / Double(null.count)
            p = Double(null.filter { $0 >= h }.count) / Double(null.count)
        }
        return TriageEval(labels: T.count, labelSource: src, positiveRate: Double(y.filter { $0 }.count) / Double(n),
                          auc: auc(scoreBlind, y).map { ($0 * 1000).rounded() / 1000 }, featureAUC: fa,
                          peakPrecision: pp, peakPrecisionRandom: rnd, p: p)
    }

    /// Mann–Whitney 形式的 AUC（并列取平均秩）
    static func auc(_ s: [Double], _ y: [Bool]) -> Double? {
        let pos = y.filter { $0 }.count, neg = y.count - pos
        guard pos >= 3, neg >= 3 else { return nil }
        let order = s.indices.sorted { s[$0] < s[$1] }
        var ranks = [Double](repeating: 0, count: s.count)
        var i = 0
        while i < order.count {
            var j = i
            while j + 1 < order.count, s[order[j + 1]] == s[order[i]] { j += 1 }
            let r = Double(i + j) / 2 + 1
            for k in i...j { ranks[order[k]] = r }
            i = j + 1
        }
        let rp = s.indices.filter { y[$0] }.map { ranks[$0] }.reduce(0, +)
        return (rp - Double(pos * (pos + 1)) / 2) / Double(pos * neg)
    }

    static func minuteCounts(_ x: [Double], bin: Seconds) -> [Double] {
        let per = max(1, Int(60 / bin))
        return Swift.stride(from: 0, to: x.count, by: per).map { x[$0..<min(x.count, $0 + per)].reduce(0, +) }
    }
}

func median(_ v: [Double]) -> Double {
    guard !v.isEmpty else { return 0 }
    let s = v.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

func percentile(_ v: [Double], _ q: Double) -> Double {
    guard !v.isEmpty else { return 0 }
    let s = v.sorted()
    return s[min(s.count - 1, Int((Double(s.count - 1) * q).rounded()))]
}

/// 字符 3-gram 语言模型，键是把 3 个码位拼进一个 UInt64（每个 21 位）。可以减去某些句子再打分（留一法）
struct TrigramLM {
    var c1: [UInt64: Int] = [:], c2: [UInt64: Int] = [:], c3: [UInt64: Int] = [:]
    var total = 0
    static let bos: UInt32 = 1, eos: UInt32 = 2

    mutating func add(_ s: [UInt32], _ sign: Int) {
        let seq = [Self.bos, Self.bos] + s + [Self.eos]
        for i in 0..<seq.count {
            c1[UInt64(seq[i]), default: 0] += sign
            if i >= 1 { c2[UInt64(seq[i - 1]) << 21 | UInt64(seq[i]), default: 0] += sign }
            if i >= 2 { c3[UInt64(seq[i - 2]) << 42 | UInt64(seq[i - 1]) << 21 | UInt64(seq[i]), default: 0] += sign }
        }
        total += sign * seq.count
    }

    func bitsPerChar(_ msgs: [[UInt32]]) -> Double {
        let V = Double(max(1, c1.count))
        var tot = 0.0, nch = 0
        for s in msgs {
            let seq = [Self.bos, Self.bos] + s + [Self.eos]
            for i in 2..<seq.count {
                let a = UInt64(seq[i - 2]), b = UInt64(seq[i - 1]), c = UInt64(seq[i])
                let ab = c2[a << 21 | b] ?? 0, bb = c1[b] ?? 0
                let p3 = ab > 0 ? Double(max(0, c3[a << 42 | b << 21 | c] ?? 0)) / Double(ab) : 0
                let p2 = bb > 0 ? Double(max(0, c2[b << 21 | c] ?? 0)) / Double(bb) : 0
                let p1 = (Double(max(0, c1[c] ?? 0)) + 1) / (Double(total) + V + 1)
                tot += -log2(max(1e-12, 0.6 * p3 + 0.3 * p2 + 0.1 * p1))
                nch += 1
            }
        }
        return nch > 0 ? tot / Double(nch) : .nan
    }
}

/// 没写时间戳的评论：用内容二元组的 IDF 加权覆盖率，找它说的话最像哪一格的台词 + 弹幕。
/// 只认「明显只像一处」的（最高覆盖 ≥ 0.5，且接近最高的格子不超过 3 个），宁缺毋滥。
struct Grounder {
    let sets: [Set<UInt64>]
    let idf: [UInt64: Double]

    init(n: Int, subs: [Cue], subBigrams: [Set<UInt64>], bin: Seconds, chat: [[[UInt32]]]) {
        var sets = [Set<UInt64>](repeating: [], count: n)
        for (c, b) in zip(subs, subBigrams) { sets[min(n - 1, max(0, Int(c.start / bin)))].formUnion(b) }
        for (i, msgs) in chat.enumerated() { for m in msgs { sets[i].formUnion(TextNorm.contentBigrams(m)) } }
        var df: [UInt64: Int] = [:]
        for s in sets { for k in s { df[k, default: 0] += 1 } }
        self.sets = sets
        self.idf = df.mapValues { log(Double(n + 1) / Double($0 + 1)) }
    }

    func locate(_ q: Set<UInt64>) -> Int? {
        let terms = q.compactMap { k in idf[k].map { (k, $0) } }.filter { $0.1 > 1.5 }
        guard terms.count >= 3 else { return nil }
        let total = terms.map(\.1).reduce(0, +)
        let cov = sets.map { s in terms.filter { s.contains($0.0) }.map(\.1).reduce(0, +) / total }
        guard let best = cov.indices.max(by: { cov[$0] < cov[$1] }), cov[best] >= 0.5 else { return nil }
        let close = cov.indices.filter { cov[$0] >= 0.8 * cov[best] && abs($0 - best) > 2 }
        return close.count <= 2 ? best : nil
    }
}
