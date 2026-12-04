import Foundation

/// 一条可编辑的字幕。时间是整场时间（秒），时间戳只来自 ASR/对齐或人工微调，LLM 不碰。
public struct SubCue: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var start: Seconds
    public var end: Seconds
    /// ASR 原文（只读参考）
    public var asr: String
    /// 日语校对（为空 = 沿用 ASR）
    public var ja: String
    /// 中文定稿
    public var zh: String
    /// agent 写的草稿、人还没确认（true）。人在 app 里改过或回车确认就清掉。
    /// 存成可选：没有这个键的旧文件照常读，人写的句子不多存一个字段。
    public var draft: Bool?

    public init(id: UUID = UUID(), start: Seconds, end: Seconds, asr: String, ja: String = "", zh: String = "") {
        self.id = id; self.start = start; self.end = end; self.asr = asr; self.ja = ja; self.zh = zh
    }

    public var duration: Seconds { max(0, end - start) }
    /// 实际显示的日语：校对过用校对，否则用 ASR
    public var japanese: String { ja.isEmpty ? asr : ja }
    public var isProofread: Bool { !ja.isEmpty }
    public var isTranslated: Bool { !zh.trimmingCharacters(in: .whitespaces).isEmpty }
    public var isDraft: Bool { draft == true }
}

/// 一个割点块的字幕：`streams/<ID>/subs/<块>.json`
public struct SubtitleDoc: Codable, Sendable, Equatable {
    public var streamID: String
    public var blockID: String
    /// 生成初稿时块的起止（块被改过起止时用来提示）
    public var blockStart: Seconds
    public var blockEnd: Seconds
    public var cues: [SubCue]

    public init(streamID: String, blockID: String, blockStart: Seconds, blockEnd: Seconds, cues: [SubCue]) {
        self.streamID = streamID; self.blockID = blockID; self.blockStart = blockStart; self.blockEnd = blockEnd; self.cues = cues
    }

    /// 快捷键调起止时作用于哪一句：播放头所在的那句（有选中的优先）；播放头不在任何一句里时，
    /// 刚调过的那句（还选着就接着调）；再没有就播放头之后的下一句
    public func edgeTarget(at t: Seconds, selected: UUID?, last: UUID?) -> SubCue? {
        let here = cues.filter { $0.start <= t && t < $0.end }
        return here.first { $0.id == selected } ?? here.first
            ?? cues.first { $0.id == last && $0.id == selected }
            ?? cues.filter { $0.start >= t }.min { $0.start < $1.start }
    }

    // MARK: 初稿

    /// 从台词生成初稿：块内的 ASR 碎片按短间隔接成句子（≤24 字、间隔 <0.6 秒、遇句末标点断开）
    public static func draft(stream: StreamData, block: CutSegment) -> SubtitleDoc {
        draft(transcript: stream.transcript, streamID: stream.id, block: block)
    }

    static func draft(transcript: [Cue], streamID: String, block: CutSegment) -> SubtitleDoc {
        func last(_ cs: [SubCue]) -> SubCue? { cs.last }
        var cues: [SubCue] = []
        for c in transcript where c.start >= block.start && c.start < block.end {
            let end = min(c.end, block.end)
            // 接上：间隔很短；或者前后有一边只有一两个字（ASR 把「なん / て」「六 / 万だ」切开了），间隔再长一点也接
            let short = last(cues).map { $0.asr.count <= 3 } == true || c.text.count <= 3
            if var last = cues.last, c.start - last.end < (short ? 1.5 : 0.6), last.asr.count + c.text.count <= 24,
               !"。？！?!".contains(last.asr.last ?? " ") {
                last.asr += c.text
                last.end = max(last.end, end)
                cues[cues.count - 1] = last
            } else {
                cues.append(SubCue(start: c.start, end: max(end, c.start + 0.3), asr: c.text))
            }
        }
        var doc = SubtitleDoc(streamID: streamID, blockID: block.id, blockStart: block.start, blockEnd: block.end, cues: cues)
        doc.fixOverlaps()
        return doc
    }

    // MARK: 后来补的 ASR

    /// 初稿生成之后又跑了 ASR：ASR 覆盖的时段里，还没动过（没校对、没翻译）的句子换成按新台词重新生成的；
    /// 动过的句子原样保留，新句子不会盖到它们上面。某个时段里没动过的句子本来就是 ASR 的（文字能在 ASR 里找到），
    /// 就整段不碰——这样手调过的时间不会被冲掉。返回换掉了几句（0 = 没变）。
    @discardableResult
    public mutating func adoptASR(from stream: StreamData, block: CutSegment) -> Int {
        adoptASR(transcript: stream.transcript, asrCoverage: stream.asrCoverage, isASR: { stream.origin(of: $0) == .asr }, block: block)
    }

    @discardableResult
    mutating func adoptASR(transcript: [Cue], asrCoverage: [ClosedRange<Seconds>], isASR: (Cue) -> Bool, block: CutSegment) -> Int {
        func norm(_ s: String) -> String { s.filter { !$0.isWhitespace } }
        var replaced = 0
        for r in asrCoverage {
            let lo = max(r.lowerBound, block.start), hi = min(r.upperBound, block.end)
            guard hi > lo else { continue }
            let inRange = { (c: SubCue) in c.start >= lo && c.start < hi }
            // 可以换的：没人动过的，以及只有 agent 草稿的（机器译文跟着旧底稿作废，换完重翻；人改过 / 确认过的不碰）
            let untouched = cues.filter { inRange($0) && ((!$0.isProofread && !$0.isTranslated) || $0.isDraft) }
            guard !untouched.isEmpty else { continue }
            let asrText = norm(transcript.filter { $0.start >= lo && $0.start < hi && isASR($0) }.map(\.text).joined())
            // 没动过的句子文字都在 ASR 里 → 这段早就是 ASR 的，不碰
            guard untouched.contains(where: { !asrText.contains(norm($0.asr)) }) else { continue }
            let gone = Set(untouched.map(\.id))
            let kept = cues.filter { !gone.contains($0.id) }
            let fresh = Self.draft(transcript: transcript, streamID: streamID,
                                   block: CutSegment(id: blockID, start: lo, end: hi, title: "")).cues
                .filter { n in !kept.contains { $0.start < n.end && n.start < $0.end } }
            cues = kept + fresh
            replaced += untouched.count
        }
        if replaced > 0 { fixOverlaps() }
        return replaced
    }

    /// 相邻字幕不重叠：前一条的终点截到后一条的起点
    public mutating func fixOverlaps() {
        cues.sort { $0.start < $1.start }
        for i in cues.indices.dropLast() where cues[i].end > cues[i + 1].start {
            cues[i].end = max(cues[i].start + 0.05, cues[i + 1].start)
        }
    }

    // MARK: 编辑

    /// 在 t 处切开 `id` 这条：文字按时间比例切
    @discardableResult
    public mutating func split(_ id: UUID, at t: Seconds) -> UUID? {
        guard let i = cues.firstIndex(where: { $0.id == id }), t > cues[i].start + 0.1, t < cues[i].end - 0.1 else { return nil }
        let c = cues[i]
        let r = (t - c.start) / c.duration
        func cut(_ s: String) -> (String, String) {
            let k = Int((Double(s.count) * r).rounded())
            return (String(s.prefix(k)), String(s.dropFirst(k)))
        }
        let (a1, a2) = cut(c.asr), (j1, j2) = cut(c.ja), (z1, z2) = cut(c.zh)
        cues[i].end = t; cues[i].asr = a1; cues[i].ja = j1; cues[i].zh = z1
        let new = SubCue(start: t, end: c.end, asr: a2, ja: j2, zh: z2)
        cues.insert(new, at: i + 1)
        return new.id
    }

    /// 和下一条合并
    public mutating func mergeWithNext(_ id: UUID) {
        guard let i = cues.firstIndex(where: { $0.id == id }), i + 1 < cues.count else { return }
        let n = cues.remove(at: i + 1)
        cues[i].end = n.end
        cues[i].asr += n.asr
        if !cues[i].ja.isEmpty || !n.ja.isEmpty { cues[i].ja = cues[i].japanese + n.japanese }
        cues[i].zh += n.zh
    }

    /// 新建一条（默认 1.5 秒，不压到后一条）
    @discardableResult
    public mutating func insert(at t: Seconds, length: Seconds = 1.5) -> UUID {
        let next = cues.filter { $0.start > t }.map(\.start).min() ?? (t + length)
        let c = SubCue(start: t, end: min(t + length, max(t + 0.3, next)), asr: "")
        cues.append(c)
        cues.sort { $0.start < $1.start }
        return c.id
    }

    // MARK: 校验

    public struct Issue: Sendable, Equatable { public let fast: Bool; public let overlap: Bool; public let tooShort: Bool }

    /// 每秒字数（以中文定稿为准，没有就用日语）；>12 视为过快
    public static func cps(_ c: SubCue) -> Double {
        let text = c.isTranslated ? c.zh : c.japanese
        let n = text.filter { !$0.isWhitespace && !$0.isPunctuation }.count
        return c.duration > 0 ? Double(n) / c.duration : .infinity
    }

    public func issues() -> [UUID: Issue] {
        var out: [UUID: Issue] = [:]
        for (i, c) in cues.enumerated() {
            let overlap = i + 1 < cues.count && c.end > cues[i + 1].start + 0.001
            out[c.id] = Issue(fast: Self.cps(c) > 12, overlap: overlap, tooShort: c.duration < 0.3)
        }
        return out
    }

    public var progress: (proofread: Int, translated: Int, total: Int) {
        (cues.filter(\.isProofread).count, cues.filter(\.isTranslated).count, cues.count)
    }
    /// agent 草稿、等人看的句数
    /// 草稿标记还在、但中文被清空的句子（重组 / 扫描故意留空的语气词）不算待审，也不算定稿
    public var drafts: Int { cues.filter { $0.isDraft && ($0.isTranslated || $0.isProofread) }.count }

    // MARK: 存取

    public static func url(_ streamDir: URL, block: String) -> URL {
        streamDir.appendingPathComponent("subs/\(block).json")
    }

    public static func load(_ streamDir: URL, block: String) -> SubtitleDoc? {
        (try? Data(contentsOf: url(streamDir, block: block))).flatMap { try? JSONDecoder().decode(SubtitleDoc.self, from: $0) }
    }

    public func save(to streamDir: URL) throws {
        let u = Self.url(streamDir, block: blockID)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        // 原子写：app 每 2 秒读一次，agent 也可能同时在读，不能让人读到写了一半的文件
        try enc.encode(self).write(to: u, options: .atomic)
    }

    // MARK: 按编号批量写（命令行 / agent）

    public enum Field: String, Sendable, CaseIterable { case zh, ja }

    /// 按 1 起的编号（和 `clipkit subs show` 一致）写中文或日语校对，写进去的都标成草稿（等人确认）。
    /// 空的句子、自己以前写的草稿可以改；人写过或确认过的句子默认不碰，`overwrite` 才覆盖。
    public mutating func apply(_ lines: [(n: Int, text: String)], field: Field, overwrite: Bool = false)
        -> (changed: Int, kept: [Int], missing: [Int]) {
        var changed = 0, kept: [Int] = [], missing: [Int] = []
        for (n, text) in lines {
            guard n >= 1, n <= cues.count else { missing.append(n); continue }
            let t = text.trimmingCharacters(in: .whitespaces)
            let cur = field == .zh ? cues[n - 1].zh : cues[n - 1].ja
            if cur == t { continue }
            let human = !cur.trimmingCharacters(in: .whitespaces).isEmpty && !cues[n - 1].isDraft
            if human, !overwrite { kept.append(n); continue }
            if field == .zh { cues[n - 1].zh = t } else { cues[n - 1].ja = t }
            cues[n - 1].draft = true
            changed += 1
        }
        return (changed, kept, missing)
    }

    /// 「编号<TAB>文字」一行一句（编号前可带 #）；不是这个格式的行跳过
    public static func parseNumbered(_ text: String) -> [(n: Int, text: String)] {
        // 按 .newlines 拆：Swift 里 "\r\n" 是一个字符，按 "\n" 拆不开
        text.components(separatedBy: .newlines).compactMap { l in
            guard let tab = l.firstIndex(of: "\t"),
                  let n = Int(l[..<tab].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: .init(charactersIn: "#"))) else { return nil }
            return (n, String(l[l.index(after: tab)...]))
        }
    }

    // MARK: 导出

    /// zh：中文，没翻译的句子用日语顶上；zhOnly：只有翻译过的句子（中日两轨时的中文轨）；ja：日语；both：一句两行（中 / 日）
    public enum Language: String, Sendable, CaseIterable { case zh, zhOnly, ja, both }

    static func text(_ c: SubCue, _ lang: Language) -> String {
        switch lang {
        case .zh: return c.isTranslated ? c.zh : c.japanese
        case .zhOnly: return c.isTranslated ? c.zh : ""
        case .ja: return c.japanese
        case .both: return c.isTranslated ? "\(c.zh)\n\(c.japanese)" : c.japanese
        }
    }

    /// 块内 SRT：时间相对块起点
    public func srt(_ lang: Language, relativeTo origin: Seconds) -> String {
        SRT.render(cues.map { Cue(start: $0.start - origin, end: $0.end - origin, text: Self.text($0, lang)) })
    }

    /// 成片时间线上的 SRT（完整版）
    public static func timelineSRT(cut: Cut, stream: StreamData, lang: Language, fps: Int = 60) -> String {
        timelineSRT(clips: Timeline.clips(cut: cut, transcript: Speech.transcript(cut: cut, stream: stream), tighten: false, fps: fps), cut: cut, stream: stream, lang: lang)
    }

    /// 按时间线片段（完整版或紧缩版）平移字幕。没有字幕文件的块，用台词初稿顶上（只有日语）。
    public static func timelineSRT(clips: [TimelineClip], cut: Cut, stream: StreamData, lang: Language) -> String {
        SRT.render(timelineCues(clips: clips, cut: cut, stream: stream, lang: lang))
    }

    /// 成片时间线上的字幕（SRT 和成片预览共用）
    public static func timelineCues(clips: [TimelineClip], cut: Cut, stream: StreamData, lang: Language) -> [Cue] {
        var items: [(Cue, String)] = []
        for seg in cut.enabled {
            let doc = load(stream.dir, block: seg.id) ?? draft(stream: stream, block: seg)
            items += doc.cues.map { (Cue(start: $0.start, end: $0.end, text: ""), text($0, lang)) }.filter { !$0.1.isEmpty }
        }
        return ResolveExport.map(items, through: clips)
    }
}
