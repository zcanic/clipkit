import Foundation

/// 字幕跟着块走：字幕文件是按生成初稿时的块范围做的，之后块被挪了 / 拉长了，字幕不会自己跟上
/// （12-02：Potato Please 的 B 块从 4:52 挪到 0:26，字幕还是 4:52 那段，Alma 照样翻了）。
/// 每次打开一块（app、命令行）都对齐一次，是幂等的：对齐好的块什么也不变。
public extension SubtitleDoc {
    /// 块外多远的句子算「不是这块的」：块边上的句子留着（拖入出点来回调时不丢）
    static let alignMargin: Seconds = 30

    /// 可以挪走的：agent 草稿和没人动过的；人写过 / 确认过的不动
    static func movable(_ c: SubCue) -> Bool { c.isDraft || (!c.isTranslated && !c.isProofread) }

    struct Drift: Sendable, Equatable {
        /// 离块超过 alignMargin、可以挪走的句子
        public var outside: Int
        /// 离块很远、但人写过的（不动，提示用户）
        public var humanOutside: Int
    }

    func drift(block: CutSegment) -> Drift {
        let far = cues.filter { $0.end < block.start - Self.alignMargin || $0.start > block.end + Self.alignMargin }
        return Drift(outside: far.filter(Self.movable).count, humanOutside: far.filter { !Self.movable($0) }.count)
    }

    /// 对齐到现在的块：离块远的（可挪的）句子拿出来交给调用方存档；块里有台词、却没有字幕句的地方按台词补初稿
    mutating func align(transcript: [Cue], block: CutSegment) -> (moved: [SubCue], added: Int) {
        let far = { (c: SubCue) in c.end < block.start - Self.alignMargin || c.start > block.end + Self.alignMargin }
        let moved = cues.filter { far($0) && Self.movable($0) }
        let gone = Set(moved.map(\.id))
        cues.removeAll { gone.contains($0.id) }
        let fresh = Self.draft(transcript: transcript, streamID: streamID, block: block).cues
            .filter { n in !cues.contains { $0.start < n.end && n.start < $0.end } }
        cues += fresh
        if !moved.isEmpty || !fresh.isEmpty { fixOverlaps() }
        blockStart = block.start; blockEnd = block.end
        return (moved, fresh.count)
    }
}

public enum SubAlign {
    public struct Report: Sendable {
        public var moved: Int
        public var added: Int
        public var archive: URL?
        /// 扫描记录怎么处理的（给人看的一句话）
        public var review: String?
        public var description: String {
            var s = "字幕和块对齐了："
            if moved > 0 { s += "块外 \(moved) 句挪去存档" + (archive.map { "（subs/\($0.lastPathComponent)）" } ?? "") }
            if added > 0 { s += (moved > 0 ? "，" : "") + "块里补了 \(added) 句初稿（要翻）" }
            if let review { s += "；\(review)" }
            return s
        }
    }

    /// 对齐 `doc`（就地改）、存档挪走的句子、处理扫描记录。没变化返回 nil。不保存 doc（调用方存，app 要能撤销）
    public static func run(_ doc: inout SubtitleDoc, stream: StreamData, block: CutSegment, now: Date = Date()) throws -> Report? {
        let before = doc.cues
        let r = doc.align(transcript: stream.transcript, block: block)
        guard !r.moved.isEmpty || r.added > 0 else { return nil }
        var rep = Report(moved: r.moved.count, added: r.added)
        if !r.moved.isEmpty {
            let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
            var arch = doc; arch.cues = r.moved
            let u = stream.dir.appendingPathComponent("subs/\(block.id).outside-\(f.string(from: now)).json")
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(arch).write(to: u, options: .atomic)
            rep.archive = u
        }
        // 编号变了：只是挪走一些句子（新增很少）就按句子 id 换笔记编号接着用；新增多的，旧的扫描记录归档，要重新扫、重组
        if r.added * 10 < doc.cues.count {
            var map: [Int: Int] = [:]
            for (i, c) in before.enumerated() { if let j = doc.cues.firstIndex(where: { $0.id == c.id }) { map[i + 1] = j + 1 } }
            if !Review.notes(stream.dir, block: block.id).isEmpty {
                try Review.remapNotes(stream.dir, block: block.id, map: map, dropUnmapped: true)
                rep.review = "笔记按新编号保留"
            }
        } else if let old = Review.archive(stream.dir, block: block.id, reason: "before-align", now: now) {
            rep.review = "旧的扫描记录挪到 subs/\(old.lastPathComponent)，新句子要重新翻、扫、重组"
        }
        return rep
    }
}

public extension SubtitleDoc {
    /// 一条字幕至少挂多久：0.8 秒起，每字 0.12 秒，最多 2 秒
    static func minDisplay(_ c: SubCue) -> Seconds {
        let n = (c.isTranslated ? c.zh : c.japanese).filter { !$0.isWhitespace && !$0.isPunctuation }.count
        return min(2, max(0.8, Double(n) * 0.12))
    }

    /// 一闪而过的字幕往后（不够再往前）伸进相邻的空档，不压到别的句子。人改过时间的句子（定稿）不动。返回改了几句
    @discardableResult
    mutating func retime(gap: Seconds = 0.05) -> Int {
        cues.sort { $0.start < $1.start }
        var changed = 0
        for i in cues.indices {
            let c = cues[i]
            guard c.isDraft || !c.isTranslated else { continue }
            let want = Self.minDisplay(c)
            guard c.duration < want - 0.01 else { continue }
            let next = i + 1 < cues.count ? cues[i + 1].start - gap : c.start + want
            let prev = i > 0 ? cues[i - 1].end + gap : 0
            var a = c.start, b = min(c.start + want, max(c.end, next))
            if b - a < want { a = max(prev, min(a, b - want)) }
            guard b - a > c.duration + 0.01 else { continue }
            cues[i].start = a; cues[i].end = b
            changed += 1
        }
        return changed
    }
}
