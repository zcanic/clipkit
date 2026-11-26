import Foundation

// MARK: - 时间格式

public enum TimeFormat {
    /// `h:mm:ss` 或（不到一小时）`mm:ss`
    public static func hms(_ t: Seconds) -> String {
        let s = max(0, Int(t))
        let h = s / 3600, m = s % 3600 / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }

    /// 总是 `h:mm`，用于分钟粒度的摘要
    public static func hm(_ t: Seconds) -> String {
        let s = max(0, Int(t))
        return String(format: "%d:%02d", s / 3600, s % 3600 / 60)
    }

    /// 解析 `1:23:45`、`83:45.5`、`5025` → 秒
    public static func parse(_ s: String) -> Seconds? {
        let parts = s.split(separator: ":").map { Double($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.reduce(0.0) { $0 * 60 + $1! }
    }
}

// MARK: - WebVTT（YouTube 自动字幕）

public enum VTT {
    /// 逐行解析：YouTube 的 cue 里会夹只有空格的行，不能按空行分块。
    public static func parse(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(raw)
            if let (s, e) = timing(line) {
                cues.append(Cue(start: s, end: e, text: ""))
            } else if !cues.isEmpty {
                let t = stripTags(line).trimmingCharacters(in: .whitespaces)
                if !t.isEmpty {
                    cues[cues.count - 1].text += cues[cues.count - 1].text.isEmpty ? t : "\n" + t
                }
            }
        }
        return cues
    }

    /// YouTube 滚动字幕去重：每条带上一行 + 新的一行，中间夹着 10 ms 的过渡条。
    /// 只保留每行第一次出现的位置，终点截到下一行出现为止。
    public static func dedupeRolling(_ cues: [Cue]) -> [Cue] {
        var out: [Cue] = []
        var last: String?
        for c in cues where c.end - c.start >= 0.05 {
            for line in c.text.split(separator: "\n").map(String.init) where line != last {
                if let prev = out.last, prev.end > c.start { out[out.count - 1].end = c.start }
                out.append(Cue(start: c.start, end: c.end, text: line))
                last = line
            }
        }
        return out
    }

    /// 最简 VTT（粗筛池精简用）
    public static func render(_ cues: [Cue]) -> String {
        func ts(_ t: Seconds) -> String {
            let ms = max(0, Int((t * 1000).rounded()))
            return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        return "WEBVTT\n\n" + cues.map { "\(ts($0.start)) --> \(ts($0.end))\n\($0.text)\n" }.joined(separator: "\n")
    }

    static func timing(_ line: String) -> (Seconds, Seconds)? {
        guard let arrow = line.range(of: "-->") else { return nil }
        let lhs = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
        let rhs = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        guard let s = clock(lhs), let e = clock(rhs) else { return nil }
        return (s, e)
    }

    /// `00:01:02.345` 或 `00:01:02,345`
    static func clock(_ s: String) -> Seconds? {
        let norm = s.replacingOccurrences(of: ",", with: ".")
        let parts = norm.split(separator: ":")
        guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + sec
    }

    static func stripTags(_ s: String) -> String {
        var out = "", inTag = false
        for ch in s {
            if ch == "<" { inTag = true } else if ch == ">" { inTag = false } else if !inTag { out.append(ch) }
        }
        return out
    }
}

// MARK: - SRT（自己的 ASR 输出）

public enum SRT {
    public static func parse(_ text: String, offset: Seconds = 0) -> [Cue] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .compactMap { block -> Cue? in
                let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
                guard lines.count >= 3, let (s, e) = VTT.timing(lines[1]) else { return nil }
                return Cue(start: s + offset, end: e + offset, text: lines[2...].joined(separator: " "))
            }
    }

    public static func render(_ cues: [Cue]) -> String {
        func ts(_ t: Seconds) -> String {
            let ms = max(0, Int((t * 1000).rounded()))
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        return cues.enumerated().map { i, c in "\(i + 1)\n\(ts(c.start)) --> \(ts(c.end))\n\(c.text)\n" }.joined(separator: "\n")
    }
}

// MARK: - 聊天回放（yt-dlp 的 live_chat.json：一行一个 JSON）

public enum LiveChat {
    public static func parse(_ data: Data) -> [ChatMessage] {
        var out: [ChatMessage] = []
        out.reserveCapacity(4096)
        for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let replay = obj["replayChatItemAction"] as? [String: Any],
                  let offset = (replay["videoOffsetTimeMsec"] as? String).flatMap(Double.init),
                  let actions = replay["actions"] as? [[String: Any]] else { continue }
            let t = offset / 1000
            for act in actions {
                guard let item = (act["addChatItemAction"] as? [String: Any])?["item"] as? [String: Any] else { continue }
                if let r = item["liveChatTextMessageRenderer"] as? [String: Any] {
                    out.append(ChatMessage(time: t, text: runsText(r["message"]), paid: false, author: r["authorExternalChannelId"] as? String))
                } else if let r = item["liveChatPaidMessageRenderer"] as? [String: Any] {
                    out.append(ChatMessage(time: t, text: runsText(r["message"]), paid: true, author: r["authorExternalChannelId"] as? String))
                } else if item["liveChatPaidStickerRenderer"] != nil || item["liveChatMembershipItemRenderer"] != nil {
                    out.append(ChatMessage(time: t, text: "", paid: true))
                }
            }
        }
        return out
    }

    static func runsText(_ message: Any?) -> String {
        guard let runs = (message as? [String: Any])?["runs"] as? [[String: Any]] else { return "" }
        return runs.map { run in
            if let t = run["text"] as? String { return t }
            if let emoji = run["emoji"] as? [String: Any] {
                return (emoji["shortcuts"] as? [String])?.first ?? (emoji["emojiId"] as? String ?? "")
            }
            return ""
        }.joined()
    }

    /// 显示用：频道表情 `:_ｗｗｗ:` → `ｗｗｗ`，`:fish:` → `fish`；返回文字和「是否只有表情」
    public static func display(_ s: String) -> (text: String, emojiOnly: Bool) {
        let stripped = stripEmoji(s)
        let shown = s.replacingOccurrences(of: #":_?([^:\s]+):"#, with: "$1 ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return (shown, stripped.isEmpty && !shown.isEmpty)
    }

    /// 去掉 `:_ｗｗｗ:` 这类频道表情，留下有文字的部分
    public static func stripEmoji(_ s: String) -> String {
        s.replacingOccurrences(of: #":[^:\s]+:"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - 评论（yt-dlp --write-comments 写进 info.json 的 comments 数组）

public enum Comments {
    /// `1:23:45`、`83:45`、`12:05`、全角冒号也认；超出整场长度的丢掉
    static let stampRx = try! NSRegularExpression(pattern: #"(?<![\d:：])(?:(\d{1,2})[:：])?(\d{1,3})[:：](\d{2})(?![\d:：])"#)

    public static func stamps(in text: String, duration: Seconds?) -> [Seconds] {
        let ns = text as NSString
        var out = Set<Int>()
        for m in stampRx.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            func num(_ i: Int) -> Int? { m.range(at: i).location == NSNotFound ? nil : Int(ns.substring(with: m.range(at: i))) }
            guard let mm = num(2), let ss = num(3), ss < 60 else { continue }
            let hh = num(1) ?? 0
            if hh > 0 && mm >= 60 { continue }
            let t = hh * 3600 + mm * 60 + ss
            if let d = duration, Double(t) > d + 5 { continue }
            out.insert(t)
        }
        return out.sorted().map(Double.init)
    }

    /// 从 info.json 的原始数据里取评论（只解析 comments 字段要用的部分）
    public static func parse(infoJSON data: Data, duration: Seconds?) -> [Comment] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["comments"] as? [[String: Any]] else { return [] }
        return list.compactMap { c in
            guard let text = c["text"] as? String, !text.isEmpty else { return nil }
            let parent = c["parent"] as? String ?? "root"
            return Comment(text: text, likes: c["like_count"] as? Int ?? 0, author: c["author_id"] as? String ?? c["author"] as? String,
                           isReply: parent != "root", stamps: stamps(in: text, duration: duration))
        }
    }

    /// 简介里的目录：至少 3 行以时间戳开头才算
    public static func chapters(fromDescription text: String, duration: Seconds?) -> [Chapter] {
        var out: [Chapter] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let l = String(line).trimmingCharacters(in: .whitespaces)
            let st = stamps(in: String(l.prefix(12)), duration: duration)
            guard let t = st.first else { continue }
            let title = l.replacingOccurrences(of: #"^[^\d]{0,3}[\d:：]+\s*[-–~〜]?\s*"#, with: "", options: .regularExpression)
            out.append(Chapter(start: t, title: title))
        }
        return out.count >= 3 ? out.sorted { $0.start < $1.start } : []
    }
}
