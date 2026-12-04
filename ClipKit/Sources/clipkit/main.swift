import ArgumentParser
import ClipCore
import Foundation

@main
struct ClipKitCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clipkit",
        abstract: "直播切片工作台：侦察、摘要、窗口。所有命令加 --json 输出给 agent 的格式。",
        subcommands: [Add.self, ImportCookies.self, ASR.self, Embed.self, Search.self, CutCommand.self, Subs.self, AlmaCommand.self, List.self, Digest.self, Window.self, Peaks.self, TriageCommand.self, ScanCommand.self, CommentsCommand.self, LoudnessCommand.self, ResolveCommand.self, YtdlpCommand.self]
    )
}

struct Common: ParsableArguments {
    @Option(help: "项目根目录（含 streams/）。默认从当前目录往上找。")
    var root: String?

    @Flag(help: "输出 JSON")
    var json = false

    var library: Library {
        root.map { Library(root: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) } ?? .locate()
    }
}

func emit<T: Encodable>(_ value: T) throws {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try enc.encode(value), as: UTF8.self))
}

func seconds(_ s: String) throws -> Seconds {
    guard let t = TimeFormat.parse(s) else { throw ValidationError("时间格式不对：\(s)（例：1:23:45、83:45、5025）") }
    return t
}

// MARK: - list

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "列出已侦察的场次")
    @OptionGroup var common: Common

    struct Row: Encodable {
        let id: String, title: String, duration: Double, transcript: String, cues: Int, chat: Int, heat: Bool, peaks: [String]
    }

    func run() throws {
        let lib = common.library
        let rows = try lib.streamIDs().map { id -> Row in
            let s = try lib.load(id)
            let sig = Signals.compute(s, loudness: Loudness.load(from: s.dir))
            return Row(id: id, title: s.info.title, duration: s.duration, transcript: s.transcriptSource.rawValue,
                       cues: s.transcript.count, chat: s.chat.count, heat: sig.hasHeat,
                       peaks: sig.peaks(top: 3).map { TimeFormat.hm($0.start) })
        }
        if common.json { return try emit(rows) }
        for r in rows {
            print("\(r.id)  \(TimeFormat.hms(r.duration))  \(r.transcript)/\(r.cues)  chat \(r.chat)  peaks \(r.peaks.joined(separator: " "))  \(r.title)")
        }
    }
}

// MARK: - digest

struct Digest: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "分层摘要：L0 场次卡片 / L1 分段概览")
    @OptionGroup var common: Common
    @Argument(help: "视频 ID") var id: String
    @Option(help: "层级：0 = 场次卡片，1 = 分段概览") var layer = 1
    @Option(help: "token 预算（L1）") var budget = 3000
    @Option(help: "L1 每行合并几分钟") var step = 5

    struct Out: Encodable { let id: String, layer: Int, tokens: Int, budget: Int?, text: String }

    func run() throws {
        let d = ClipCore.Digest(stream: try common.library.load(id))
        let text = layer == 0 ? d.card() : d.overview(budget: budget, step: step)
        let tokens = TokenEstimate.of(text)
        if common.json { return try emit(Out(id: id, layer: layer, tokens: tokens, budget: layer == 0 ? nil : budget, text: text)) }
        print(text)
        FileHandle.standardError.write(Data("≈\(tokens) tokens\n".utf8))
    }
}

// MARK: - window

struct Window: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "L2 窗口：某时刻前后的台词 + 弹幕原文")
    @OptionGroup var common: Common
    @Argument(help: "视频 ID") var id: String
    @Argument(help: "中心时刻，如 2:26:40") var at: String
    @Option(help: "前后各多少秒") var radius: Double = 90
    @Option(help: "token 预算") var budget = 1500

    struct Out: Encodable { let id: String, at: Double, radius: Double, tokens: Int, text: String }

    func run() throws {
        let t = try seconds(at)
        let text = ClipCore.Digest(stream: try common.library.load(id)).window(at: t, radius: radius, budget: budget)
        if common.json { return try emit(Out(id: id, at: t, radius: radius, tokens: TokenEstimate.of(text), text: text)) }
        print(text)
    }
}

// MARK: - peaks

struct Peaks: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "候选高光（综合分排序）")
    @OptionGroup var common: Common
    @Argument(help: "视频 ID") var id: String
    @Option(help: "列出几个") var top = 10

    struct Out: Encodable { let start: Double, end: Double, score: Double, label: String, why: String, block: String? }

    func run() throws {
        let s = try common.library.load(id)
        let sig = Signals.compute(s, loudness: Loudness.load(from: s.dir))
        let segs = Cut.load(from: s.dir)?.segments ?? []
        let out = sig.peaks(top: top).map { p -> Out in
            let ms = sig.minutes[p.first...min(p.last, sig.minutes.count - 1)]
            var why: [String] = []
            if let m = ms.map(\.chat).max(), m > 0 { why.append("弹幕 \(m)/分") }
            if let m = ms.map({ $0.reactions[.laugh] ?? 0 }).max(), m > 0 { why.append("笑 \(m)") }
            if let m = ms.map(\.loud).max(), m >= 15 { why.append("声 +\(Int(m)) dB") }
            if let m = ms.map(\.paid).max(), m > 0 { why.append("SC \(m)") }
            let hit = segs.first { $0.start < p.end && p.start < $0.end }?.id
            return Out(start: p.start, end: p.end, score: (p.score * 10).rounded() / 10,
                       label: "\(TimeFormat.hms(p.start))–\(TimeFormat.hms(p.end))", why: why.joined(separator: " · "), block: hit)
        }
        if common.json { return try emit(out) }
        for (i, p) in out.enumerated() {
            print(String(format: "%2d. %@  %+.1f  ", i + 1, p.label, p.score) + p.why + (p.block.map { "  ← 已在块 \($0)" } ?? ""))
        }
    }
}

// MARK: - add

struct Add: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "侦察一场直播：下载元数据、日语字幕、聊天回放到 streams/<ID>/src/")
    @OptionGroup var common: Common
    @Argument(help: "直播链接或视频 ID") var url: String
    @Flag(help: "不下载聊天回放") var noChat = false
    @Flag(help: "顺便抓评论（热门前 3000 条，纯文字），给 triage 用") var comments = false

    struct Out: Encodable { let id: String, title: String, duration: Double, transcript: String, chat: Int, peaks: [String] }

    func run() throws {
        let lib = common.library
        let quiet = common.json
        let id = try Sidecar(library: lib).scout(url: url, chat: !noChat) { line in
            if !quiet, line.hasPrefix("[info]") || line.hasPrefix("ERROR") { FileHandle.standardError.write(Data((line + "\n").utf8)) }
        }
        if comments {
            try Sidecar(library: lib).fetchComments(id: id) { line in
                if !quiet, line.hasPrefix("[youtube]") && line.contains("omment") { FileHandle.standardError.write(Data((line + "\n").utf8)) }
            }
        }
        let s = try lib.load(id)
        let peaks = Signals.compute(s, loudness: Loudness.load(from: s.dir)).peaks(top: 5).map { TimeFormat.hm($0.start) }
        let out = Out(id: id, title: s.info.title, duration: s.duration, transcript: s.transcriptSource.rawValue, chat: s.chat.count, peaks: peaks)
        if common.json { return try emit(out) }
        print("\(id)  \(TimeFormat.hms(s.duration))  \(s.transcriptSource.rawValue)/\(s.transcript.count)  chat \(s.chat.count)  peaks \(peaks.joined(separator: " "))")
        print(s.info.title)
        if s.transcriptSource == .none { print("没有日语字幕：用 asr_full.py 整场转写，或过几小时再跑一次") }
    }
}

// MARK: - cookies

struct ImportCookies: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cookies", abstract: "导入浏览器扩展导出的 cookies.txt，只保留 YouTube 的行")
    @OptionGroup var common: Common
    @Argument(help: "导出的 cookies 文件") var file: String

    func run() throws {
        let lib = common.library
        let src = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
        let r = try Cookies.importNetscape(from: src, to: Sidecar(library: lib).cookies)
        print("保留 \(r.kept) 行 YouTube cookie，丢弃 \(r.dropped) 行其他网站。原文件可以删了：\(src.path)")
    }
}

// MARK: - asr

struct ASR: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "转写：默认整场（可断点续跑）；给 --from/--to 只转一段",
        discussion: "--json 时逐行输出进度 JSON：{\"stage\",\"fraction\",\"detail\"}")
    @OptionGroup var common: Common
    @Argument(help: "视频 ID") var id: String
    @Option(help: "起点，如 2:12:00") var from: String?
    @Option(help: "终点，如 2:23:00") var to: String?

    @Flag(help: "只列出要转写的段（已转过的跳过）和每段从哪来：本地切 / 下载，不转") var plan = false
    @Flag(help: "转写割点表里的块（只补没转过的；和 --blocks 一起用只转那几块）") var cut = false
    @Option(help: "和 --cut 一起：只转这几块，逗号分隔") var blocks: String?

    struct Line: Encodable { let stage: String, fraction: Double?, detail: String }

    func run() throws {
        let want = blocks.map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } } ?? []
        if plan {
            let s = try common.library.load(id)
            let a = try from.map(seconds) ?? 0, b = try to.map(seconds) ?? s.duration
            var ranges = [a...b]
            if cut {
                guard let c = Cut.load(from: s.dir) else { throw ValidationError("这场还没有割点表") }
                ranges = ASRPlan.blockRanges(want.isEmpty ? c.enabled : c.segments.filter { want.contains($0.id) })
            }
            let pieces = ASRPlan.make(stream: s, ranges: ranges)
            if pieces.isEmpty { print(cut ? "剪辑里的块都转写过了" : "\(TimeFormat.hms(a))–\(TimeFormat.hms(b)) 都转写过了"); return }
            var dl: Seconds = 0
            for p in pieces {
                let d = p.range.upperBound - p.range.lowerBound
                if p.local == nil { dl += d }
                print("\(TimeFormat.hms(p.range.lowerBound))–\(TimeFormat.hms(p.range.upperBound))  \(TimeFormat.hms(d))  "
                      + (p.local.map { "本地切：\($0.lastPathComponent)" } ?? "下载"))
            }
            print("共 \(pieces.count) 段；要下载的音频 \(TimeFormat.hms(dl))（约 \(String(format: "%.1f", dl * 128 / 8 / 1024)) MB）")
            return
        }
        let job: JobKind
        if cut { job = .asrCut(id: id, blocks: want) } else { switch (from, to) {
        case let (a?, b?): job = .asrRange(id: id, from: try seconds(a), to: try seconds(b))
        case (nil, nil): job = .asrFull(id: id)
        default: throw ValidationError("--from 和 --to 要一起给")
        } }
        let json = common.json
        let t0 = Date()
        try Sidecar(library: common.library).run(job) { p in
            if json {
                let enc = JSONEncoder()
                if let d = try? enc.encode(Line(stage: p.stage, fraction: p.fraction, detail: p.detail)) { print(String(decoding: d, as: UTF8.self)); fflush(stdout) }
            } else {
                let pct = p.fraction.map { String(format: "%3.0f%%", $0 * 100) } ?? "  … "
                FileHandle.standardError.write(Data("\u{1B}[2K\r\(pct)  \(p.stage)  \(p.detail)".utf8))
            }
        }
        if !json { FileHandle.standardError.write(Data("\n完成，用时 \(Int(Date().timeIntervalSince(t0))) 秒\n".utf8)) }
    }
}

// MARK: - embed / search

struct Embed: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "逐分钟嵌入台词（缓存到 embeddings.f16），输出话题分段")
    @OptionGroup var common: Common
    @Argument(help: "视频 ID") var id: String
    @Flag(help: "忽略缓存重算") var force = false

    struct Out: Encodable { let id: String, minutes: Int, chapters: [String], seconds: Double }

    func run() throws {
        let s = try common.library.load(id)
        let t0 = Date()
        if force { try? FileManager.default.removeItem(at: s.dir.appendingPathComponent("embeddings.json")) }
        let idx = try EmbeddingIndex.cached(for: s) { p in
            if !common.json { FileHandle.standardError.write(Data("\u{1B}[2K\r嵌入 \(Int(p * 100))%".utf8)) }
        }
        let chapters = idx.boundaries().map { TimeFormat.hm(Double($0) * 60) }
        let out = Out(id: id, minutes: idx.minutes.compactMap { $0 }.count, chapters: chapters, seconds: Date().timeIntervalSince(t0))
        if common.json { return try emit(out) }
        FileHandle.standardError.write(Data("\n".utf8))
        print("\(out.minutes) 分钟有台词 · 用时 \(String(format: "%.1f", out.seconds)) 秒")
        print("话题断点：\(chapters.joined(separator: "  "))")
    }
}

struct Search: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "按语义搜台词（需要先 embed，没有会自动算）")
    @OptionGroup var common: Common
    @Argument(help: "视频 ID") var id: String
    @Argument(help: "要找的内容，日语效果最好") var query: String
    @Option(help: "返回几条") var top = 6

    struct Hit: Encodable { let at: String, score: Double, semantic: Double, lexical: Double, said: String }

    func run() throws {
        let s = try common.library.load(id)
        let idx = try EmbeddingIndex.cached(for: s)
        let d = ClipCore.Digest(stream: s)
        let r = { (x: Double) in (x * 1000).rounded() / 1000 }
        let hits = HybridSearch(stream: s, index: idx).search(query, k: top).map { h in
            Hit(at: TimeFormat.hms(Double(h.minute) * 60), score: r(h.score), semantic: r(h.semantic), lexical: r(h.lexical),
                said: String(d.text(in: Double(h.minute) * 60, Double(h.minute + 1) * 60).prefix(56)))
        }
        if common.json { return try emit(hits) }
        for h in hits { print("\(h.at)  \(String(format: "%.2f", h.score)) (语义 \(String(format: "%.2f", h.semantic)) 词面 \(String(format: "%.2f", h.lexical)))  \(h.said)") }
    }
}

// MARK: - cut

struct CutCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cut", abstract: "割点表：导入、查看、增删、下载素材、导出达芬奇时间线",
        subcommands: [Show.self, Import.self, AddSeg.self, SetSeg.self, Gaps.self, Toggle.self, Fetch.self, Export.self, Refresh.self], defaultSubcommand: Show.self)

    static func load(_ common: Common, _ id: String) throws -> (StreamData, Cut) {
        let s = try common.library.load(id)
        return (s, Cut.load(from: s.dir) ?? Cut(streamID: id, title: AppTitle.short(s.info.title)))
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "显示割点表（--json 给 agent）")
        @OptionGroup var common: Common
        @Argument var id: String
        func run() throws {
            let (s, cut) = try CutCommand.load(common, id)
            if common.json { return try emit(cut) }
            print(cut.markdown())
            let est = Speech.estimate(cut, stream: s)
            print("紧缩空档后约 \(TimeFormat.hms(est))（每块的阈值见 cut gaps）")
            for seg in cut.enabled {
                let g = Tighten.gaps(in: seg, transcript: Speech.cues(for: seg, stream: s))
                let t = seg.tightening
                print("  \(seg.id) \(TimeFormat.hms(seg.duration)) → \(TimeFormat.hms(Speech.estimate(seg, stream: s)))  空档 \(g.count) 处（≥\(fmt(t.minGap)) 秒，留 \(fmt(t.pad))）")
            }
        }
    }

    struct Import: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "从手写的 cut.md 表格导入（原文件另存为 cut.draft.md）")
        @OptionGroup var common: Common
        @Argument var id: String
        @Argument(help: "默认 streams/<ID>/cut.md") var file: String?
        func run() throws {
            let s = try common.library.load(id)
            let src = file.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? s.dir.appendingPathComponent("cut.md")
            let text = try String(contentsOf: src, encoding: .utf8)
            let cut = ClipCore.Cut.importMarkdown(text, streamID: id, title: AppTitle.short(s.info.title))
            guard !cut.segments.isEmpty else { throw ValidationError("表格里没有找到「起 | 止」两列时间") }
            if src.lastPathComponent == "cut.md" {
                try? text.write(to: s.dir.appendingPathComponent("cut.draft.md"), atomically: true, encoding: .utf8)
            }
            try cut.save(to: s.dir)
            print("导入 \(cut.segments.count) 段，成片 \(TimeFormat.hms(cut.total))")
        }
    }

    struct AddSeg: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "add", abstract: "加一段")
        @OptionGroup var common: Common
        @Argument var id: String
        @Argument var from: String
        @Argument var to: String
        @Argument var title: String
        @Option var note = ""
        func run() throws {
            var (s, cut) = try CutCommand.load(common, id)
            let seg = cut.add(start: try seconds(from), end: try seconds(to), title: title, note: note)
            try cut.save(to: s.dir)
            print("加入 \(seg.id)：\(TimeFormat.hms(seg.start))–\(TimeFormat.hms(seg.end))，成片 \(TimeFormat.hms(cut.total))")
        }
    }

    struct SetSeg: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "set", abstract: "改某一块：入出点、标题、备注（只改给了的项），如 set <ID> B --start 34:43 --title …")
        @OptionGroup var common: Common
        @Argument var id: String
        @Argument var seg: String
        @Option(help: "入点，如 34:43") var start: String?
        @Option(help: "出点") var end: String?
        @Option var title: String?
        @Option(help: "整条备注（会替换原来的）") var note: String?
        @Option(help: "在备注末尾追加一条（用 · 隔开）") var addNote: String?
        func run() throws {
            var (s, cut) = try CutCommand.load(common, id)
            guard let i = cut.segments.firstIndex(where: { $0.id == seg }) else { throw ValidationError("割点表里没有 \(seg)") }
            var g = cut.segments[i]
            if let start { g.start = try seconds(start) }
            if let end { g.end = try seconds(end) }
            guard g.end > g.start else { throw ValidationError("出点要晚于入点") }
            if let d = s.info.duration, g.end > d + 1 { throw ValidationError("出点超过整场长度 \(TimeFormat.hms(d))") }
            if let title { g.title = title }
            if let note { g.note = note }
            if let addNote, !addNote.isEmpty { g.note = g.note.isEmpty ? addNote : g.note + " · " + addNote }
            guard g != cut.segments[i] else { print("没有变化"); return }
            let old = cut.segments[i]
            cut.segments[i] = g
            try cut.save(to: s.dir)
            if old.start != g.start || old.end != g.end {
                print("\(seg)：\(TimeFormat.hms(old.start))–\(TimeFormat.hms(old.end)) → \(TimeFormat.hms(g.start))–\(TimeFormat.hms(g.end))（素材不够的话 cut fetch 补）")
            }
            print("\(seg) 已更新，成片 \(TimeFormat.hms(cut.total))")
        }
    }

    struct Gaps: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: """
            自动切空档的阈值：不带选项列出每块的设置和紧缩后长度；带 --min-gap / --pad 改（不写块名就改所有块），--reset 回到默认（≥4 秒算空档，两头各留 0.5 秒）。            改完 app、预览、导出马上照新的算；已经送进达芬奇的时间线要重送（cut refresh 只换字幕）
            """)
        @OptionGroup var common: Common
        @Argument var id: String
        @Argument(help: "哪几块；不写就是所有块") var segs: [String] = []
        @Option(help: "连续多少秒没台词算空档（1–30）") var minGap: Double?
        @Option(help: "切的时候两头各留多少秒（0–2）") var pad: Double?
        @Flag(help: "回到默认") var reset = false
        func run() throws {
            var (s, cut) = try CutCommand.load(common, id)
            if let bad = segs.first(where: { g in !cut.segments.contains { $0.id == g } }) { throw ValidationError("割点表里没有 \(bad)") }
            let pick = { (g: CutSegment) in segs.isEmpty || segs.contains(g.id) }
            if reset || minGap != nil || pad != nil {
                for i in cut.segments.indices where pick(cut.segments[i]) {
                    if reset { cut.segments[i].tighten = nil; continue }
                    var t = cut.segments[i].tightening
                    if let minGap { t.minGap = minGap }
                    if let pad { t.pad = pad }
                    t = t.clamped()
                    cut.segments[i].tighten = t == .standard ? nil : t
                }
                try cut.save(to: s.dir)
            }
            struct Row: Encodable { let block: String, minGap: Double, pad: Double, custom: Bool, gaps: Int, duration: Double, estimate: Double }
            let rows = cut.segments.filter(pick).map { g in
                Row(block: g.id, minGap: g.tightening.minGap, pad: g.tightening.pad, custom: g.tighten != nil,
                    gaps: Tighten.removals(g, transcript: Speech.cues(for: g, stream: s)).filter { $0.kind == .gap }.count,
                    duration: g.duration, estimate: Speech.estimate(g, stream: s))
            }
            if common.json { return try emit(rows) }
            for r in rows {
                print("\(r.block)  空档 ≥\(fmt(r.minGap)) 秒 两头留 \(fmt(r.pad)) 秒\(r.custom ? "" : "（默认）")  切 \(r.gaps) 处  \(TimeFormat.hms(r.duration)) → \(TimeFormat.hms(r.estimate))")
            }
            print("成片紧缩后约 \(TimeFormat.hms(Speech.estimate(cut, stream: s)))")
        }
    }

    struct Toggle: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "启用/停用某几段，如 toggle <ID> F G")
        @OptionGroup var common: Common
        @Argument var id: String
        @Argument var segs: [String]
        func run() throws {
            var (s, cut) = try CutCommand.load(common, id)
            for k in segs { if let i = cut.segments.firstIndex(where: { $0.id == k }) { cut.segments[i].enabled.toggle() } }
            try cut.save(to: s.dir)
            print("成片 \(TimeFormat.hms(cut.total))（\(cut.enabled.count) 段）")
        }
    }

    struct Fetch: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "下载割点表要用的片段（前后各留 5 秒，相邻段合并）")
        @OptionGroup var common: Common
        @Argument var id: String
        @Flag(help: "只显示计划，不下载") var dryRun = false
        func run() throws {
            let (s, cut) = try CutCommand.load(common, id)
            if dryRun {
                let plan = DownloadPlan.make(cut: cut, manifest: MediaManifest.load(from: s.dir), duration: s.duration)
                for r in plan.ranges { print("\(TimeFormat.hms(r.start))–\(TimeFormat.hms(r.end))  \(r.ids.joined(separator: " "))") }
                print("共 \(plan.ranges.count) 个文件，约 \(TimeFormat.hms(plan.ranges.reduce(0) { $0 + $1.end - $1.start }))")
                return
            }
            try Sidecar(library: common.library).run(.fetchCut(id: id)) { p in
                FileHandle.standardError.write(Data("\u{1B}[2K\r\(p.fraction.map { String(format: "%3.0f%%", $0 * 100) } ?? "  … ")  \(p.stage)  \(p.detail)".utf8))
            }
            FileHandle.standardError.write(Data("\n".utf8))
        }
    }

    struct Export: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "导出达芬奇时间线：完整版 <ID>_cut 和紧缩版 <ID>_cut_tight（各带 .fcpxml / .srt / .both.srt）")
        @OptionGroup var common: Common
        @Argument var id: String
        @Flag(name: .long, help: "导出后直接送进达芬奇当前打开的项目（时间线 + 标记 + 字幕轨）；要达芬奇 Studio 开着、外部脚本 = 本地")
        var resolve = false
        @Option(name: .long, help: "只送一版：full / tight（默认两版都送）")
        var only: String?
        @Option(name: .long, help: "字幕：zh（中文，没翻译的显示日语）/ both（一轨，每句中日两行）/ tracks（两条视频轨：V2 日语、V3 中文，每句一个 Text+；第一次要把 Text+ 拖进媒体池当模板）")
        var subs: ResolveBridge.SubtitleMode = .zh
        func run() throws {
            let (s, cut) = try CutCommand.load(common, id)
            let r = try ResolveExport.write(cut: cut, stream: s)
            struct Out: Encodable {
                let clips: Int; let duration: Double; let tightDuration: Double
                let fcpxml: String; let tightFCPXML: String; let exportDir: String
                var resolve: ResolveBridge.Report?
            }
            var out = Out(clips: r.clips, duration: r.duration, tightDuration: r.tightDuration, fcpxml: r.fcpxml.path,
                          tightFCPXML: r.tightFCPXML.path, exportDir: r.fcpxml.deletingLastPathComponent().path)
            if !common.json {
                print("\(r.clips) 块 · 完整 \(TimeFormat.hms(r.duration)) · 紧缩 \(TimeFormat.hms(r.tightDuration))")
                print(r.fcpxml.path)
                print(r.tightFCPXML.path)
            }
            guard resolve else { if common.json { try emit(out) }; return }
            let items = ResolveBridge.items(r, title: cut.title, full: only != "tight", tight: only != "full", subs: subs)
            let fps = MediaManifest.load(from: s.dir).files.first?.fps ?? 60
            let json = common.json
            let rep = try ResolveBridge.send(items, fps: fps, folder: "ClipKit \(s.id)",
                                         template: ResolveBridge.templateCache(common.library)) { line in
                // --json 时过程行走 stderr，stdout 只有一个 JSON
                if json { FileHandle.standardError.write(Data((line + "\n").utf8)) } else { print("  " + line) }
            }
            ResolveBridge.recordSent(rep, items: items, subs: subs, exportDir: r.fcpxml.deletingLastPathComponent())
            if json { out.resolve = rep; try emit(out); return }
            print("已送进达芬奇项目「\(rep.project)」")
            for t in rep.timelines {
                print("  \(t.name)：\(t.clips) 个片段 · \(String(format: "%.2f", t.minutes)) 分 · 标记 \(t.markers)/\(t.markersWanted) · 字幕 \(t.subtitles)/\(t.subtitlesWanted) 条")
            }
        }
    }

    struct Refresh: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "改了字幕之后，只换掉已经送进达芬奇的时间线上的字幕（不新建时间线，视频和你在达芬奇里的改动不动）。默认找这场上次送进当前项目的完整 / 紧缩两条")
        @OptionGroup var common: Common
        @Argument var id: String
        @Option(name: .long, help: "只刷这一条（时间线全名）")
        var timeline: String?
        @Option(name: .long, help: "只刷一版：full / tight")
        var only: String?
        @Option(name: .long, help: "字幕方式：zh / both / tracks；默认按上次送的，或看时间线上现有的")
        var subs: ResolveBridge.SubtitleMode?
        @Flag(name: .long, help: "V1 和现在的割点对不上也照样换（割点改过的话字幕会错位）")
        var force = false
        func run() throws {
            let (s, cut) = try CutCommand.load(common, id)
            let targets = try ResolveBridge.refreshTargets(cut: cut, stream: s, timeline: timeline, version: only, mode: subs)
            let fps = MediaManifest.load(from: s.dir).files.first?.fps ?? 60
            let json = common.json
            let rep = try ResolveBridge.refresh(targets, fps: fps, folder: "ClipKit \(s.id)",
                                                template: ResolveBridge.templateCache(common.library), force: force) { line in
                if json { FileHandle.standardError.write(Data((line + "\n").utf8)) } else { print("  " + line) }
            }
            if json { return try emit(rep) }
            print("达芬奇项目「\(rep.project)」")
            for t in rep.timelines {
                if t.skipped { print("  \(t.name)：跳过（V1 和割点有 \(t.v1Diff) 处对不上）"); continue }
                print("  \(t.name)（\(t.mode)）：原样 \(t.kept) · 改字 \(t.updated) · 新加 \(t.added) · 删掉 \(t.removed) · 现在 \(t.subtitles)/\(t.subtitlesWanted) 句")
            }
        }
    }
}

// MARK: - yt-dlp

struct YtdlpCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ytdlp",
        abstract: "yt-dlp 的版本和升级。YouTube 改了验证时（报「Requested format is not available」、只拿到缩略图）预览和下载会自动升级一次；这里可以手动升、或拿一场试取预览直链")
    @OptionGroup var common: Common
    @Flag(name: .long, help: "现在就升级（不管上次什么时候升过）") var update = false
    @Option(name: .long, help: "拿这场试取 360p 预览直链（失败且是 yt-dlp 过时会自动升级再试）") var check: String?
    func run() throws {
        let sc = Sidecar(library: common.library, browser: ProcessInfo.processInfo.environment["CLIPKIT_COOKIES_FROM_BROWSER"] ?? "chrome")
        print("yt-dlp \(sc.ytdlpVersion ?? "没装")")
        if update { sc.updateYtdlp(force: true) { print("  " + $0) } }
        if let id = check {
            let u = try sc.previewURL(id: id)
            print("预览直链 OK：\(u.host ?? "")")
            print("yt-dlp \(sc.ytdlpVersion ?? "?")")
        }
    }
}

// MARK: - resolve（给 agent 看达芬奇里的结果）

struct ResolveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resolve",
        abstract: "看达芬奇里的结果：status 列出当前项目的时间线和各轨片段数；still 把某一刻存成图片并列出播放头下每条轨的文字。送进去用 cut export --resolve",
        subcommands: [Status.self, StillShot.self], defaultSubcommand: Status.self)

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "当前项目、页面、每条时间线（时长、各视频轨 / 字幕轨片段数、标记数）、Text+ 模板在不在")
        @OptionGroup var common: Common
        func run() throws {
            let st = try ResolveBridge.status(template: ResolveBridge.templateCache(common.library))
            if common.json { return try emit(st) }
            print("项目「\(st.project)」 · 页面 \(st.page)")
            print("Text+ 模板：媒体池里\(st.templateInPool ? "有" : "没有") · 本机缓存\(st.templateCached == true ? "有" : "没有")")
            for t in st.timelines {
                let v = zip(t.video, t.videoNames).enumerated().map { "V\($0.offset + 1)\($0.element.1.isEmpty ? "" : " \($0.element.1)") \($0.element.0)" }
                let sub = t.subtitles.enumerated().map { "ST\($0.offset + 1) \($0.element)" }
                print("\(t.current ? "▶" : " ") \(t.name)  \(String(format: "%.2f", t.minutes)) 分 · \((v + sub).joined(separator: " · ")) · 标记 \(t.markers)")
            }
        }
    }

    struct StillShot: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "still",
            abstract: "切到某条时间线、播放头放到某一刻，存一张图（默认缩到 1280 宽的 JPEG，放在 resolve/stills/），并列出播放头下面每条轨上的片段和文字")
        @OptionGroup var common: Common
        @Option(name: .long, help: "时间线名字，或名字里的一段（要唯一）；不给就用当前时间线")
        var timeline: String?
        @Option(name: .long, help: "从时间线开头算的时刻：秒数或 8:10.5 / 1:02:03；不给就用当前播放头")
        var at: String?
        @Option(name: .long, help: "存到哪；.png 存原尺寸，其他存 1280 宽 JPEG")
        var out: String?
        @Flag(name: .long, help: "只列文字，不存图")
        var noImage = false
        func run() throws {
            let lib = common.library
            let t = try at.map(seconds)
            let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withTime]).replacingOccurrences(of: ":", with: "")
            let final = noImage ? nil : (out.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? lib.root.appendingPathComponent("resolve/stills/still-\(stamp).jpg"))
            let png = final.map { $0.pathExtension.lowercased() == "png" ? $0 : FileManager.default.temporaryDirectory.appendingPathComponent("clipkit-still-\(UUID().uuidString).png") }
            var st = try ResolveBridge.still(timeline: timeline, at: t, out: png)
            if let final, let png, st.path != nil, png != final {
                try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
                p.arguments = ["-Z", "1280", "-s", "format", "jpeg", png.path, "--out", final.path]
                p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                try p.run(); p.waitUntilExit()
                try? FileManager.default.removeItem(at: png)
                st = ResolveBridge.Still(timeline: st.timeline, timecode: st.timecode, at: st.at,
                                         path: p.terminationStatus == 0 ? final.path : nil, layers: st.layers)
            }
            if common.json { return try emit(st) }
            print("\(st.timeline)  \(st.timecode)（\(TimeFormat.hms(st.at))）")
            if let path = st.path { print(path) } else if !noImage { print("（没存下图：达芬奇拒绝导出当前帧）") }
            for l in st.layers {
                let name = l.trackName.isEmpty ? "" : " \(l.trackName)"
                print("  \(l.track)\(name)  \(TimeFormat.hms(l.start))–\(TimeFormat.hms(l.end))  \(l.text.map { $0.replacingOccurrences(of: "\n", with: " / ") } ?? l.clip)")
            }
        }
    }
}

enum AppTitle {
    static func short(_ t: String) -> String {
        let s = t.replacingOccurrences(of: #"【[^】]*】"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? t : s
    }
}

// MARK: - subs

struct Subs: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "字幕：每个割点块一份 subs/<块>.json（ASR 原文 / 日语校对 / 中文）",
        subcommands: [SubsShow.self, SubsSet.self, SubsClear.self, SubsStatus.self, SubsPack.self, SubsReview.self, SubsRegroup.self, SubsAlign.self, SubsRetime.self, SubsNote.self, SubsNotes.self, SubsPlan.self, SubsExport.self, SubsWave.self, SubsSpectro.self], defaultSubcommand: SubsShow.self)
}

struct SubsShow: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "某块的字幕（带编号，subs set 用同一套编号）；没有就生成初稿并保存")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument var block: String
    @Flag(help: "全部列出（默认只列前 40 条）") var all = false
    @Flag(help: "制表符分隔：编号 起 止 日语 中文 状态（草稿 / 定稿 / 空），一行一句，给 agent 翻译用") var tsv = false
    func run() throws {
        let s = try common.library.load(id)
        guard let seg = Cut.load(from: s.dir)?.segments.first(where: { $0.id == block }) else { throw ValidationError("割点表里没有 \(block)") }
        let doc = try subsDoc(s, seg)
        if common.json { return try emit(doc) }
        if tsv {
            func clean(_ t: String) -> String { t.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
            for (i, c) in doc.cues.enumerated() {
                let state = c.isDraft ? "草稿" : (c.isTranslated ? "定稿" : "")
                print("\(i + 1)\t\(TimeFormat.hms(c.start))\t\(TimeFormat.hms(c.end))\t\(clean(c.japanese))\t\(clean(c.zh))\t\(state)")
            }
            return
        }
        let p = doc.progress
        print("\(block) \(seg.title) · \(doc.cues.count) 条 · 校对 \(p.proofread) · 中文 \(p.translated) · 待审草稿 \(doc.drafts)")
        let shown = all ? doc.cues[...] : doc.cues.prefix(40)
        for (i, c) in shown.enumerated() {
            print("\(String(format: "%3d", i + 1))  \(TimeFormat.hms(c.start))  \(c.japanese)\(c.isTranslated ? "  ｜ \(c.zh)" : "")\(c.isDraft ? "（草稿）" : "")")
        }
        if !all, doc.cues.count > 40 { print("…还有 \(doc.cues.count - 40) 条（--all 看全部，--tsv 给 agent）") }
    }
}

struct SubsSet: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set", abstract: "按编号写中文（或 --ja 日语校对）：每行「编号<TAB>文字」，从文件或标准输入读。写进去的标成草稿，在 app 里改过或回车确认才算定稿；app 2 秒内载入，⌘Z 可撤销")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument var block: String
    @Argument(help: "文件；不给就读标准输入") var file: String?
    @Flag(help: "写日语校对而不是中文") var ja = false
    @Flag(help: "连人写过 / 确认过的句子也覆盖（默认只改空的和自己的草稿）") var overwrite = false
    @Flag(help: "只显示会改什么，不写") var dryRun = false
    func run() throws {
        let s = try common.library.load(id)
        guard var doc = SubtitleDoc.load(s.dir, block: block) else { throw ValidationError("\(block) 还没有字幕，先 clipkit subs show \(id) \(block)") }
        let text: String
        if let file { text = try String(contentsOf: URL(fileURLWithPath: (file as NSString).expandingTildeInPath), encoding: .utf8) }
        else { text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }
        let lines = SubtitleDoc.parseNumbered(text)
        guard !lines.isEmpty else { throw ValidationError("没读到「编号<TAB>文字」格式的行") }
        let r = doc.apply(lines, field: ja ? .ja : .zh, overwrite: overwrite)
        if !dryRun, r.changed > 0 { try doc.save(to: s.dir) }
        let p = doc.progress
        print("\(dryRun ? "会写" : "写了") \(r.changed) 句 · 现在校对 \(p.proofread)/\(doc.cues.count) · 中文 \(p.translated)/\(doc.cues.count) · 待审草稿 \(doc.drafts)")
        if !r.kept.isEmpty { print("人写过 / 确认过，没覆盖（--overwrite 才改）：\(r.kept.map(String.init).joined(separator: " "))") }
        if !r.missing.isEmpty { print("编号超出范围（1–\(doc.cues.count)）：\(r.missing.map(String.init).joined(separator: " "))") }
        if !ja {
            let issues = Translation.lint(lines.map(\.n), doc: doc, glossary: glossary(common.library))
            if !issues.isEmpty {
                print("自查（改好了再 subs set 同样的编号覆盖草稿）：")
                for i in issues { print("  - \(i)") }
            }
        }
    }
}

/// 这台机器上 clipkit 的绝对路径（写进翻译包 / 任务计划，agent 从哪个目录跑都能用）
func clipkitPath(_ lib: Library) -> String {
    let built = lib.root.appendingPathComponent("ClipKit/.build/release/clipkit").path
    if FileManager.default.isExecutableFile(atPath: built) { return built }
    return URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
}

/// 有字幕文件就读，没有就从台词生成初稿并保存（和 subs show 一样）
/// 读的时候也像 app 打开一块那样套用新的 ASR：ASR 覆盖到的时段里，没人动过的句子和只有 agent 草稿的句子换成 ASR（草稿作废，要重翻）
func subsDoc(_ s: StreamData, _ seg: CutSegment) throws -> SubtitleDoc {
    guard var d = SubtitleDoc.load(s.dir, block: seg.id) else {
        let d = SubtitleDoc.draft(stream: s, block: seg); try d.save(to: s.dir); return d
    }
    if let r = try SubAlign.run(&d, stream: s, block: seg) {
        try d.save(to: s.dir)
        print("（\(seg.id) \(r.description)）\n")
    }
    let n = d.adoptASR(from: s, block: seg)
    if n > 0 {
        try d.save(to: s.dir)
        let old = Review.archive(s.dir, block: seg.id)
        print("（\(seg.id) 有新的 ASR：换掉了 \(n) 句 YouTube 底稿，上面的 agent 草稿作废了，句子编号也变了"
              + (old.map { "；旧的扫描记录挪到了 subs/\($0.lastPathComponent)，要重新翻、重新扫" } ?? "") + "）\n")
    }
    return d
}

func glossary(_ lib: Library) -> String? {
    try? String(contentsOf: lib.root.appendingPathComponent("glossary.md"), encoding: .utf8)
}

struct SubsClear: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "clear", abstract: "清掉 agent 草稿（中文和日语校对），人写过 / 确认过的不碰；旧的扫描记录归档。用来让 agent 从头重翻")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument(help: "哪些块；不给就是割点表里所有块") var blocks: [String] = []
    @Flag(help: "只显示会清掉多少，不写") var dryRun = false
    func run() throws {
        let s = try common.library.load(id)
        guard let cut = Cut.load(from: s.dir) else { throw ValidationError("这场还没有割点表") }
        var seen = Set<String>()
        let segs = cut.segments.filter { (blocks.isEmpty || blocks.contains($0.id)) && seen.insert($0.id).inserted }
        if let bad = blocks.first(where: { b in !segs.contains { $0.id == b } }) { throw ValidationError("割点表里没有 \(bad)") }
        for seg in segs {
            guard var doc = SubtitleDoc.load(s.dir, block: seg.id) else { print("\(seg.id)：还没有字幕"); continue }
            var n = 0
            for i in doc.cues.indices where doc.cues[i].isDraft {
                doc.cues[i].zh = ""; doc.cues[i].ja = ""; doc.cues[i].draft = nil; n += 1
            }
            let kept = doc.cues.filter(\.isTranslated).count
            if !dryRun {
                if n > 0 { try doc.save(to: s.dir) }
                let old = Review.archive(s.dir, block: seg.id, reason: "before-clear")
                print("\(seg.id)：清掉 \(n) 句草稿，留下 \(kept) 句人写的" + (old.map { "；扫描记录挪到 subs/\($0.lastPathComponent)" } ?? ""))
            } else {
                print("\(seg.id)：会清掉 \(n) 句草稿，留下 \(kept) 句人写的")
            }
        }
    }
}

struct SubsStatus: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "翻译进度：每块多少句、还要翻几句、待审草稿、已定稿。不给 ID 就列所有有割点表的场次")
    @OptionGroup var common: Common
    @Argument var id: String?
    @Flag(help: "连没放进成片的块也列") var all = false
    func run() throws {
        let lib = common.library
        let ids = id.map { [$0] } ?? ((try? FileManager.default.contentsOfDirectory(atPath: lib.streamsDir.path)) ?? [])
            .filter { FileManager.default.fileExists(atPath: lib.streamsDir.appendingPathComponent("\($0)/cut.json").path) }.sorted()
        var rows: [Translation.BlockStatus] = []
        for i in ids {
            let s = try lib.load(i)
            guard let cut = Cut.load(from: s.dir) else { continue }
            rows += Translation.status(stream: s, cut: cut).filter { all || $0.enabled }
        }
        if common.json { return try emit(rows) }
        var last = ""
        for r in rows {
            if r.stream != last { print("== \(r.stream)"); last = r.stream }
            var drift = ""
            if r.hasSubs, let s = try? lib.load(r.stream), let seg = Cut.load(from: s.dir)?.segments.first(where: { $0.id == r.block }),
               let d = SubtitleDoc.load(s.dir, block: r.block)?.drift(block: seg), d.outside + d.humanOutside > 0 {
                drift = " · ⚠️ 块外 \(d.outside + d.humanOutside) 句（块挪过：打开这块时会自动对齐\(d.humanOutside > 0 ? "，其中 \(d.humanOutside) 句人写过的留着" : "")）"
            }
            var body = r.hasSubs ? "\(r.total) 句 · 要翻 \(r.todo) · 待审 \(r.drafts) · 定稿 \(r.done)" : "还没有字幕（subs pack / show 时生成初稿）"
            if r.hasSubs, let s = try? lib.load(r.stream) {
                let passes = Review.passes(s.dir, block: r.block)
                if passes > 0 {
                    let w = Review.windows(count: r.total)
                    body += " · 扫描 " + (1...passes).map { p -> String in
                        let g = Review.progress(s.dir, block: r.block, pass: p, windows: w)
                        return "第\(p)轮 \(g.done)/\(g.total)" + (g.claimed > 0 ? "（\(g.claimed) 个在扫）" : "")
                    }.joined(separator: " ")
                    switch Regroup.state(s.dir, block: r.block) {
                    case (.done, _): body += " · 重组 ✓"
                    case (.claimed, let who): body += " · 重组中（\(who ?? "?")）"
                    case (.none, _): break
                    }
                    let notes = Review.notes(s.dir, block: r.block)
                    if !notes.isEmpty { body += " · 笔记 \(notes.count)（问题 \(notes.filter { $0.kind == .issue }.count)）" }
                }
            }
            print("  \(r.block)\(r.enabled ? "" : "（不在成片）")  \(r.title.prefix(30))  \(body)\(drift)")
        }
    }
}

struct SubsPack: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pack", abstract: "翻译包：一段字幕的要翻句子 + 前后文 + 同时段弹幕 + 术语表（glossary.md）+ 写回命令，一次给 agent 读完")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument var block: String
    @Option(help: "从第几句（1 起，和 subs set 同一套编号）") var from: Int?
    @Option(help: "到第几句；不给就到这一段结束（按 --size 分段）") var to: Int?
    @Option(help: "不给范围时每段约多少句") var size = 60
    @Option(help: "最多放多少种弹幕（0 = 不放）") var chat = 80
    @Flag(help: "列出这一块的分段（编号范围），不出包") var chunks = false
    @Flag(help: "认领下一段还有空句、没人在翻的（几个翻译工人同时翻一块时用，互斥）") var claim = false
    @Option(help: "认领 / --done 时写的名字") var agent = "agent"
    @Option(help: "把认领的这一段标记为翻完（如 1-60）") var done: String?
    func run() throws {
        let lib = common.library
        let s = try lib.load(id)
        guard let seg = Cut.load(from: s.dir)?.segments.first(where: { $0.id == block }) else { throw ValidationError("割点表里没有 \(block)") }
        let doc = try subsDoc(s, seg)
        let parts = Translation.chunks(doc, size: size)
        if chunks {
            if common.json { return try emit(parts.map { [$0.lowerBound, $0.upperBound] }) }
            for r in parts { print("\(r.lowerBound)-\(r.upperBound)") }
            return
        }
        // 翻译的认领记在扫描记录同一个目录，第 0 轮
        if let done {
            let r = try parseRange(done)
            try Review.markDone(s.dir, block: block, pass: 0, window: r, agent: agent)
            let left = doc.cues.filter { !$0.isTranslated }.count
            print("\(block) \(r.lowerBound)-\(r.upperBound) 翻完 · 这一块还有 \(left) 句空")
            return
        }
        if claim {
            let open = parts.filter { r in r.contains { !doc.cues[$0 - 1].isTranslated } }
            guard let r = try Review.claimNext(s.dir, block: block, pass: 0, windows: open, agent: agent) else {
                let busy = open.filter { Review.state(s.dir, block: block, pass: 0, window: $0) == .claimed }.count
                print(busy > 0 ? "这一块的翻译都领完了（\(busy) 段别人在翻）" : "这一块的翻译都领完了")
                return
            }
            print("认领了 \(block) \(r.lowerBound)-\(r.upperBound)。翻完写回后：\(clipkitPath(lib)) subs pack \(id) \(block) --agent \"\(agent)\" --done \(r.lowerBound)-\(r.upperBound)\n")
            print(Translation.pack(stream: s, seg: seg, doc: doc, from: r.lowerBound, to: r.upperBound, glossary: glossary(lib), chatLimit: chat, command: clipkitPath(lib)))
            return
        }
        // 不给范围：从第一个还有空句 / 草稿的分段开始
        let a = from ?? parts.first { r in r.contains { !doc.cues[$0 - 1].isTranslated || doc.cues[$0 - 1].isDraft } }?.lowerBound ?? 1
        let b = to ?? parts.first { $0.contains(a) }?.upperBound ?? doc.cues.count
        print(Translation.pack(stream: s, seg: seg, doc: doc, from: a, to: b, glossary: glossary(lib), chatLimit: chat, command: clipkitPath(lib)))
    }
}

func parseRange(_ s: String) throws -> ClosedRange<Int> {
    let p = s.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    guard p.count == 2, p[0] >= 1, p[1] >= p[0] else { throw ValidationError("范围要写成 起-止，如 21-50") }
    return p[0]...p[1]
}

struct SubsReview: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "review", abstract: """
        翻译后的滚窗扫描：认领下一个没人扫的窗口（默认 30 句、相邻重叠 10 句），给出扫描包（整场背景、评论、窗口外的中文、机检、之前的笔记、弹幕）。        几个 agent 可以同时跑，认领互斥；--pass 2、3… 是再扫一轮。--done 标记扫完，--progress 看进度
        """)
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument var block: String
    @Option(help: "第几轮") var pass = 1
    @Option(help: "扫描员的名字（写进认领和笔记）") var agent = "agent"
    @Option(help: "每个窗口多少句") var size = 30
    @Option(help: "相邻窗口重叠多少句") var overlap = 10
    @Option(help: "不认领，直接看这个范围（如 21-50）") var window: String?
    @Option(help: "把这个窗口标记为扫完（如 21-50）") var done: String?
    @Flag(help: "列出这一轮每个窗口的状态") var progress = false
    @Option(help: "最多放多少种弹幕") var chat = 60
    func run() throws {
        let lib = common.library
        let s = try lib.load(id)
        guard let seg = Cut.load(from: s.dir)?.segments.first(where: { $0.id == block }) else { throw ValidationError("割点表里没有 \(block)") }
        let doc = try subsDoc(s, seg)
        let windows = Review.windows(count: doc.cues.count, size: size, overlap: overlap)
        if let done {
            let r = try parseRange(done)
            try Review.markDone(s.dir, block: block, pass: pass, window: r, agent: agent)
            let g = Review.progress(s.dir, block: block, pass: pass, windows: windows)
            print("第 \(pass) 轮 \(r.lowerBound)-\(r.upperBound) 扫完 · 这一轮 \(g.done)/\(g.total)" + (g.claimed > 0 ? "，\(g.claimed) 个在扫" : ""))
            return
        }
        if progress {
            let rows = windows.map { (r: $0, state: Review.state(s.dir, block: block, pass: pass, window: $0)) }
            struct Row: Encodable { let from: Int, to: Int, state: String }
            if common.json { return try emit(rows.map { Row(from: $0.r.lowerBound, to: $0.r.upperBound, state: $0.state.rawValue) }) }
            for row in rows { print("\(row.r.lowerBound)-\(row.r.upperBound)\t\(["open": "没人扫", "claimed": "在扫", "done": "扫完"][row.state.rawValue]!)") }
            return
        }
        let r: ClosedRange<Int>
        if let window { r = try parseRange(window) } else {
            guard let got = try Review.claimNext(s.dir, block: block, pass: pass, windows: windows, agent: agent) else {
                let g = Review.progress(s.dir, block: block, pass: pass, windows: windows)
                print(g.claimed > 0
                      ? "第 \(pass) 轮没有空窗口了：\(g.done)/\(g.total) 扫完，\(g.claimed) 个别人在扫（认领超过 30 分钟没扫完会放出来）"
                      : "第 \(pass) 轮扫完了（\(g.total) 个窗口）。要再扫一轮就 --pass \(pass + 1)")
                return
            }
            r = got
        }
        print(Review.pack(stream: s, seg: seg, doc: doc, window: r, pass: pass, agent: agent, glossary: glossary(lib),
                          notes: Review.notes(s.dir, block: block), chatLimit: chat, command: clipkitPath(lib)))
    }
}

struct SubsRegroup: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "regroup", abstract: """
        翻完后重组断句：ASR 把一句话拆碎、两句挤一行时，按一屏读着自然重新分行（合并 / 在日语某处切开 / 中文在相邻行间挪）。--pack 看一段（带时长、空档、能精确切开的位置「｜」）；写回每行「来源<TAB>中文」，来源是 12、12-14、15@切点前的日语、15-16@…
        """)
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument var block: String
    @Argument(help: "重组文件；不给就读标准输入") var file: String?
    @Flag(help: "只看一段，不写") var pack = false
    @Option(help: "--pack 从第几句") var from = 1
    @Option(help: "--pack 看多少句") var size = 60
    @Flag(help: "只显示会怎么改，不写") var dryRun = false
    @Flag(help: "认领这一块的重组（一块同时只能一个人：编号会变），然后出第一段") var claim = false
    @Flag(help: "这一块重组做完了（subs status 里显示「重组 ✓」）") var done = false
    @Option(help: "认领 / --done 时写的名字") var agent = "agent"
    func run() throws {
        let lib = common.library
        let s = try lib.load(id)
        guard let seg = Cut.load(from: s.dir)?.segments.first(where: { $0.id == block }) else { throw ValidationError("割点表里没有 \(block)") }
        if done {
            // 收尾：一闪而过的字幕伸进相邻空档（合并不了的独立短句）
            if var d = SubtitleDoc.load(s.dir, block: block) {
                let n = d.retime()
                if n > 0 { try d.save(to: s.dir) }
                print("\(block) 重组做完了" + (n > 0 ? "（\(n) 句一闪而过的延长到能读完）" : ""))
            }
            try Regroup.finish(s.dir, block: block, agent: agent)
            return
        }
        if claim {
            guard try Regroup.claim(s.dir, block: block, agent: agent) else {
                let (st, who) = Regroup.state(s.dir, block: block)
                print(st == .done ? "\(block) 已经重组过了（\(who ?? "?")），不用再做" : "\(block) 正在被「\(who ?? "?")」重组，别同时做")
                return
            }
        }
        var doc = try subsDoc(s, seg)
        let transcript = s.transcript
        let fragments: Regroup.Fragments = { c in transcript.filter { $0.start >= c.start - 0.01 && $0.start < c.end } }
        func clean(_ t: String) -> String { t.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
        var sus = Regroup.suspects(doc)
        func row(_ i: Int, _ c: SubCue, prev: SubCue?) -> String {
            let gap = prev.map { String(format: "%.1f", c.start - $0.end) } ?? "-"
            let state = c.isDraft ? "草稿" : (c.isTranslated ? "定稿" : "")
            return "\(i + 1)\t\(TimeFormat.hms(c.start))\t\(String(format: "%.1f", c.duration))\t\(gap)\t\(clean(Regroup.marked(c, fragments: fragments(c))))\t\(clean(c.zh))\t\(state)\t\(sus[i + 1] ?? "")"
        }
        if pack || claim {
            let a = max(1, from), b = min(doc.cues.count, a + size - 1)
            guard a <= b else { print("\(block) 只有 \(doc.cues.count) 句"); return }
            print("""
                \(block) 重组 \(a)-\(b) / \(doc.cues.count)
                列：编号 起点 时长(秒) 和上一句的空档(秒) 日语（「｜」= ASR 碎片边界，在这里切时间最准） 中文 状态 机检疑点
                定稿 = 人写过 / 确认过的，不能动。机检只是提示：先看有疑点的行，但没标的也可能要改，标了的也可能不用改。
                这一段机检疑点 \((a...b).filter { sus[$0] != nil }.count) 处；整块 \(sus.count) 处。

                """)
            for i in (a - 1)..<b { print(row(i, doc.cues[i], prev: i > 0 ? doc.cues[i - 1] : nil)) }
            print("""

                写回（只写要改的那几组，没问题的行不用写）：
                \(clipkitPath(lib)) subs regroup \(id) \(block) --agent "\(agent)" <<'EOF'
                12-13\t合成一条的中文
                14@とか言って\t切点之前的中文
                14\t切点之后的中文
                EOF
                \(b < doc.cues.count ? "下一段：\(clipkitPath(lib)) subs regroup \(id) \(block) --pack --from <写完后输出里给的编号；这段没改就是 \(b + 1)>" : "这是最后一段。")
                整块做完：\(clipkitPath(lib)) subs regroup \(id) \(block) --agent "\(agent)" --done
                """)
            return
        }
        if !dryRun, case (.claimed, let who?) = Regroup.state(s.dir, block: block), who != agent {
            throw ValidationError("\(block) 正在被「\(who)」重组，别同时改（编号会变）")
        }
        if !dryRun { _ = try? Regroup.claim(s.dir, block: block, agent: agent) }
        let busy = Review.activeClaims(s.dir, block: block)
        guard busy.isEmpty || dryRun else {
            throw ValidationError("\(block) 还有人在翻 / 在扫（\(busy.joined(separator: " "))）：重组会改句子编号，等他们做完再来")
        }
        let text: String
        if let file { text = try String(contentsOf: URL(fileURLWithPath: (file as NSString).expandingTildeInPath), encoding: .utf8) }
        else { text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }
        let before = doc
        let lines: [Regroup.Line]
        let r: Regroup.Result
        do {
            lines = try Regroup.parse(text)
            guard !lines.isEmpty else { throw ValidationError("没读到「来源<TAB>中文」格式的行") }
            r = try Regroup.apply(lines, to: &doc, fragments: fragments)
        } catch let e as Regroup.Failure { throw ValidationError("没改：\(e.description)") }
        sus = Regroup.suspects(doc)
        if !dryRun {
            try doc.save(to: s.dir)
            try Review.remapNotes(s.dir, block: block, map: r.map)
        }
        let oldN = Set(lines.flatMap { Array($0.first...$0.last) }).count
        print("\(dryRun ? "会把" : "把") \(oldN) 句重组成 \(r.touched.count) 条 · 这一块现在 \(doc.cues.count) 句（\(before.cues.count) → \(doc.cues.count)，后面的编号跟着变了\(dryRun ? "" : "，笔记的编号已经跟着换")）")
        for n in r.touched { print("  " + row(n - 1, doc.cues[n - 1], prev: n > 1 ? doc.cues[n - 2] : nil)) }
        if let last = r.touched.max(), last < doc.cues.count { print("接着往后看：\(clipkitPath(lib)) subs regroup \(id) \(block) --pack --from \(last + 1)") }
        var issues = r.warnings
        issues += Translation.lint(r.touched, doc: doc, glossary: glossary(lib))
        if !issues.isEmpty {
            print("自查：")
            for i in issues { print("  - \(i)") }
        }
    }
}

struct SubsAlign: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "align", abstract: "让字幕跟上块（块挪过 / 拉长过以后）：离块 30 秒以外的草稿存档到 subs/<块>.outside-<时间>.json，块里有台词却没字幕的地方补初稿；人写过的不动。打开一块（subs show / pack / app）时也会自动做，这条用来一次查完整场")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument(help: "块；不给就是成片里所有块") var blocks: [String] = []
    func run() throws {
        let s = try common.library.load(id)
        guard let cut = Cut.load(from: s.dir) else { throw ValidationError("这场还没有割点表") }
        let segs = blocks.isEmpty ? cut.enabled : blocks.compactMap { b in cut.segments.first { $0.id == b } }
        for seg in segs where SubtitleDoc.load(s.dir, block: seg.id) != nil {
            let before = SubtitleDoc.load(s.dir, block: seg.id)!.cues.count
            let d = try subsDoc(s, seg)
            if d.cues.count == before, d.drift(block: seg).outside == 0 { print("\(seg.id) 对齐的") }
            let h = d.drift(block: seg).humanOutside
            if h > 0 { print("\(seg.id) 还有 \(h) 句人写过的在块外很远（没动，留给你看）") }
        }
    }
}

struct SubsRetime: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "retime", abstract: "一闪而过的字幕（不够 0.8 秒 + 每字 0.12 秒）伸进相邻空档，不压到别的句子；定稿句不动。重组 --done 时自动做")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument(help: "块；不给就是成片里所有块") var blocks: [String] = []
    func run() throws {
        let s = try common.library.load(id)
        guard let cut = Cut.load(from: s.dir) else { throw ValidationError("这场还没有割点表") }
        for seg in blocks.isEmpty ? cut.enabled : blocks.compactMap({ b in cut.segments.first { $0.id == b } }) {
            guard var d = SubtitleDoc.load(s.dir, block: seg.id) else { continue }
            let n = d.retime()
            if n > 0 { try d.save(to: s.dir) }
            let left = d.cues.filter { $0.duration < 0.7 }.count
            print("\(seg.id) 延长了 \(n) 句" + (left > 0 ? "，还有 \(left) 句不到 0.7 秒（前后都贴着别的句子）" : ""))
        }
    }
}

struct SubsNote: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "note", abstract: "扫描笔记：记一句的问题 / 改动 / 查证结果，后面的扫描和用户都看得到（不改字幕）")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument var block: String
    @Argument(help: "第几句（和 subs set 同一套编号）") var line: Int
    @Argument(help: "内容") var text: String
    @Option(help: "问题 / 已改 / 查证 / 备注") var kind = "问题"
    @Option(help: "第几轮") var pass = 1
    @Option(help: "谁记的") var agent = "agent"
    @Option(help: "查证的来源（网址等）") var source: String?
    func run() throws {
        let s = try common.library.load(id)
        guard let k = Review.Note.Kind(rawValue: kind) else {
            throw ValidationError("--kind 只能是 " + Review.Note.Kind.allCases.map(\.rawValue).joined(separator: " / "))
        }
        guard let doc = SubtitleDoc.load(s.dir, block: block) else { throw ValidationError("\(block) 还没有字幕") }
        guard line >= 1, line <= doc.cues.count else { throw ValidationError("编号超出范围（1–\(doc.cues.count)）") }
        try Review.append(s.dir, block: block, Review.Note(pass: pass, agent: agent, line: line, kind: k, text: text, source: source))
        print("记下了：\(block) 第 \(line) 句 [\(k.rawValue)]")
    }
}

struct SubsNotes: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "notes", abstract: "列出某块的扫描笔记（按句子编号）")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument var block: String
    @Option(help: "只看这一种：问题 / 已改 / 查证 / 备注") var kind: String?
    func run() throws {
        let s = try common.library.load(id)
        let notes = Review.notes(s.dir, block: block).filter { kind == nil || $0.kind.rawValue == kind }.sorted { ($0.line, $0.time) < ($1.line, $1.time) }
        if common.json { return try emit(notes) }
        if notes.isEmpty { print("\(block) 没有扫描笔记"); return }
        let doc = SubtitleDoc.load(s.dir, block: block)
        var last = 0
        for n in notes {
            if n.line != last, let c = doc?.cues[safe: n.line - 1] {
                print("\(n.line)  \(c.japanese)  ｜ \(c.zh)")
                last = n.line
            }
            print("    第\(n.pass)轮 \(n.agent) [\(n.kind.rawValue)] \(n.text)\(n.source.map { "（\($0)）" } ?? "")")
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

struct SubsPlan: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "plan", abstract: "把一场的翻译拆成 Alma 任务计划（JSON）：每块一个任务、每段一个翻译项、最后审校。接 `alma plan set --file -`")
    @OptionGroup var common: Common
    @Argument var id: String
    @Option(help: "只要这些块，逗号分隔；默认成片里还有要翻的块") var blocks: String?
    @Option(help: "每段约多少句") var size = 60
    @Option(help: "翻完之后滚窗扫描几轮（0 = 不扫，直接审校）") var passes = 2
    @Option(help: "每轮几个扫描员同时领窗口") var scanners = 2
    func run() throws {
        let lib = common.library
        let s = try lib.load(id)
        guard let cut = Cut.load(from: s.dir) else { throw ValidationError("这场还没有割点表") }
        let want = blocks.map { Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }
        var seen = Set<String>()
        let segs = (want == nil ? cut.enabled : cut.segments).filter { (want?.contains($0.id) ?? true) && seen.insert($0.id).inserted }
        if let want, let bad = want.subtracting(segs.map(\.id)).first { throw ValidationError("割点表里没有 \(bad)") }
        let docs = try segs.map { ($0, try subsDoc(s, $0)) }
        let plan = Translation.plan(stream: s, blocks: docs, size: size, cli: clipkitPath(lib), root: lib.root.path, passes: passes, scanners: scanners)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        print(String(decoding: try enc.encode(plan), as: UTF8.self))
    }
}

struct SubsExport: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "export", abstract: "导出成片时间线 SRT（与 FCPXML 对齐）")
    @OptionGroup var common: Common
    @Argument var id: String
    @Option(help: "zh / ja / both") var lang = "zh"
    func run() throws {
        let s = try common.library.load(id)
        guard let cut = Cut.load(from: s.dir), let l = SubtitleDoc.Language(rawValue: lang) else { throw ValidationError("没有割点表，或 --lang 不对") }
        let out = s.dir.appendingPathComponent("export/\(id)_cut.\(lang).srt")
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fps = MediaManifest.load(from: s.dir).files.first?.fps ?? 60
        try SubtitleDoc.timelineSRT(cut: cut, stream: s, lang: l, fps: fps).write(to: out, atomically: true, encoding: .utf8)
        print(out.path)
    }
}

struct SubsWave: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "wave", abstract: "算某块的波形（调试用，输出耗时）")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument var block: String
    func run() async throws {
        let s = try common.library.load(id)
        guard let seg = Cut.load(from: s.dir)?.segments.first(where: { $0.id == block }),
              let media = LocalMedia.find(streamDir: s.dir, from: seg.start, to: seg.end) else { throw ValidationError("没有这块或没有本地媒体") }
        let t0 = Date()
        let w = try await Waveform.compute(media: media, from: seg.start, to: seg.end)
        print("\(media.url.lastPathComponent) · \(TimeFormat.hms(seg.duration)) → \(w.mins.count) 组峰值 · \(String(format: "%.2f", Date().timeIntervalSince(t0))) 秒")
    }
}

struct SubsSpectro: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "spectro", abstract: "算某块开头 N 秒的频谱（调试用）")
    @OptionGroup var common: Common
    @Argument var id: String
    @Argument var block: String
    @Option var seconds: Double = 30
    @Option(help: "从整场第几秒开始（默认块开头），如 1:13") var from: String?
    @Flag(help: "逐秒列出响度（dBFS），看哪里读出来是空的") var rms = false
    func run() async throws {
        let s = try common.library.load(id)
        guard let seg = Cut.load(from: s.dir)?.segments.first(where: { $0.id == block }),
              let media = LocalMedia.find(streamDir: s.dir, from: seg.start, to: seg.end) else { throw ValidationError("没有这块或没有本地媒体") }
        let a = try from.map(seconds(_:)) ?? seg.start
        let t0 = Date()
        let samples = try await PCM.read(media: media, from: a, to: a + self.seconds)
        let t1 = Date()
        let sp = Spectrogram.compute(samples: samples, from: a, to: a + self.seconds, columns: 1200)
        let img = sp.image()
        print("\(media.url.lastPathComponent) 读 \(samples.count) 采样（应有 \(Int(self.seconds * 16000))）\(String(format: "%.2f", t1.timeIntervalSince(t0))) 秒 · FFT+图 \(String(format: "%.2f", Date().timeIntervalSince(t1))) 秒 · 图 \(img?.width ?? -1)×\(img?.height ?? -1)")
        if rms {
            for k in 0..<Int(self.seconds) {
                let lo = k * 16000, hi = min(samples.count, lo + 16000)
                guard lo < hi else { print("\(TimeFormat.hms(a + Double(k)))  （没有采样）"); continue }
                let r = sqrt(samples[lo..<hi].reduce(0) { $0 + $1 * $1 } / Float(hi - lo))
                print("\(TimeFormat.hms(a + Double(k)))  \(String(format: "%6.1f", 20 * log10(max(r, 1e-7)))) dB")
            }
        }
    }
}

// MARK: - loudness

struct LoudnessCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "loudness", abstract: "算整场响度（每秒 RMS），缓存到 loudness.f16；列出最激动的几分钟")
    @OptionGroup var common: Common
    @Argument var id: String
    @Flag(help: "已有缓存也重算") var force = false
    @Option var top = 15

    func run() async throws {
        let s = try common.library.load(id)
        var l = force ? nil : Loudness.load(from: s.dir)
        if l == nil {
            let t0 = Date()
            l = try await Loudness.compute(streamDir: s.dir, duration: s.duration)
            try l!.save(to: s.dir)
            FileHandle.standardError.write("算完 \(String(format: "%.1f", Date().timeIntervalSince(t0))) 秒\n".data(using: .utf8)!)
        }
        let n = max(1, Int((s.duration / 60).rounded(.up)))
        let loud = l!.peakExcess(minutes: n)
        let ranked = loud.indices.sorted { loud[$0] > loud[$1] }.prefix(top)
        for m in ranked { print("\(TimeFormat.hms(Double(m) * 60))  +\(Int(loud[m])) dB") }
    }
}


// MARK: - triage

struct CommentsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "comments", abstract: "抓一场直播的评论（纯文字，不碰视频）→ src/comments.info.json")
    @OptionGroup var common: Common
    @Argument(help: "视频 ID（可以多个）") var ids: [String]
    @Option(help: "最多几条楼主评论（按热门）") var max = 3000

    func run() throws {
        let lib = common.library
        for id in ids {
            try Sidecar(library: lib).fetchComments(id: id, max: max) { line in
                if line.contains("omment") || line.hasPrefix("ERROR") { FileHandle.standardError.write(Data((line + "\n").utf8)) }
            }
            let s = try lib.load(id)
            print("\(id)  评论 \(s.comments.count)  带时间戳 \(s.comments.filter { !$0.stamps.isEmpty }.count)")
        }
    }
}

struct TriageCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "triage",
        abstract: "粗筛：只用自动字幕 + 弹幕 + 评论，排出高光和 11–24 分钟候选段（多场时先给一张对比表）",
        discussion: """
        信号（30 秒一格，相对前后 10 分钟的稳健 z 分数）：
          弹幕  量、发言人数、反应词比例、刷屏（重复率）、突变（字符二元组相对前 5 分钟的交叉熵）、
                罕见（整场字符 3-gram 模型留一法的 bits/字）、SC
          字幕  语速；话题切换（前后 2 分钟 TF-IDF 余弦距离，只用来吸切点）
          交叉  复读台词：弹幕里出现主播刚说过的词的比例（也用来自动估弹幕延迟）
          评论  时间戳点名（赞数加权、目录型降权）+ 没写时间戳但内容能对上某一处的
        有评论时间戳就拿它当弱标签，检验「不看评论」的分数（AUC、峰命中率 vs 随机平移）。
        """)
    @OptionGroup var common: Common
    @Argument(help: "视频 ID（可以多个；不给就是粗筛池 + 已侦察的全部场次）") var ids: [String] = []
    @Flag(help: "只看粗筛池（triage/）") var pool = false
    @Option(help: "列几个峰") var top = 10
    @Option(help: "弹幕延迟秒数（默认按复读台词自动估）") var lag: Double?
    @Option(help: "一格几秒") var bin: Double = 30
    @Flag(help: "评论只用来检验，不计入综合分") var blind = false
    @Flag(help: "只要对比表") var brief = false

    struct Out: Encodable {
        let id: String, title: String
        let stats: TriageStats
        let lag: Double, lagAuto: Bool
        let channels: [String]
        let peaks: [TriagePeak]
        /// 每个峰落在哪个已有的块里（没有 = nil）
        let peakBlocks: [String?]
        let clips: [TriageClip]
        let eval: TriageEval?
    }

    func run() throws {
        let lib = common.library
        let list = !ids.isEmpty ? ids : pool ? lib.poolIDs() : Array(Set(lib.poolIDs() + lib.streamIDs())).sorted()
        var opts = TriageOptions()
        opts.chatLag = lag; opts.bin = bin; opts.topPeaks = top; opts.useComments = !blind
        var outs: [Out] = []
        for id in list {
            let s = try lib.loadAny(id)
            let t = Triage.compute(s, loudness: Loudness.load(from: s.dir), options: opts)
            let segs = Cut.load(from: s.dir)?.segments ?? []
            let blocks = t.peaks.map { p in segs.first { $0.start <= p.time + opts.bin && p.time <= $0.end }?.id }
            outs.append(Out(id: id, title: s.info.title, stats: t.stats, lag: t.lag, lagAuto: t.lagAuto,
                            channels: t.available.map(\.rawValue), peaks: t.peaks, peakBlocks: blocks, clips: t.clips, eval: t.eval))
        }
        if common.json { return try emit(outs) }
        let hms = TimeFormat.hms
        if outs.count > 1 {
            print("场次          时长      字幕     弹幕/分(中位/p95)  反应峰谷比  评论(时间戳)  最佳段密度")
            for o in outs.sorted(by: { $0.stats.spikiness > $1.stats.spikiness }) {
                let st = o.stats
                print(String(format: "%@  %8@  %-7@  %5.0f / %-5.0f       %5.1f      %4d(%d)       %@",
                             o.id, hms(st.duration), st.transcript, st.chatPerMinuteMedian, st.chatPerMinuteP95,
                             st.spikiness, st.comments, st.commentStamps,
                             o.clips.map(\.density).max().map { String(format: "%.2f", $0) } ?? "—"))
            }
            print("反应峰谷比 = 每分钟反应词条数 p95 / 中位数，可以跨场比；段密度是场内相对值\n")
            if brief { return }
        }
        for o in outs {
            let st = o.stats
            print("━━ \(o.id)  \(hms(st.duration))  \(o.title)")
            print("   字幕 \(st.transcript) · 弹幕 \(st.chat) 条 / \(st.authors) 人 · 评论 \(st.comments)（时间戳 \(st.commentStamps)，内容对上 \(st.groundedComments)）· 章节 \(st.chapters)")
            print("   弹幕延迟 \(Int(o.lag)) 秒\(o.lagAuto ? "（按复读台词估）" : "") · 用到：\(o.channels.compactMap { TriageFeature(rawValue: $0)?.label }.joined(separator: " "))")
            if let e = o.eval {
                var line = "   检验（\(e.labels) 个评论时间戳，不看评论的分数）：AUC \(e.auc.map { String(format: "%.2f", $0) } ?? "—")"
                if let p = e.peakPrecision, let r = e.peakPrecisionRandom, let pv = e.p {
                    line += String(format: " · 峰命中 %.0f%%（随机 %.0f%%，p=%.2f）", p * 100, r * 100, pv)
                }
                print(line)
                let best = e.featureAUC.sorted { $0.value > $1.value }.prefix(4)
                    .map { "\(TriageFeature(rawValue: $0.key)?.label ?? $0.key) \(String(format: "%.2f", $0.value))" }
                if !best.isEmpty { print("   单轨 AUC：" + best.joined(separator: " · ")) }
            }
            if !o.clips.isEmpty {
                print("   候选段：")
                for c in o.clips {
                    print("     \(hms(c.start))–\(hms(c.end))  \(Int(((c.end - c.start) / 60).rounded())) 分  密度 \(String(format: "%.2f", c.density))  峰 \(c.peaks)  评论 \(c.commentHits)  [\(c.startSnap) / \(c.endSnap)]")
                }
            }
            if brief { continue }
            print("   高光：")
            let inBlocks = o.peakBlocks.compactMap { $0 }
            if !inBlocks.isEmpty { print("   （\(inBlocks.count)/\(o.peaks.count) 个峰落在你已有的块里：\(Set(inBlocks).sorted().joined(separator: " "))）") }
            for (i, p) in o.peaks.enumerated() {
                print(String(format: "   %2d. %@  %+.1f  ", i + 1, hms(p.time), p.score) + p.why.joined(separator: " · ") + (o.peakBlocks[i].map { "  ← 块 \($0)" } ?? ""))
                if let c = p.chat { print("         弹幕「\(c.prefix(40))」×\(p.chatCount)") }
                if let l = p.line { print("         台词「\(l.prefix(40))」") }
                for c in p.comments { print("         评论 \(c)") }
            }
            print("")
        }
    }
}


struct ScanCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "scan",
        abstract: "批量粗筛：只抓文字（元数据、自动字幕、聊天、热门评论）进粗筛池 triage/，不碰音视频，然后出对比表",
        discussion: """
        粗筛池和侦察（streams/）分开，app 侧栏里不显示，整个 triage/ 删掉也无妨。每场抓完立刻精简
        （去掉格式表等，聊天转成 chat.tsv），一场 6 小时的直播约 1–2 MB。看中了用 clipkit add <ID>
        转成正式侦察：字幕、聊天、评论直接从池里复制，不重新下载。
        终端读不了 Chrome 的登录时（报 not a bot），让 app 无界面跑：
          open -n -g ClipKit/build/ClipKit.app --env CLIPKIT_JOB='scan:<频道或ID…>' --env CLIPKIT_JOB_LATEST=20 --env CLIPKIT_JOB_LOG=/tmp/scan.log
        """)
    @OptionGroup var common: Common
    @Argument(help: "频道（@名字 / channel 链接，自动取直播列表）、播放列表、视频链接或 ID，可以混着给") var inputs: [String]
    @Option(help: "频道 / 播放列表取最近几场") var latest = 20
    @Option(help: "每场最多抓几条热门评论（0 = 不抓）") var comments = 1000
    @Flag(help: "只列出要抓的，不下载") var dryRun = false

    func run() throws {
        let lib = common.library
        let pool = Pool(sidecar: Sidecar(library: lib))
        let ids = try pool.expand(inputs, latest: latest)
        let todo = pool.pending(ids)
        FileHandle.standardError.write(Data("共 \(ids.count) 场，已有 \(ids.count - todo.count)，要抓 \(todo.count)\n".utf8))
        if dryRun { todo.forEach { print($0) }; return }
        try pool.fetch(todo, comments: comments) { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
        // 属性包装器不能直接赋值，按命令行重新解析一遍
        var args = ids + ["--brief"]
        if let r = common.root { args += ["--root", r] }
        if common.json { args.append("--json") }
        var t = try TriageCommand.parse(args)
        try t.run()
    }
}

extension ResolveBridge.SubtitleMode: ExpressibleByArgument {}

struct AlmaCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "alma", abstract: """
        按标准流程（SOP）在 Alma 里开翻译线程：提示词来自 .claude/skills/clip-translate/prompts/*.md 模板。        默认开一个统筹线程（开翻译工人 → 多轮滚窗扫描 → 审校 → 汇报）；--role 开单个工人。--print 只打印提示词
        """)
    @OptionGroup var common: Common
    @Argument var id: String
    @Option(help: "只做这些块，逗号分隔；默认成片里所有块") var blocks: String?
    @Option(help: "coordinator（统筹，完整流程）/ rescan（再扫一轮）/ translate / scan / regroup（重组断句，翻完扫完审完后，每块一个线程）") var role = "coordinator"
    @Option(help: "扫描的轮次（scan 用；rescan 默认是已扫的下一轮）") var pass: Int?
    @Option(help: "线程名（工人用，也是 --agent 名字）") var name: String?
    @Option(help: "扫几轮") var passes = 2
    @Option(help: "每轮几个扫描工人") var scanners = 2
    @Option(help: "几个翻译工人") var workers = 3
    @Flag(help: "只打印标题和提示词，不开线程") var print = false
    func run() throws {
        let lib = common.library
        let s = try lib.load(id)
        guard let cut = Cut.load(from: s.dir) else { throw ValidationError("这场还没有割点表") }
        guard let r = AgentSOP.Role(rawValue: role) else {
            throw ValidationError("--role 只能是 " + AgentSOP.Role.allCases.map(\.rawValue).joined(separator: " / "))
        }
        let want = blocks.map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        if let want, let bad = want.first(where: { b in !cut.enabled.contains { $0.id == b } }) { throw ValidationError("成片里没有 \(bad) 块") }
        var p = AgentSOP.params(stream: s, cut: cut, blocks: want, clipkit: clipkitPath(lib), root: lib.root.path)
        p.passes = passes; p.scanners = scanners; p.workers = workers
        if let pass { p.pass = pass } else if r == .scan { p.pass = max(1, p.pass - 1) }
        p.name = name ?? ""
        if print {
            let (title, prompt) = try AgentSOP.render(r, p)
            Swift.print("# \(title)\n\n\(prompt)")
            return
        }
        do {
            let (thread, title) = try AgentSOP.spawn(r, p)
            if common.json { return try emit(["thread": thread, "title": title]) }
            Swift.print(thread)
            Swift.print("开了「\(title)」：alma thread wait \(thread) --timeout 2h")
        } catch let e as AgentSOP.Failure { throw ValidationError(e.description) }
    }
}

/// 秒数：整数不带小数点，其余最多两位（4、0.5、2.25）
func fmt(_ x: Double) -> String {
    x == x.rounded() ? String(Int(x)) : String(format: "%g", (x * 100).rounded() / 100)
}
