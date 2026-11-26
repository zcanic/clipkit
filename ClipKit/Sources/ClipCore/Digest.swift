import Foundation

/// 粗略的 token 估算：日文、中文、全角字符按 1 个 token 算，ASCII 按 0.3 个算。
/// 对 Claude 的分词器偏保守（实际通常更少），用来卡预算足够了。
public enum TokenEstimate {
    public static func of(_ s: String) -> Int {
        var t = 0.0
        for u in s.unicodeScalars {
            if u.value < 0x80 { t += 0.3 } else if u.properties.isWhitespace { t += 0.3 } else { t += 1.0 }
        }
        return Int(t.rounded(.up))
    }
}

/// 分层摘要：
/// - L0 场次卡片：标题、时长、数据可用性、前 5 个峰值（≈200 tok）
/// - L1 分段概览：每 5 分钟一行，峰值处展开到每分钟（默认 ≤3k tok）
/// - L2 窗口：某时刻 ±radius 的台词和弹幕原文（默认 ≤1.5k tok）
public struct Digest: Sendable {
    public let stream: StreamData
    public let signals: Signals

    public init(stream: StreamData, signals: Signals? = nil) {
        self.stream = stream
        self.signals = signals ?? Signals.compute(stream, loudness: Loudness.load(from: stream.dir))
    }

    // MARK: L0

    public func card(peaks n: Int = 5) -> String {
        let info = stream.info
        let heat = signals.hasHeat ? "heat ok" : "heat none"
        let peaks = signals.peaks(top: n).map { "\(TimeFormat.hm($0.start)) \(String(format: "%+.1f", $0.score))" }
        return """
        # \(info.id) \(info.title)
        \(info.channel ?? "") · \(TimeFormat.hms(stream.duration)) · \(info.uploadDate ?? "")
        transcript \(stream.transcriptSource.rawValue) (\(stream.transcript.count) cues) · chat \(stream.chat.count) · \(heat)
        peaks \(peaks.joined(separator: " | "))
        """ + topicsLine
    }

    /// 有嵌入缓存时，L0 多一行话题断点（不触发计算，避免摘要变慢）
    var topicsLine: String {
        guard let idx = EmbeddingIndex.load(from: stream.dir), idx.fingerprint == EmbeddingIndex.fingerprint(of: stream) else { return "" }
        let b = idx.boundaries().map { TimeFormat.hm(Double($0) * 60) }
        return b.isEmpty ? "" : "\ntopics \(b.joined(separator: " "))"
    }

    // MARK: L1

    /// 每 `step` 分钟一行；候选高光所在的分钟（±1）单独展开。
    /// 每行带一句台词摘录，摘录长度自动缩短到总量不超过 `budget`。
    public func overview(budget: Int = 3000, step: Int = 5, peaks n: Int = 10) -> String {
        let mins = signals.minutes
        let peakSet = Set(signals.peaks(top: n).flatMap { max(0, $0.first - 1)...min(mins.count - 1, $0.last + 1) })
        let legend = "# rows: time c=chat/min L=laugh R=all reactions | first line said (★ = peak minute)"

        // 先确定每行要表达的范围，再统一决定摘录长度
        var rows: [(range: ClosedRange<Int>, star: Bool)] = []
        var i = 0
        while i < mins.count {
            if peakSet.contains(i) {
                rows.append((i...i, true)); i += 1
            } else {
                var j = i
                while j + 1 < mins.count, j + 1 < i + step, !peakSet.contains(j + 1) { j += 1 }
                rows.append((i...j, false)); i = j + 1
            }
        }

        func render(excerpt: Int) -> String {
            var lines = [card(), legend]
            for r in rows {
                let ms = r.range.map { mins[$0] }
                let chat = ms.map(\.chat).max() ?? 0
                let laugh = ms.map { $0.reactions[.laugh, default: 0] }.reduce(0, +)
                let react = ms.map(\.reactionTotal).reduce(0, +)
                var line = "\(TimeFormat.hm(Double(r.range.lowerBound) * 60))\(r.star ? "★" : " ") c\(chat)"
                if laugh > 0 { line += " L\(laugh)" }
                if react > laugh { line += " R\(react)" }
                let said = text(in: Double(r.range.lowerBound) * 60, Double(r.range.upperBound + 1) * 60)
                if excerpt > 0, !said.isEmpty {
                    let limit = r.star ? excerpt * 2 : excerpt
                    line += " | " + (said.count > limit ? String(said.prefix(limit)) + "…" : said)
                }
                lines.append(line)
            }
            return lines.joined(separator: "\n")
        }

        // 二分查找最长的摘录长度
        var lo = 0, hi = 80, best = render(excerpt: 0)
        while lo <= hi {
            let mid = (lo + hi) / 2
            let out = render(excerpt: mid)
            if TokenEstimate.of(out) <= budget { best = out; lo = mid + 1 } else { hi = mid - 1 }
        }
        return best
    }

    // MARK: L2

    /// 某时刻前后的台词和弹幕原文，按时间穿插。超出预算时优先保留离中心近的行。
    public func window(at t: Seconds, radius: Seconds = 90, budget: Int = 1500) -> String {
        let a = max(0, t - radius), b = t + radius
        var events: [(Seconds, String)] = []
        for c in stream.transcript where c.end >= a && c.start <= b {
            events.append((c.start, "\(TimeFormat.hms(c.start))   \(c.text)"))
        }
        for m in stream.chat where m.time >= a && m.time <= b {
            let text = LiveChat.stripEmoji(m.text)
            if !text.isEmpty { events.append((m.time, "\(TimeFormat.hms(m.time)) 💬 \(text)")) }
        }
        events.sort { $0.0 < $1.0 }

        let header = "# \(stream.id) window \(TimeFormat.hms(a))–\(TimeFormat.hms(b)) (transcript \(stream.transcriptSource.rawValue))"
        var keep = Set<Int>()
        var used = TokenEstimate.of(header)
        for idx in events.indices.sorted(by: { abs(events[$0].0 - t) < abs(events[$1].0 - t) }) {
            let cost = TokenEstimate.of(events[idx].1) + 1
            if used + cost > budget { break }
            used += cost
            keep.insert(idx)
        }
        let body = events.indices.filter(keep.contains).map { events[$0].1 }
        let dropped = events.count - body.count
        return ([header] + body + (dropped > 0 ? ["# …\(dropped) lines farther from center omitted (budget \(budget))"] : []))
            .joined(separator: "\n")
    }

    public func text(in a: Seconds, _ b: Seconds) -> String {
        stream.transcript.lazy.filter { $0.start >= a && $0.start < b }.map(\.text).joined(separator: " ")
    }
}
