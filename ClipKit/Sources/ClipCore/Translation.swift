import Foundation

/// 给翻译 agent 用的：各块翻译进度、一段字幕的「翻译包」（要翻的句子 + 前文 + 同时段弹幕 + 术语表）、
/// 以及把一场的翻译拆成 Alma 任务计划（`alma plan set`）。
/// 写回仍然走 `clipkit subs set`（只写空的和草稿，人写过 / 确认过的不碰）。
public enum Translation {
    // MARK: 进度

    public struct BlockStatus: Codable, Sendable, Equatable {
        public let stream: String
        public let block: String
        public let title: String
        public let enabled: Bool
        /// 还没有字幕文件（第一次 `subs show` / `subs pack` 时生成初稿）
        public let hasSubs: Bool
        public let total: Int
        /// 有日语、还没有中文的句子
        public let todo: Int
        /// agent 写的、人还没看的
        public let drafts: Int
        /// 人写过或确认过的
        public let done: Int
    }

    public static func status(stream: StreamData, cut: Cut) -> [BlockStatus] {
        let on = Set(cut.enabled.map(\.id))
        var seen = Set<String>()
        return cut.segments.filter { seen.insert($0.id).inserted }.map { seg in
            guard let doc = SubtitleDoc.load(stream.dir, block: seg.id) else {
                return BlockStatus(stream: stream.id, block: seg.id, title: seg.title, enabled: on.contains(seg.id),
                                   hasSubs: false, total: 0, todo: 0, drafts: 0, done: 0)
            }
            let todo = doc.cues.filter { !$0.isTranslated && !$0.japanese.trimmingCharacters(in: .whitespaces).isEmpty }.count
            let drafts = doc.drafts
            return BlockStatus(stream: stream.id, block: seg.id, title: seg.title, enabled: on.contains(seg.id), hasSubs: true,
                               total: doc.cues.count, todo: todo, drafts: drafts, done: doc.cues.filter { $0.isTranslated && !$0.isDraft }.count)
        }
    }

    /// 术语表放进包里：去掉它自己的「# 术语表」标题和说明，小节标题降一级，没有条目的小节不放
    public static func glossaryBody(_ g: String?) -> String? {
        guard let g else { return nil }
        var out: [String] = []
        var section: String?
        // 第一个「## 」小节之前是标题和说明，不算条目；没有小节的术语表整份都算
        var started = !g.contains("\n## ")
        for line in g.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("# ") || t.isEmpty { continue }
            if t.hasPrefix("## ") { section = "### " + t.dropFirst(3); started = true; continue }
            guard started, t.contains("→") else { continue }
            if let s = section { out.append(s); section = nil }
            out.append(t)
        }
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }

    /// 这句的日语来自 YouTube 自动字幕（这段没跑 ASR）：听错的可能大
    public static func fromYouTube(_ c: SubCue, stream: StreamData) -> Bool {
        !stream.youtubeSubs.isEmpty && !stream.asrCoverage.contains { $0.contains(c.start) }
    }

    /// 范围里 YouTube 来源的句子编号，给包头提示用
    static func youTubeNote(_ doc: SubtitleDoc, _ r: ClosedRange<Int>, stream: StreamData) -> String? {
        let yt = r.filter { fromYouTube(doc.cues[$0 - 1], stream: stream) }
        guard !yt.isEmpty else { return nil }
        let all = yt.count == r.count
        return "⚠️ " + (all ? "这些句子" : "标了「·YT」的 \(yt.count) 句") +
            "的日语是 YouTube 自动字幕（这段还没跑 ASR），常听错、断句也乱：别全信日语，对着弹幕和上下文猜意思，听不懂的记「问题」笔记，可能是听错"
    }

    // MARK: 分段

    /// 把 1…n 句分成每段约 `size` 句；在目标附近（±size/4）找停顿最长的地方断开，免得把一句话拆到两段。
    public static func chunks(_ doc: SubtitleDoc, size: Int = 60) -> [ClosedRange<Int>] {
        let n = doc.cues.count
        guard n > 0 else { return [] }
        let size = max(10, size)
        var out: [ClosedRange<Int>] = []
        var a = 1
        while a <= n {
            if n - a + 1 <= size + size / 4 { out.append(a...n); break }
            let lo = a + size - size / 4, hi = min(n - 1, a + size + size / 4)
            // 在第 k 句后断：看 k 和 k+1 之间的停顿
            let k = (lo...hi).max { gap(doc, $0) < gap(doc, $1) } ?? (a + size - 1)
            out.append(a...k)
            a = k + 1
        }
        return out
    }

    private static func gap(_ doc: SubtitleDoc, _ k: Int) -> Seconds {
        doc.cues[k].start - doc.cues[k - 1].end
    }

    // MARK: 翻译包

    /// 一段字幕的翻译材料（Markdown，给 LLM 读）。`from`/`to` 是 1 起的编号（和 `subs set` 同一套）。
    public static func pack(stream: StreamData, seg: CutSegment, doc: SubtitleDoc, from: Int, to: Int,
                            glossary: String? = nil, context: Int = 6, chatLimit: Int = 80, command: String = "clipkit") -> String {
        let n = doc.cues.count
        let a = max(1, min(from, n)), b = max(a, min(to, n))
        func clean(_ t: String) -> String {
            t.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        }
        var out: [String] = []
        out.append("# 翻译 \(stream.id) 块 \(seg.id)「\(seg.title)」第 \(a)–\(b) 句（这一块共 \(n) 句）")
        out.append("直播：\(stream.info.title)")
        let (free, marks) = Tighten.splitNote(seg.note)
        let notes = free.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { out.append("备注：" + notes.replacingOccurrences(of: "\n", with: " / ")) }
        if !marks.isEmpty { out.append("标记：" + marks.map { "\(TimeFormat.hms($0.0)) \($0.1)" }.joined(separator: " / ")) }

        if let g = glossaryBody(glossary) {
            out.append("")
            out.append("## 术语表（glossary.md，照这个译；新出现的固定译法可以加进去）")
            out.append(g)
        }

        let before = doc.cues[max(0, a - 1 - context)..<(a - 1)]
        if !before.isEmpty {
            out.append("")
            out.append("## 前文（只读，保持语气和称呼连贯）")
            for (i, c) in zip((a - before.count)..., before) {
                out.append("\(i)\t\(clean(c.japanese))\t\(clean(c.zh))")
            }
        }

        out.append("")
        out.append("## 要翻的句子（编号 · 时刻 · 日语 · 现有中文 · 状态）")
        out.append("状态：空 = 要翻；草稿 = agent 写的，可以改；定稿 = 人写过或确认过，**不要写**")
        if let w = youTubeNote(doc, a...b, stream: stream) { out.append(w) }
        var todo = 0
        for i in a...b {
            let c = doc.cues[i - 1]
            let state = c.isDraft ? "草稿" : (c.isTranslated ? "定稿" : "空")
            if state != "定稿", !c.japanese.trimmingCharacters(in: .whitespaces).isEmpty { todo += 1 }
            out.append("\(i)\t\(TimeFormat.hms(c.start))\t\(clean(c.japanese))\t\(clean(c.zh))\t\(state)\(fromYouTube(c, stream: stream) ? "·YT" : "")")
        }
        let after = doc.cues[b..<min(n, b + 3)]
        if !after.isEmpty {
            out.append("")
            out.append("## 后文（只读，看一句话有没有接到下一段）")
            for (i, c) in zip((b + 1)..., after) { out.append("\(i)\t\(clean(c.japanese))") }
        }

        // 同时段弹幕：去重计数，太多时均匀抽样
        let t0 = doc.cues[a - 1].start - 5, t1 = doc.cues[b - 1].end + 10
        var order: [String] = []
        var first: [String: Seconds] = [:]
        var count: [String: Int] = [:]
        for m in stream.chat where m.time >= t0 && m.time <= t1 {
            let text = clean(LiveChat.stripEmoji(m.text))
            guard !text.isEmpty else { continue }
            if count[text] == nil { order.append(text); first[text] = m.time }
            count[text, default: 0] += 1
        }
        if !order.isEmpty {
            let pick: [String]
            if order.count <= chatLimit { pick = order } else {
                // 重复多的（大家都在刷的梗）先留，再按时间均匀补
                let top = Set(order.sorted { count[$0]! > count[$1]! }.prefix(chatLimit / 4))
                let step = Double(order.count) / Double(chatLimit - top.count)
                var even = Set<String>()
                var x = 0.0
                while Int(x) < order.count, even.count < chatLimit - top.count { even.insert(order[Int(x)]); x += step }
                pick = order.filter { top.contains($0) || even.contains($0) }
            }
            out.append("")
            out.append("## 同时段弹幕（\(pick.count)/\(order.count) 种，×N = 刷了 N 次；看梗和大家在反应什么）")
            for t in pick { out.append("\(TimeFormat.hms(first[t]!)) \(t)\(count[t]! > 1 ? " ×\(count[t]!)" : "")") }
        }

        out.append("")
        out.append("## 写回（\(todo) 句要写）")
        out.append("""
        每行「编号<TAB>中文」，只写状态为「空」或「草稿」的；不用逗号 用空格断开，句尾不加句号；按行对齐着翻（ASR 把一句话拆成几行时，中文也拆到对应几行，别全塞进第一行）；\
        语气词、没意义的「はい」「えー」可以留空不写。日语明显听错的，用 --ja 另写一份日语校对。
        """)
        out.append("```bash")
        out.append("\(command) subs set \(stream.id) \(seg.id) <<'EOF'")
        out.append("\(a)\t…")
        out.append("EOF")
        out.append("```")
        return out.joined(separator: "\n")
    }

    // MARK: Alma 任务计划

    /// `alma plan set --file -` 吃的任务图：每块一个任务，块里每段一个翻译工作项，最后一个审校。
    public struct Plan: Encodable, Sendable {
        public struct Task: Encodable, Sendable {
            public let id: String
            public let title: String
            public let description: String
            public let acceptance: [String]
            public let blocks: [Block]
        }
        public struct Block: Encodable, Sendable {
            public let id: String
            public let type: String
            public let title: String
            public let instructions: String
            public let deps: [String]?
            public let maxReviewCycles: Int?
        }
        public let title: String
        public let goal: String
        public let tasks: [Task]
    }

    /// `docs`：要翻的块和它们的字幕（没有字幕文件的先生成初稿再传进来）。`cli` 是 clipkit 的绝对路径，`root` 是项目根。
    public static func plan(stream: StreamData, blocks: [(CutSegment, SubtitleDoc)], size: Int, cli: String, root: String,
                            passes: Int = 0, scanners: Int = 2) -> Plan {
        let tasks = blocks.compactMap { seg, doc -> Plan.Task? in
            let parts = chunks(doc, size: size).filter { r in
                r.contains { i in !doc.cues[i - 1].isTranslated || doc.cues[i - 1].isDraft }
            }
            guard !parts.isEmpty else { return nil }
            let work = parts.enumerated().map { k, r in
                Plan.Block(id: "P\(k + 1)", type: "implementation", title: "翻译 \(seg.id) 第 \(r.lowerBound)–\(r.upperBound) 句",
                           instructions: """
                           cd \(root)
                           \(cli) subs pack \(stream.id) \(seg.id) --from \(r.lowerBound) --to \(r.upperBound)
                           读包里的前文、弹幕和术语表，把状态为「空」或「草稿」的句子译成中文，照包末尾的命令用 subs set 写回（写之前别隔太久：编号可能因为用户在 app 里加删句子而变，隔久了就重新 pack）。
                           不要加 --overwrite，不要改「定稿」的句子，不要碰这个范围以外的编号。
                           报告里写：写了几句；拿不准的句子（编号 + 原因：听错、梗、称呼）；新定下的固定译法。
                           """, deps: nil, maxReviewCycles: nil)
            }
            // 滚窗扫描：每轮几个扫描员同时领窗口，下一轮等上一轮全部扫完
            var scans: [Plan.Block] = []
            var prev = work.map(\.id)
            for p in Swift.stride(from: 1, through: passes, by: 1) {
                let mine = (1...max(1, scanners)).map { k in
                    Plan.Block(id: "S\(p)-\(k)", type: "implementation", title: "扫描 \(seg.id) 第 \(p) 轮 · \(k) 号",
                               instructions: """
                               cd \(root)
                               \(cli) subs review \(stream.id) \(seg.id) --pass \(p) --agent s\(p)-\(k)
                               照扫描包里「怎么扫」「写回」做：改草稿用 subs set，每处改动 / 问题 / 查证用 subs note 记下，扫完一个窗口 --done，再领下一个，直到提示这一轮扫完了。别的扫描员在同时领窗口，认领是互斥的，不会重复。
                               拿不准的专有名词、梗联网查，查到的记「查证」笔记带来源，固定译法加进 glossary.md。
                               报告里写：扫了哪些窗口、改了几句、留给用户的问题、查证了什么。
                               """, deps: prev, maxReviewCycles: nil)
                }
                scans += mine
                prev = mine.map(\.id)
            }
            let review = Plan.Block(id: "R", type: "review", title: "审校 \(seg.id)",
                                    instructions: """
                                    cd \(root)
                                    \(cli) subs pack \(stream.id) \(seg.id) --from 1 --to \(doc.cues.count) --chat 0
                                    通读整块的草稿：前后称呼 / 术语是否一致（对照 glossary.md）、有没有漏译或把整句塞进一行、语气是否像直播口语。
                                    只判断、列出问题（编号 + 怎么改），不要自己改；没问题就 passed。人最后在 app 里过一遍「待审」才算定稿。
                                    \(cli) subs notes \(stream.id) \(seg.id)   # 扫描留下的笔记
                                    """, deps: prev, maxReviewCycles: 2)
            return Plan.Task(id: seg.id, title: "\(seg.id)「\(seg.title)」", description:
                                "\(stream.info.title) · 块 \(seg.id) \(TimeFormat.hms(seg.start))–\(TimeFormat.hms(seg.end)) · \(doc.cues.count) 句。写进去的是草稿（app 里靛蓝色、「待审 N」），用户确认后才算定稿。",
                             acceptance: ["范围内状态为「空」的日语句子都有中文草稿（纯语气词可以留空）",
                                          "没有改动「定稿」的句子", "称呼和术语与 glossary.md 一致"],
                             blocks: work + scans + [review])
        }
        return Plan(title: "翻译 \(stream.id)「\(stream.info.title)」",
                    goal: "割点表里要翻的块都有中文草稿，等用户在 ClipKit 里审", tasks: tasks)
    }
}

extension Translation {
    /// 术语表的一条：日语写法（几种）→ 中文译法（几种）
    public struct Term: Sendable, Equatable {
        public let ja: [String]
        public let zh: [String]
    }

    /// 读 glossary.md 里「日语 → 中文（说明）」的行；日语用 ／ 或 / 分隔几种写法，中文用 、或 ／ 分隔几种可接受的译法
    public static func terms(_ glossary: String) -> [Term] {
        glossary.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: "→")
            guard parts.count == 2 else { return nil }
            func split(_ s: String) -> [String] {
                s.components(separatedBy: CharacterSet(charactersIn: "／/、"))
                    .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "-*・ ")) }
                    .filter { !$0.isEmpty }
            }
            // 说明在全角 / 半角括号里，去掉
            let zh = parts[1].replacingOccurrences(of: #"[（(].*$"#, with: "", options: .regularExpression)
            let ja = split(parts[0]), z = split(zh)
            return ja.isEmpty || z.isEmpty ? nil : Term(ja: ja, zh: z)
        }
    }

    /// 写回之后自查（只看这次写的句子）：句尾句号、标点叠在一起、行太长、没照术语表译。返回给 agent 看的提示。
    public static func lint(_ numbers: [Int], doc: SubtitleDoc, glossary: String?, maxLength: Int = 24) -> [String] {
        let terms = glossary.map(terms) ?? []
        var out: [String] = []
        var period: [Int] = [], doubled: [Int] = [], long: [Int] = [], comma: [Int] = []
        for n in numbers.sorted() where n >= 1 && n <= doc.cues.count {
            let c = doc.cues[n - 1]
            let zh = c.zh.trimmingCharacters(in: .whitespaces)
            guard !zh.isEmpty else { continue }
            if zh.hasSuffix("。") || zh.hasSuffix("．") { period.append(n) }
            if zh.range(of: #"[。，、！？…—][。，、]"#, options: .regularExpression) != nil { doubled.append(n) }
            if zh.count > maxLength { long.append(n) }
            if zh.contains("，") || zh.contains(",") { comma.append(n) }
            for t in terms where t.ja.contains(where: { c.japanese.contains($0) }) && !t.zh.contains(where: { zh.contains($0) }) {
                out.append("\(n)：日语有「\(t.ja.first { c.japanese.contains($0) }!)」，术语表译作「\(t.zh.joined(separator: "、"))」，这里写的是「\(zh)」")
            }
        }
        func list(_ ns: [Int]) -> String { ns.map(String.init).joined(separator: " ") }
        if !period.isEmpty { out.insert("句尾有句号（规范是不加）：\(list(period))", at: 0) }
        if !comma.isEmpty { out.insert("有逗号（规范是不用逗号 用空格断开）：\(list(comma))", at: 0) }
        if !doubled.isEmpty { out.insert("标点叠在一起（如「——。」）：\(list(doubled))", at: 0) }
        if !long.isEmpty { out.insert("超过 \(maxLength) 字，字幕一眼读不完，看能不能拆到相邻的行或说短：\(list(long))", at: 0) }
        return out
    }
}
