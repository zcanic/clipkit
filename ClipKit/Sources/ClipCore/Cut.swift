import Foundation

/// 割点表里的一段。时间都是整场时间（秒）。
public struct CutSegment: Codable, Sendable, Equatable, Identifiable {
    public var id: String          // A、B、C…，对话里用「8Me2smZujGY M」这样引用
    public var start: Seconds
    public var end: Seconds
    public var title: String
    public var note: String        // 关键台词 / 字卡 / 处理
    public var enabled: Bool
    /// 手动剪掉的区间（整场时间）。紧缩时和自动空档一起切掉
    public var cuts: [Span]?
    /// 要留着的自动空档（和它重叠的空档不切）：没台词但画面好看的地方
    public var kept: [Span]?
    /// 这一块自动切空档的参数；nil = 默认（≥4 秒算空档，两头各留 0.5 秒）
    public var tighten: Tightening?

    public var tightening: Tightening { tighten ?? .standard }

    public init(id: String, start: Seconds, end: Seconds, title: String, note: String = "", enabled: Bool = true) {
        self.id = id; self.start = start; self.end = end; self.title = title; self.note = note; self.enabled = enabled
    }

    public var duration: Seconds { max(0, end - start) }
}

/// 自动切空档的参数：块里连续 `minGap` 秒没有台词就算空档，切的时候两头各留 `pad` 秒（块首、块尾的空档整段切）
public struct Tightening: Codable, Sendable, Equatable {
    public var minGap: Seconds
    public var pad: Seconds
    public init(minGap: Seconds = 4, pad: Seconds = 0.5) { self.minGap = minGap; self.pad = pad }
    public static let standard = Tightening()
    /// 合理范围：空档 1–30 秒；留的余量 0–2 秒，且不超过空档的一半
    public func clamped() -> Tightening {
        let g = min(30, max(1, (minGap * 10).rounded() / 10))
        return Tightening(minGap: g, pad: min(g / 2, min(2, max(0, (pad * 20).rounded() / 20))))
    }
}

/// 一段时间（整场时间，秒）
public struct Span: Codable, Sendable, Equatable, Hashable {
    public var start: Seconds
    public var end: Seconds
    public init(_ start: Seconds, _ end: Seconds) { self.start = min(start, end); self.end = max(start, end) }
    public var range: ClosedRange<Seconds> { start...end }
    public var duration: Seconds { end - start }
    public func overlaps(_ a: Seconds, _ b: Seconds) -> Bool { start < b && a < end }
}

/// 一场直播的割点表：`streams/<ID>/cut.json`（机器读）+ `cut.md`（人读，自动生成）。
public struct Cut: Codable, Sendable, Equatable {
    public var streamID: String
    public var title: String
    public var segments: [CutSegment]

    public init(streamID: String, title: String, segments: [CutSegment] = []) {
        self.streamID = streamID; self.title = title; self.segments = segments
    }

    public var enabled: [CutSegment] { segments.filter(\.enabled) }
    public var total: Seconds { enabled.reduce(0) { $0 + $1.duration } }

    /// 按原片时间排序（成片顺序默认就是原片顺序）
    public mutating func sortChronologically() { segments.sort { $0.start < $1.start } }

    /// 下一个没用过的字母 ID：A…Z，然后 AA、AB…
    public func nextID() -> String {
        let used = Set(segments.map(\.id))
        var n = 0
        while true {
            var k = n, s = ""
            repeat { s = String(UnicodeScalar(65 + k % 26)!) + s; k = k / 26 - 1 } while k >= 0
            if !used.contains(s) { return s }
            n += 1
        }
    }

    @discardableResult
    public mutating func add(start: Seconds, end: Seconds, title: String, note: String = "") -> CutSegment {
        let seg = CutSegment(id: nextID(), start: start, end: end, title: title, note: note)
        // 列表顺序就是成片顺序。新段按原片时间插入；开头若是冷开场（时间比第二段晚），跳过它
        let first = (segments.count >= 2 && segments[0].start > segments[1].start) ? 1 : 0
        let i = segments.indices.dropFirst(first).first { segments[$0].start > start } ?? segments.endIndex
        segments.insert(seg, at: i)
        return seg
    }

    /// 每段在成片里的起点
    public func outputOffsets() -> [String: Seconds] {
        var acc: Seconds = 0, out: [String: Seconds] = [:]
        for s in enabled { out[s.id] = acc; acc += s.duration }
        return out
    }

    // MARK: 存取

    public static func url(_ dir: URL) -> URL { dir.appendingPathComponent("cut.json") }

    public static func load(from dir: URL) -> Cut? {
        guard let d = try? Data(contentsOf: url(dir)) else { return nil }
        return try? JSONDecoder().decode(Cut.self, from: d)
    }

    /// 写 cut.json，并重新生成 cut.md
    public func save(to dir: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(self).write(to: Self.url(dir), options: .atomic)
        try markdown().write(to: dir.appendingPathComponent("cut.md"), atomically: true, encoding: .utf8)
    }

    // MARK: Markdown

    public func markdown() -> String {
        let off = outputOffsets()
        var lines = [
            "# 割点表 · \(title)（\(streamID)）", "",
            "> 由 ClipKit 生成，改动请在 app 里做，或改 `cut.json` 后重新导出。", "",
            "- 成片长度：**\(TimeFormat.hms(total))**（\(enabled.count) 段）", "",
            "| # | 起 | 止 | 长 | 成片 | 内容 | 备注 |",
            "|---|---|---|---|---|---|---|",
        ]
        for s in segments {
            let mark = s.enabled ? s.id : "~~\(s.id)~~"
            let out = off[s.id].map { TimeFormat.hms($0) } ?? "—"
            lines.append("| \(mark) | \(TimeFormat.hms(s.start)) | \(TimeFormat.hms(s.end)) | \(TimeFormat.hms(s.duration)) | \(out) | \(s.title.replacingOccurrences(of: "|", with: "｜")) | \(s.note.replacingOccurrences(of: "|", with: "｜")) |")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 从手写的 cut.md 表格导入（`| # | 起 | 止 | 长 | 内容 | 关键台词 | 字卡 |` 这类格式）：
    /// 取每行第 2、3 列作起止，第 5 列作标题，其余列拼成备注。
    public static func importMarkdown(_ text: String, streamID: String, title: String) -> Cut {
        var cut = Cut(streamID: streamID, title: title)
        for line in text.split(separator: "\n") where line.hasPrefix("|") {
            let cols = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard cols.count >= 6, let a = TimeFormat.parse(cols[2]), let b = TimeFormat.parse(cols[3]), b > a else { continue }
            let title = cols[5].replacingOccurrences(of: "**", with: "").replacingOccurrences(of: " 👀", with: "")
            let note = cols.dropFirst(6).filter { !$0.isEmpty }.joined(separator: " · ")
            cut.segments.append(CutSegment(id: cut.nextID(), start: a, end: b, title: title, note: note))
        }
        return cut
    }
}
