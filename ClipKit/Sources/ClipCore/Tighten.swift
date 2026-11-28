import Foundation

/// 长块内的「紧缩」辅助：找空档、估算紧缩后的长度、把备注里的时刻变成标记。
/// 割点表只切大块，块内的停顿和赶路在达芬奇里紧缩——这里给出线索。
public enum Tighten {
    /// 块内超过 `minGap` 秒没有台词的区间（含块首、块尾）；不给 `minGap` 用这一块的设置（`seg.tightening`）
    public static func gaps(in seg: CutSegment, transcript: [Cue], minGap: Seconds? = nil) -> [ClosedRange<Seconds>] {
        let minGap = minGap ?? seg.tightening.minGap
        let cues = transcript.filter { $0.end > seg.start && $0.start < seg.end }.sorted { $0.start < $1.start }
        var out: [ClosedRange<Seconds>] = []
        var cursor = seg.start
        for c in cues {
            let s = max(seg.start, c.start)
            if s - cursor >= minGap { out.append(cursor...s) }
            cursor = max(cursor, min(seg.end, c.end))
        }
        if seg.end - cursor >= minGap { out.append(cursor...seg.end) }
        return out
    }

    /// 紧缩后的长度：和导出 / 成片预览用同一份保留区间
    public static func estimate(_ seg: CutSegment, transcript: [Cue]) -> Seconds {
        keep(seg, transcript: transcript).reduce(0) { $0 + $1.upperBound - $1.lowerBound }
    }

    public static func estimate(_ cut: Cut, transcript: [Cue]) -> Seconds {
        cut.enabled.reduce(0) { $0 + estimate($1, transcript: transcript) }
    }

    /// 备注里的时刻：「1:59:17 私のお馬さんになってよ · 2:01:07 早い」→ [(7157, "私のお馬さんになってよ"), …]
    public static func noteMarks(_ note: String) -> [(Seconds, String)] {
        // 只认 时:分:秒，避免「1:49–1:57 赶路」这类区间描述被误读
        let pattern = #"(?<![\d:–-])(\d{1,2}:\d{2}:\d{2})\s+([^·｜|]+)"#
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = note as NSString
        return rx.matches(in: note, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard let t = TimeFormat.parse(ns.substring(with: m.range(at: 1))) else { return nil }
            return (t, ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces))
        }
    }

    /// 备注拆成「自由文字」和「时刻标记」；改完再拼回去（标记按时间排序，用 · 分隔）
    public static func splitNote(_ note: String) -> (free: String, marks: [(Seconds, String)]) {
        let marks = noteMarks(note)
        let pattern = #"(?<![\d:–-])(\d{1,2}:\d{2}:\d{2})\s+([^·｜|]+)"#
        var free = note
        if let rx = try? NSRegularExpression(pattern: pattern) {
            free = rx.stringByReplacingMatches(in: note, range: NSRange(location: 0, length: (note as NSString).length), withTemplate: "")
        }
        let pieces = free.components(separatedBy: CharacterSet(charactersIn: "·｜|"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return (pieces.joined(separator: " · "), marks)
    }

    public static func joinNote(free: String, marks: [(Seconds, String)]) -> String {
        func hms(_ t: Seconds) -> String {
            let s = Int(t.rounded(.down)); return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
        }
        let m = marks.sorted { $0.0 < $1.0 }.map { "\(hms($0.0)) \($0.1.replacingOccurrences(of: "·", with: "・"))" }
        let f = free.trimmingCharacters(in: .whitespacesAndNewlines)
        return ((f.isEmpty ? [] : [f]) + m).joined(separator: " · ")
    }
}
