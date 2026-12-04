import Foundation

/// 翻完以后的「重组」：ASR 断句断得怪（一句话拆在两行、两句话挤在一行、半句挂在下一行开头），
/// 按一屏读着自然重新分行。每行写一条新字幕：
///
///     12<TAB>中文              第 12 句原样，只换中文（意思可以在相邻几行间挪：倒装、提前）
///     12-14<TAB>中文           12～14 句合成一条
///     15@とか言って<TAB>中文     第 15 句在「とか言って」后面切开，这一条到切点为止
///     15<TAB>中文              接着上一行：第 15 句切点之后剩下的部分
///     15-16@ね<TAB>中文         从 15 的剩余部分一直到 16 句里「ね」后面
///
/// 一组连着的行必须首尾相接：上一行切在句子中间，下一行就得从同一句接着写。时间戳只从 ASR 来：
/// 切点落在 ASR 碎片的边界上就用碎片的时间，落在碎片中间就按字数比例。
public enum Regroup {
    public struct Line: Sendable, Equatable {
        public var first: Int
        public var last: Int
        /// 在第 `last` 句的这段日语之后切开（nil = 到这句结尾）
        public var cutAfter: String?
        public var zh: String
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        init(_ s: String) { description = s }
    }

    /// 解析「来源<TAB>中文」；来源是 `12`、`12-14`、`15@片段`、`15-16@片段`。不是这个格式的行跳过（空行、注释）
    public static func parse(_ text: String) throws -> [Line] {
        var out: [Line] = []
        for raw in text.components(separatedBy: .newlines) {
            guard let tab = raw.firstIndex(of: "\t") else { continue }
            var src = raw[..<tab].trimmingCharacters(in: .whitespaces)
            if src.hasPrefix("#") { src.removeFirst() }
            let zh = String(raw[raw.index(after: tab)...]).trimmingCharacters(in: .whitespaces)
            var cut: String?
            if let at = src.firstIndex(of: "@") {
                cut = String(src[src.index(after: at)...])
                src = String(src[..<at])
                if cut?.isEmpty == true { throw Failure("「\(raw)」：@ 后面要写切点前的那段日语") }
            }
            let p = src.split(separator: "-").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard (p.count == 1 || p.count == 2), let a = p.first ?? nil, let b = p.last ?? nil, a >= 1, b >= a else {
                if Int(src.prefix(1)) != nil { throw Failure("「\(raw)」：来源要写成 12、12-14、15@片段 或 15-16@片段") }
                continue
            }
            guard !zh.isEmpty else { throw Failure("「\(raw)」：中文是空的") }
            out.append(Line(first: a, last: b, cutAfter: cut, zh: zh))
        }
        return out
    }

    /// 一句里 ASR 碎片的时间：日语（没校对过时）正好是这些碎片拼起来的，就能把字的位置换成时间
    public typealias Fragments = (SubCue) -> [Cue]

    /// 句子里第 `offset` 个字（按 `japanese` 数）对应的时间
    static func time(in c: SubCue, offset: Int, fragments: [Cue]) -> Seconds {
        let n = c.japanese.count
        guard n > 0 else { return c.start }
        if !c.isProofread, !fragments.isEmpty, fragments.map(\.text).joined() == c.asr {
            var pos = 0
            for f in fragments {
                let len = f.text.count
                if offset <= pos + len {
                    if offset == pos { return max(c.start, f.start) }
                    let r = Double(offset - pos) / Double(max(1, len))
                    return min(c.end, f.start + (f.end - f.start) * r)
                }
                pos += len
            }
        }
        return c.start + c.duration * Double(offset) / Double(n)
    }

    /// 能精确切开的位置（ASR 碎片边界），给重组包标「｜」
    public static func marked(_ c: SubCue, fragments: [Cue]) -> String {
        guard !c.isProofread, fragments.count > 1, fragments.map(\.text).joined() == c.asr else { return c.japanese }
        return fragments.map(\.text).joined(separator: "｜")
    }

    public struct Result: Sendable {
        /// 改了的新字幕编号（1 起）
        public var touched: [Int]
        /// 旧编号 → 新编号
        public var map: [Int: Int]
        public var warnings: [String]
    }

    /// 人写过 / 确认过（不是 agent 草稿）的句子不能动
    static func locked(_ c: SubCue) -> Bool { !c.isDraft && (c.isTranslated || c.isProofread) }

    public static func apply(_ lines: [Line], to doc: inout SubtitleDoc, fragments: Fragments) throws -> Result {
        let old = doc.cues
        let n = old.count
        // 每条新字幕：起止（旧句子编号 + 句内字的位置）
        struct Piece { var line: Line; var from: (Int, Int); var to: (Int, Int) }
        var pieces: [Piece] = []
        var cursor: (Int, Int)?        // (句子编号, 句内位置)；位置 0 = 从句首开始
        // 按起始句排好（同一句切开的几行保持写的顺序）
        let ordered = lines.enumerated().sorted { ($0.element.first, $0.offset) < ($1.element.first, $1.offset) }.map(\.element)
        for l in ordered {
            guard l.last <= n else { throw Failure("\(l.first)-\(l.last)：这一块只有 \(n) 句") }
            let from: (Int, Int)
            if let c = cursor, c.1 > 0 {
                guard l.first == c.0 else {
                    throw Failure("第 \(c.0) 句切开后剩下的部分没有归属：下一行要从 \(c.0) 开始（写成 \(c.0) 或 \(c.0)-…）")
                }
                from = c
            } else {
                if let c = cursor, l.first < c.0 { throw Failure("\(l.first)：和上一行重叠了（上一行到第 \(c.0 - 1) 句）") }
                from = (l.first, 0)
            }
            let to: (Int, Int)
            if let cut = l.cutAfter {
                let ja = old[l.last - 1].japanese
                let startAt = l.last == from.0 ? from.1 : 0
                let hay = ja.dropFirst(startAt)
                guard let r = hay.range(of: cut) else {
                    throw Failure("第 \(l.last) 句\(startAt > 0 ? "剩下的部分" : "")里找不到「\(cut)」（日语：\(String(hay))）")
                }
                let end = ja.distance(from: ja.startIndex, to: r.upperBound)
                guard end < ja.count else { throw Failure("「\(cut)」已经是第 \(l.last) 句的结尾，不用 @ 切") }
                to = (l.last, end)
            } else {
                to = (l.last + 1, 0)
            }
            pieces.append(Piece(line: l, from: from, to: to))
            cursor = to
        }
        if let c = cursor, c.1 > 0 { throw Failure("第 \(c.0) 句切开后剩下的部分没有归属：再写一行 \(c.0)<TAB>中文") }

        // 涉及到的旧句子
        let involved = Set(pieces.flatMap { p in Array(p.from.0...(p.to.1 > 0 ? p.to.0 : p.to.0 - 1)) })
        let human = involved.filter { locked(old[$0 - 1]) }.sorted()
        guard human.isEmpty else {
            throw Failure("这些句子是人写过 / 确认过的，不能重组：\(human.map(String.init).joined(separator: " "))（留给用户）")
        }

        func at(_ p: (Int, Int)) -> Seconds {
            let c = old[p.0 - 1]
            return time(in: c, offset: p.1, fragments: fragments(c))
        }
        /// 一句从 a 到 b 个字（按 japanese）的那一段；校对过的句子 asr 按同样比例切
        func slice(_ i: Int, _ a: Int, _ b: Int?) -> (asr: String, ja: String) {
            let c = old[i - 1]
            let j = c.japanese, end = b ?? j.count
            let ja = String(j.dropFirst(a).prefix(end - a))
            if !c.isProofread { return (ja, "") }
            let k = c.asr.count, ra = a * k / max(1, j.count), rb = end * k / max(1, j.count)
            return (String(c.asr.dropFirst(ra).prefix(rb - ra)), ja)
        }
        func lastCue(_ p: Piece) -> Int { p.to.1 > 0 ? p.to.0 : p.to.0 - 1 }

        var made: [(cue: SubCue, line: Line)] = []
        var warnings: [String] = []
        for p in pieces {
            var asr = "", ja = "", proof = false
            let e = lastCue(p)
            for i in p.from.0...e {
                let s = slice(i, i == p.from.0 ? p.from.1 : 0, (p.to.1 > 0 && i == e) ? p.to.1 : nil)
                asr += s.asr; ja += s.ja.isEmpty ? s.asr : s.ja
                proof = proof || old[i - 1].isProofread
            }
            let start = p.from.1 == 0 ? old[p.from.0 - 1].start : at(p.from)
            let end = p.to.1 > 0 ? at(p.to) : old[e - 1].end
            // 从句首开始的沿用原来的 id（app 里选中的那句不跳）
            let id = p.from.1 == 0 ? old[p.from.0 - 1].id : UUID()
            var c = SubCue(id: id, start: start, end: max(end, start + 0.3), asr: asr, ja: proof ? ja : "", zh: p.line.zh)
            c.draft = true
            made.append((c, p.line))
        }
        // 合进来的句子之间有长空档：这条字幕会在没人说话时一直挂着
        for (k, p) in pieces.enumerated() {
            for i in p.from.0..<lastCue(p) where old[i].start - old[i - 1].end > 2.0 {
                warnings.append("「\(made[k].line.zh)」：第 \(i) 和 \(i + 1) 句之间空了 \(String(format: "%.1f", old[i].start - old[i - 1].end)) 秒，合成一条会在空档里一直挂着")
            }
            if made[k].cue.duration > 7 {
                warnings.append("「\(made[k].line.zh)」：一条挂 \(String(format: "%.1f", made[k].cue.duration)) 秒，太久了，考虑拆开")
            }
        }

        // 换掉：保留没涉及的句子，按时间排好
        var cues = old.enumerated().filter { !involved.contains($0.offset + 1) }.map(\.element)
        cues += made.map(\.cue)
        cues.sort { $0.start < $1.start }
        doc.cues = cues
        doc.fixOverlaps()

        let newIDs = made.map(\.cue.id)
        let touched = doc.cues.enumerated().filter { newIDs.contains($0.element.id) }.map { $0.offset + 1 }
        // 旧编号 → 新编号：旧句子起点落在哪条新字幕里
        var map: [Int: Int] = [:]
        for (i, c) in old.enumerated() {
            if let j = doc.cues.firstIndex(where: { $0.id == c.id }) { map[i + 1] = j + 1; continue }
            let j = doc.cues.lastIndex { $0.start <= c.start + 0.001 } ?? 0
            map[i + 1] = j + 1
        }
        for c in doc.cues where c.duration < 0.7 && newIDs.contains(c.id) {
            warnings.append("「\(c.zh)」：只有 \(String(format: "%.1f", c.duration)) 秒 一闪而过 并进相邻的一条")
        }
        for c in doc.cues where SubtitleDoc.cps(c) > 12 && newIDs.contains(c.id) {
            warnings.append("「\(c.zh)」：每秒 \(Int(SubtitleDoc.cps(c))) 字，念不完，说短点或挪一部分到相邻行")
        }
        return Result(touched: touched, map: map, warnings: warnings)
    }
}

extension Review {
    /// 这一块还有人在翻 / 在扫（认领了、没扫完、没过期）的窗口
    public static func activeClaims(_ streamDir: URL, block: String, now: Date = Date()) -> [String] {
        let d = dir(streamDir, block: block)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []
        return names.filter { $0.hasSuffix(".claim") && $0 != "regroup.claim" }.compactMap { n in
            let stem = String(n.dropLast(6))
            if names.contains(stem + ".done") { return nil }
            guard let m = (try? FileManager.default.attributesOfItem(atPath: d.appendingPathComponent(n).path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(m) <= staleAfter else { return nil }
            return stem
        }
    }

    /// 重组后编号变了：笔记里的句子编号跟着换
    /// `dropUnmapped`：对不上的笔记（句子挪走了）不留在这一块，原来的整份先备份成 notes.before-<时间>.jsonl
    public static func remapNotes(_ streamDir: URL, block: String, map: [Int: Int], dropUnmapped: Bool = false) throws {
        var ns = notes(streamDir, block: block)
        guard !ns.isEmpty else { return }
        if dropUnmapped {
            let d = dir(streamDir, block: block)
            let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
            try? FileManager.default.copyItem(at: d.appendingPathComponent("notes.jsonl"),
                                             to: d.appendingPathComponent("notes.before-\(f.string(from: Date())).jsonl"))
            ns = ns.filter { map[$0.line] != nil }
        }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.withoutEscapingSlashes]
        var out = Data()
        for var n in ns {
            n.line = map[n.line] ?? n.line
            out.append(try enc.encode(n)); out.append(0x0A)
        }
        try out.write(to: dir(streamDir, block: block).appendingPathComponent("notes.jsonl"), options: .atomic)
    }
}

extension Regroup {
    /// 机检：看着像断错的地方（给重组的人先看这些）。键是编号（1 起）
    public static func suspects(_ doc: SubtitleDoc) -> [Int: String] {
        let cont = ["って", "けど", "から", "みたいな", "とか", "ので", "のに", "じゃん", "でしょ", "かな"]
        let particles: Set<Character> = ["が", "を", "に", "は", "で", "と", "も", "の", "へ", "や", "ね", "よ", "な"]
        var out: [Int: String] = [:]
        let cs = doc.cues
        for (i, c) in cs.enumerated() {
            var why: [String] = []
            let ja = c.japanese.trimmingCharacters(in: .whitespaces)
            let ended = "。？！?!…".contains(ja.last ?? "。")
            if c.duration < 0.7 { why.append("一闪而过") }
            else if !ended, c.duration < 1.0 || ja.count <= 3 { why.append("太短") }
            if c.isTranslated, c.zh.count > 24 { why.append("中文太长") }
            if SubtitleDoc.cps(c) > 12 { why.append("念不完") }
            if c.duration > 7 { why.append("挂太久") }
            if i + 1 < cs.count {
                let n = cs[i + 1], nj = n.japanese.trimmingCharacters(in: .whitespaces)
                let tight = n.start - c.end < 0.3
                if tight, !ended, let f = nj.first, particles.contains(f) || cont.contains(where: { nj.hasPrefix($0) }) || nj.count <= 3 {
                    why.append("下一句开头接着这句")
                }
            }
            if !why.isEmpty { out[i + 1] = why.joined(separator: "·") }
        }
        return out
    }
}

extension Regroup {
    public enum State: String, Sendable { case none, claimed, done }

    static func file(_ streamDir: URL, block: String, _ ext: String) -> URL {
        Review.dir(streamDir, block: block).appendingPathComponent("regroup.\(ext)")
    }

    /// 这一块的重组：没做 / 有人在做（认领没过期）/ 做完了
    public static func state(_ streamDir: URL, block: String, now: Date = Date()) -> (State, String?) {
        let fm = FileManager.default
        let done = file(streamDir, block: block, "done")
        if let who = try? String(contentsOf: done, encoding: .utf8) { return (.done, who.split(separator: "\t").first.map(String.init)) }
        let claim = file(streamDir, block: block, "claim")
        guard let m = (try? fm.attributesOfItem(atPath: claim.path))?[.modificationDate] as? Date,
              now.timeIntervalSince(m) <= Review.staleAfter else { return (.none, nil) }
        return (.claimed, (try? String(contentsOf: claim, encoding: .utf8))?.split(separator: "\t").first.map(String.init))
    }

    /// 认领整块（一块同时只能一个人重组：编号会变）。同一个名字再领算续上（刷新时间）
    public static func claim(_ streamDir: URL, block: String, agent: String, now: Date = Date()) throws -> Bool {
        let (st, who) = state(streamDir, block: block, now: now)
        if st == .done { return false }
        let u = file(streamDir, block: block, "claim")
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = "\(agent)\t\(ISO8601DateFormatter().string(from: now))\n"
        if st == .claimed {
            guard who == agent else { return false }
            try body.write(to: u, atomically: true, encoding: .utf8)
            return true
        }
        try? FileManager.default.removeItem(at: u)   // 过期的
        let fd = open(u.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
        guard fd >= 0 else { return false }
        _ = body.withCString { write(fd, $0, strlen($0)) }
        close(fd)
        return true
    }

    public static func finish(_ streamDir: URL, block: String, agent: String) throws {
        try "\(agent)\t\(ISO8601DateFormatter().string(from: Date()))\n"
            .write(to: file(streamDir, block: block, "done"), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: file(streamDir, block: block, "claim"))
    }
}
