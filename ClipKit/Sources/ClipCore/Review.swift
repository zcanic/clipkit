import Foundation

/// 翻译后的滚窗扫描：把一块切成互相重叠的窗口，几个 agent 可以同时、反复（第 1 轮、第 2 轮…）扫，
/// 每个窗口先「认领」再扫，扫完标记；发现的问题、查证结果记进笔记，后面的扫描能看到。
///
/// 存在 `streams/<ID>/subs/<块>.review/`：
/// - `p<轮>_<起>-<止>.claim`：认领（O_EXCL 创建，几个进程同时抢也只有一个拿到），内容是谁、什么时候
/// - `p<轮>_<起>-<止>.done`：扫完了
/// - `notes.jsonl`：笔记，一行一条（O_APPEND 追加，并发写不会互相覆盖）
public enum Review {
    /// 认领超过这么久还没扫完，当作那个 agent 断掉了，别人可以重新认领
    public static let staleAfter: TimeInterval = 30 * 60

    public struct Note: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable, CaseIterable {
            /// 发现问题，没改（多半是定稿句，留给用户）
            case issue = "问题"
            /// 改了草稿，说明改了什么、为什么
            case fixed = "已改"
            /// 联网查到的：人名、游戏用语、梗的来历，带来源
            case lookup = "查证"
            /// 看过了没问题，但值得一提（例如故意保留的写法）
            case remark = "备注"
        }
        public var time: Date
        public var pass: Int
        public var agent: String
        public var line: Int
        public var kind: Kind
        public var text: String
        public var source: String?

        public init(time: Date = Date(), pass: Int, agent: String, line: Int, kind: Kind, text: String, source: String? = nil) {
            self.time = time; self.pass = pass; self.agent = agent; self.line = line; self.kind = kind; self.text = text; self.source = source
        }
    }

    public static func dir(_ streamDir: URL, block: String) -> URL {
        streamDir.appendingPathComponent("subs/\(block).review")
    }

    /// 1…n 切成长 `size`、相邻重叠 `overlap` 句的窗口（最后一个窗口太短就并进前一个）
    public static func windows(count n: Int, size: Int = 30, overlap: Int = 10) -> [ClosedRange<Int>] {
        guard n > 0 else { return [] }
        let size = max(5, size), step = max(1, size - max(0, min(overlap, size - 1)))
        var out: [ClosedRange<Int>] = []
        var a = 1
        while true {
            let b = min(n, a + size - 1)
            out.append(a...b)
            if b == n { break }
            a += step
            if n - a + 1 < size / 2, let last = out.popLast() { out.append(last.lowerBound...n); break }
        }
        return out
    }

    static func name(_ pass: Int, _ r: ClosedRange<Int>) -> String { "p\(pass)_\(r.lowerBound)-\(r.upperBound)" }

    /// 这一轮扫完的窗口盖住的句子编号
    static func covered(_ streamDir: URL, block: String, pass: Int) -> Set<Int> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir(streamDir, block: block).path)) ?? []
        var out = Set<Int>()
        for n in names where n.hasPrefix("p\(pass)_") && n.hasSuffix(".done") {
            let p = n.dropFirst("p\(pass)_".count).dropLast(5).split(separator: "-").compactMap { Int($0) }
            if p.count == 2, p[0] <= p[1] { out.formUnion(p[0]...p[1]) }
        }
        return out
    }

    public enum WindowState: String, Codable, Sendable { case open, claimed, done }

    public static func state(_ streamDir: URL, block: String, pass: Int, window r: ClosedRange<Int>, now: Date = Date()) -> WindowState {
        let d = dir(streamDir, block: block), n = name(pass, r)
        let fm = FileManager.default
        if fm.fileExists(atPath: d.appendingPathComponent("\(n).done").path) { return .done }
        // 重组改了句数、窗口重新切过：旧窗口扫完的范围盖住了这个窗口，也算扫完
        if covered(streamDir, block: block, pass: pass).isSuperset(of: Set(r)) { return .done }
        let claim = d.appendingPathComponent("\(n).claim")
        guard let attrs = try? fm.attributesOfItem(atPath: claim.path), let m = attrs[.modificationDate] as? Date else { return .open }
        return now.timeIntervalSince(m) > staleAfter ? .open : .claimed
    }

    /// 认领下一个还没人扫的窗口；都被认领 / 扫完了返回 nil。
    public static func claimNext(_ streamDir: URL, block: String, pass: Int, windows: [ClosedRange<Int>], agent: String,
                                 now: Date = Date()) throws -> ClosedRange<Int>? {
        let d = dir(streamDir, block: block)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        // 自己认领了还没交差的窗口先还给自己（工人断过、重来时接着做，不会被当成「别人在翻」卡 30 分钟）
        for r in windows where state(streamDir, block: block, pass: pass, window: r, now: now) == .claimed {
            let u = d.appendingPathComponent("\(name(pass, r)).claim")
            if let who = try? String(contentsOf: u, encoding: .utf8), who.split(separator: "\t").first.map(String.init) == agent {
                try? "\(agent)\t\(ISO8601DateFormatter().string(from: now))\n".write(to: u, atomically: true, encoding: .utf8)
                return r
            }
        }
        for r in windows where state(streamDir, block: block, pass: pass, window: r, now: now) == .open {
            let path = d.appendingPathComponent("\(name(pass, r)).claim").path
            // 认领文件还在、而且确实过期了才删（刚被别人抢到的新认领不能删）；删和抢之间别人抢到也没关系，O_EXCL 保证只有一个成功
            if let m = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date {
                guard now.timeIntervalSince(m) > staleAfter else { continue }
                try? FileManager.default.removeItem(atPath: path)
            }
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            guard fd >= 0 else { continue }
            let body = "\(agent)\t\(ISO8601DateFormatter().string(from: now))\n"
            _ = body.withCString { write(fd, $0, strlen($0)) }
            close(fd)
            return r
        }
        return nil
    }

    public static func markDone(_ streamDir: URL, block: String, pass: Int, window r: ClosedRange<Int>, agent: String) throws {
        let d = dir(streamDir, block: block)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try "\(agent)\t\(ISO8601DateFormatter().string(from: Date()))\n"
            .write(to: d.appendingPathComponent("\(name(pass, r)).done"), atomically: true, encoding: .utf8)
    }

    /// 这一轮的进度：扫完几个 / 正在扫几个 / 一共几个
    public static func progress(_ streamDir: URL, block: String, pass: Int, windows: [ClosedRange<Int>]) -> (done: Int, claimed: Int, total: Int) {
        let s = windows.map { state(streamDir, block: block, pass: pass, window: $0) }
        return (s.filter { $0 == .done }.count, s.filter { $0 == .claimed }.count, windows.count)
    }

    /// 有记录的最大轮次（没扫过是 0）
    public static func passes(_ streamDir: URL, block: String) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir(streamDir, block: block).path)) ?? []
        return names.compactMap { n -> Int? in
            guard n.hasPrefix("p"), let us = n.firstIndex(of: "_") else { return nil }
            return Int(n[n.index(after: n.startIndex)..<us])
        }.max() ?? 0
    }

    public static func append(_ streamDir: URL, block: String, _ note: Note) throws {
        let d = dir(streamDir, block: block)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.withoutEscapingSlashes]
        var data = try enc.encode(note); data.append(0x0A)
        let fd = open(d.appendingPathComponent("notes.jsonl").path, O_CREAT | O_APPEND | O_WRONLY, 0o644)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
    }

    public static func notes(_ streamDir: URL, block: String) -> [Note] {
        guard let text = try? String(contentsOf: dir(streamDir, block: block).appendingPathComponent("notes.jsonl"), encoding: .utf8) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap { try? dec.decode(Note.self, from: Data($0.utf8)) }
    }

    /// 字幕换了底稿（新 ASR）、编号全变了：旧的认领和笔记对不上了，挪到 `<块>.review.before-asr-<时间>`，新一轮从头扫
    @discardableResult
    public static func archive(_ streamDir: URL, block: String, reason: String = "before-asr", now: Date = Date()) -> URL? {
        let d = dir(streamDir, block: block)
        guard FileManager.default.fileExists(atPath: d.path) else { return nil }
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let to = d.deletingLastPathComponent().appendingPathComponent("\(block).review.\(reason)-\(f.string(from: now))")
        return (try? FileManager.default.moveItem(at: d, to: to)) != nil ? to : nil
    }

    // MARK: 扫描包

    /// 一个窗口的扫描材料：比翻译包多了整场的背景（简介、章节、评论里点到这段的）、窗口外的中文速览（看前后一致）、
    /// 机检结果和之前几轮的笔记。
    public static func pack(stream: StreamData, seg: CutSegment, doc: SubtitleDoc, window r: ClosedRange<Int>, pass: Int,
                            agent: String, glossary: String?, notes: [Note], around: Int = 80, chatLimit: Int = 60,
                            command: String = "clipkit") -> String {
        let n = doc.cues.count
        let a = max(1, min(r.lowerBound, n)), b = max(a, min(r.upperBound, n))
        func clean(_ t: String) -> String {
            t.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        }
        let t0 = doc.cues[a - 1].start, t1 = doc.cues[b - 1].end
        var out: [String] = []
        out.append("# 扫描 第 \(pass) 轮 · \(stream.id) 块 \(seg.id)「\(seg.title)」第 \(a)–\(b) 句（共 \(n) 句）· \(TimeFormat.hms(t0))–\(TimeFormat.hms(t1))")
        out.append("你是 \(agent)。这一段已经有中文草稿，你的活是**挑错和补充**，不是从头重翻。")

        // 整场背景
        out.append("")
        out.append("## 这场直播")
        out.append("标题：\(stream.info.title)")
        if let ch = stream.info.channel { out.append("频道：\(ch)") }
        if let c = stream.chapters.last(where: { $0.start <= t0 }) { out.append("所在章节：\(TimeFormat.hms(c.start)) \(c.title)") }
        if let d = stream.info.description?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
            let short = d.count > 400 ? String(d.prefix(400)) + "…" : d
            out.append("简介（节选）：" + short.replacingOccurrences(of: "\n", with: " / "))
        }
        let near = stream.comments.filter { c in c.stamps.contains { $0 >= t0 - 30 && $0 <= t1 + 30 } }
            .sorted { $0.likes > $1.likes }.prefix(8)
        if !near.isEmpty {
            out.append("评论里点到这段的（按赞数）：")
            for c in near { out.append("- \(clean(c.text).prefix(160))（\(c.likes) 赞）") }
        }
        let (free, marks) = Tighten.splitNote(seg.note)
        if !free.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append("块备注：" + free.replacingOccurrences(of: "\n", with: " / ")) }
        let inWin = marks.filter { $0.0 >= t0 - 5 && $0.0 <= t1 + 5 }
        if !inWin.isEmpty { out.append("标记：" + inWin.map { "\(TimeFormat.hms($0.0)) \($0.1)" }.joined(separator: " / ")) }

        if let g = Translation.glossaryBody(glossary) {
            out.append("")
            out.append("## 术语表（glossary.md）")
            out.append(g)
        }

        // 机检
        let lint = Translation.lint(Array(a...b), doc: doc, glossary: glossary)
        if !lint.isEmpty {
            out.append("")
            out.append("## 机检（先处理这些）")
            for l in lint { out.append("- \(l)") }
        }

        // 窗口外的中文速览：看称呼、语气、术语前后是否一致
        let lo = max(1, a - around), hi = min(n, b + around)
        let outside = (lo...hi).filter { ($0 < a || $0 > b) && doc.cues[$0 - 1].isTranslated }
        if !outside.isEmpty {
            out.append("")
            out.append("## 前后的中文（只读，第 \(lo)–\(hi) 句里窗口外已译的）")
            for i in outside { out.append("\(i)\t\(clean(doc.cues[i - 1].zh))") }
        }

        // 窗口本身
        let byLine = Dictionary(grouping: notes.filter { $0.line >= a && $0.line <= b }, by: \.line)
        out.append("")
        out.append("## 要扫的句子（编号 · 时刻 · 日语 · 中文 · 状态）")
        if let w = Translation.youTubeNote(doc, a...b, stream: stream) { out.append(w) }
        for i in a...b {
            let c = doc.cues[i - 1]
            let state = c.isDraft ? "草稿" : (c.isTranslated ? "定稿" : "空")
            out.append("\(i)\t\(TimeFormat.hms(c.start))\t\(clean(c.japanese))\t\(clean(c.zh))\t\(state)\(Translation.fromYouTube(c, stream: stream) ? "·YT" : "")")
            for note in byLine[i] ?? [] {
                out.append("  ↳ 第 \(note.pass) 轮 \(note.agent) [\(note.kind.rawValue)] \(clean(note.text))\(note.source.map { "（\($0)）" } ?? "")")
            }
        }

        // 弹幕
        var order: [String] = []
        var first: [String: Seconds] = [:]
        var count: [String: Int] = [:]
        for m in stream.chat where m.time >= t0 - 5 && m.time <= t1 + 10 {
            let text = clean(LiveChat.stripEmoji(m.text))
            guard !text.isEmpty else { continue }
            if count[text] == nil { order.append(text); first[text] = m.time }
            count[text, default: 0] += 1
        }
        if !order.isEmpty, chatLimit > 0 {
            let top = order.sorted { count[$0]! > count[$1]! }.prefix(chatLimit)
            let keep = Set(top)
            out.append("")
            out.append("## 同时段弹幕（\(keep.count)/\(order.count) 种，刷得多的优先）")
            for t in order where keep.contains(t) { out.append("\(TimeFormat.hms(first[t]!)) \(t)\(count[t]! > 1 ? " ×\(count[t]!)" : "")") }
        }

        out.append("")
        out.append("## 怎么扫")
        out.append("""
        逐句对着日语看：误译、漏译、整句塞进一行（要按行拆开）、称呼 / 术语和前后不一致、梗没译出来、听错没校对、语气不像直播口语、标点（不用逗号 用空格断开；句尾不加句号）。
        拿不准的专有名词（人名、游戏里的东西、网络梗、歌名）**联网查**，查到了记「查证」笔记带来源，固定译法加进 glossary.md。
        """)
        out.append("")
        out.append("## 写回")
        out.append("```bash")
        out.append("# 改草稿 / 补空句（只改状态为「空」或「草稿」的；改完看自查）")
        out.append("\(command) subs set \(stream.id) \(seg.id) <<'EOF'")
        out.append("\(a)\t…")
        out.append("EOF")
        out.append("# 每改一句、每个没改的问题、每次查证都记一条笔记（定稿的句子只能记「问题」，留给用户）")
        out.append("\(command) subs note \(stream.id) \(seg.id) <编号> \"改了什么 / 问题 / 查到什么\" --kind 已改|问题|查证|备注 --pass \(pass) --agent \(agent) [--source <网址>]")
        out.append("# 扫完这个窗口")
        out.append("\(command) subs review \(stream.id) \(seg.id) --pass \(pass) --agent \(agent) --done \(a)-\(b)")
        out.append("```")
        out.append("然后再跑一次 `\(command) subs review \(stream.id) \(seg.id) --pass \(pass) --agent \(agent)` 领下一个窗口，直到说这一轮扫完了。")
        return out.joined(separator: "\n")
    }
}
