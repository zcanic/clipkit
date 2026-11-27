import Foundation

/// 紧缩切空档时「这里有人在说话」的依据。
///
/// 块有字幕文件（`subs/<块>.json`）时，在字幕文件覆盖的范围里用**这一块的字幕**（有文字的句子），
/// 而不是整场的原始台词：在空档里手加的一句、拖长的起止、删掉的「はい」，紧缩都跟着变。
/// 以前只看原始台词，手加在空档里的字幕会被紧缩连画面一起切掉（11-28 实测）。
/// 块后来拉长、超出字幕文件范围的部分，以及没有字幕文件的块，照旧用原始台词。
public enum Speech {
    /// 一块用来切空档的台词（只含这一块范围里的）。`doc` 给了就用它（app 里正在编辑的那份），否则读字幕文件。
    public static func cues(for seg: CutSegment, stream: StreamData, doc: SubtitleDoc? = nil) -> [Cue] {
        cues(for: seg, base: stream.transcript, doc: doc ?? DocCache.shared.doc(stream.dir, block: seg.id))
    }

    static func cues(for seg: CutSegment, base: [Cue], doc: SubtitleDoc?) -> [Cue] {
        let inSeg = { (c: Cue) in c.end > seg.start && c.start < seg.end }
        guard let doc, doc.blockID == seg.id else { return base.filter(inSeg) }
        let mine = spoken(doc)
        let lo = min(doc.blockStart, mine.first?.start ?? doc.blockStart)
        let hi = max(doc.blockEnd, mine.map(\.end).max() ?? doc.blockEnd)
        // 字幕文件覆盖的范围内只信字幕；范围外（块后来拉长的部分）还用原始台词
        // 横跨边界的原始台词只留在范围外的那部分
        let outside = base.filter(inSeg).flatMap { c -> [Cue] in
            var parts: [Cue] = []
            if c.start < lo { parts.append(Cue(start: c.start, end: min(c.end, lo), text: c.text)) }
            if c.end > hi { parts.append(Cue(start: max(c.start, hi), end: c.end, text: c.text)) }
            return parts
        }
        return (outside + mine.filter(inSeg)).sorted { $0.start < $1.start }
    }

    /// 整个割点表用的：每块按上面的规则，拼成一份（`Timeline.clips` 之类按块再筛）
    public static func transcript(cut: Cut, stream: StreamData) -> [Cue] {
        var out: [Cue] = []
        var seen = Set<String>()
        for seg in cut.segments where seen.insert(seg.id).inserted {
            out += cues(for: seg, stream: stream)
        }
        // 块之间重叠时同一句会出现两次，对切空档没有影响（只看哪里有人说话）
        return out.sorted { $0.start < $1.start }
    }

    public static func estimate(_ seg: CutSegment, stream: StreamData, doc: SubtitleDoc? = nil) -> Seconds {
        Tighten.estimate(seg, transcript: cues(for: seg, stream: stream, doc: doc))
    }

    public static func estimate(_ cut: Cut, stream: StreamData) -> Seconds {
        cut.enabled.reduce(0) { $0 + estimate($1, stream: stream) }
    }

    /// 有文字的句子（中文、日语校对、ASR 原文任一不空）
    static func spoken(_ doc: SubtitleDoc) -> [Cue] {
        doc.cues.compactMap { c in
            let text = [c.zh, c.ja, c.asr].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            guard let text, c.end > c.start else { return nil }
            return Cue(start: c.start, end: c.end, text: text)
        }.sorted { $0.start < $1.start }
    }
}

/// 字幕文件按修改时间缓存：界面每次重画都要算紧缩长度，不能每次都解析 JSON
final class DocCache: @unchecked Sendable {
    static let shared = DocCache()
    private let lock = NSLock()
    private var docs: [String: (Date?, SubtitleDoc?)] = [:]

    func doc(_ streamDir: URL, block: String) -> SubtitleDoc? {
        let url = SubtitleDoc.url(streamDir, block: block)
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        lock.lock()
        if let (m, d) = docs[url.path], m == mtime { lock.unlock(); return d }
        lock.unlock()
        let d = mtime == nil ? nil : SubtitleDoc.load(streamDir, block: block)
        lock.lock(); docs[url.path] = (mtime, d); lock.unlock()
        return d
    }
}
