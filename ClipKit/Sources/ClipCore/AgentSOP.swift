import Foundation

/// 交给 agent 的标准流程（SOP）：提示词模板放在 `.claude/skills/clip-translate/prompts/*.md`，
/// 这里只负责填空、找到 Alma 里指向这个目录的项目、开线程。app 的「交给 Alma」和命令行 `clipkit alma` 走同一条路。
public enum AgentSOP {
    public enum Role: String, CaseIterable, Sendable {
        /// 统筹：开翻译工人 → 多轮扫描 → 审校 → 汇报
        case coordinator
        /// 统筹：只再扫一轮
        case rescan
        /// 翻译工人：循环认领分段、翻、写回
        case translate
        /// 扫描工人：循环认领窗口、挑错、查证、记笔记
        case scan
        /// 重组断句（翻完、扫完、审完以后；每块一个工人，块之间可以并行）
        case regroup

        var file: String {
            switch self {
            case .coordinator: "coordinator.md"
            case .rescan: "rescan.md"
            case .translate: "translate-worker.md"
            case .scan: "scan-worker.md"
            case .regroup: "regroup.md"
            }
        }
    }

    public struct Params: Sendable {
        public var streamID: String
        public var title: String
        /// 要做的块（按成片顺序）
        public var blocks: [String]
        /// 只做部分块时为 true（命令里要带 --blocks）
        public var someBlocks: Bool
        public var lines: Int
        public var passes = 2
        public var scanners = 2
        public var workers = 3
        public var pass = 1
        public var name = ""
        public var clipkit: String
        public var root: String
        public var project = ""

        public init(streamID: String, title: String, blocks: [String], someBlocks: Bool, lines: Int, clipkit: String, root: String) {
            self.streamID = streamID; self.title = title; self.blocks = blocks; self.someBlocks = someBlocks
            self.lines = lines; self.clipkit = clipkit; self.root = root
        }
    }

    public static func promptsDir(_ root: URL) -> URL {
        root.appendingPathComponent(".claude/skills/clip-translate/prompts")
    }

    public enum Failure: Error, CustomStringConvertible {
        case noTemplate(String)
        case noAlma
        case noProject(String)
        case spawn(String)
        public var description: String {
            switch self {
            case .noTemplate(let p): "找不到提示词模板 \(p)"
            case .noAlma: "找不到 alma 命令（~/.local/bin/alma）：先装 Alma 并在设置里装上命令行"
            case .noProject(let root): "Alma 里没有指向 \(root) 的项目：alma project create ClipKit --path \(root)"
            case .spawn(let s): "Alma 开线程失败：\(s)"
            }
        }
    }

    /// 填好的提示词和线程标题
    public static func render(_ role: Role, _ p: Params) throws -> (title: String, prompt: String) {
        let url = promptsDir(URL(fileURLWithPath: p.root)).appendingPathComponent(role.file)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { throw Failure.noTemplate(url.path) }
        // 共用片段：模板里写 {{> rules}}，换成同目录 _rules.md 的内容（规矩、竞态这些各角色一样的话只写一份）
        var tpl = raw
        while let r = tpl.range(of: #"\{\{> *([a-z-]+) *\}\}"#, options: .regularExpression) {
            let name = tpl[r].dropFirst(3).dropLast(2).trimmingCharacters(in: .whitespaces)
            let part = url.deletingLastPathComponent().appendingPathComponent("_\(name).md")
            guard let body = try? String(contentsOf: part, encoding: .utf8) else { throw Failure.noTemplate(part.path) }
            tpl.replaceSubrange(r, with: body.trimmingCharacters(in: .newlines))
        }
        let blocks = p.blocks.joined(separator: " ")
        let vars: [String: String] = [
            "ID": p.streamID, "TITLE": p.title, "BLOCKS": blocks, "LINES": "\(p.lines)",
            "BLOCK_ARGS": p.someBlocks ? "--blocks \(p.blocks.joined(separator: ","))" : "",
            "PASSES": "\(p.passes)", "SCANNERS": "\(p.scanners)", "WORKERS": "\(p.workers)", "PASS": "\(p.pass)",
            "NAME": p.name.isEmpty ? defaultName(role, p) : p.name, "CLIPKIT": p.clipkit, "ROOT": p.root, "PROJECT": p.project,
        ]
        var out = tpl
        for (k, v) in vars { out = out.replacingOccurrences(of: "{{\(k)}}", with: v) }
        // 不带 --blocks 时命令里会多出两个空格
        out = out.replacingOccurrences(of: "  --role", with: " --role")
        let short = p.title.count > 18 ? String(p.title.prefix(18)) + "…" : p.title
        let scope = p.someBlocks ? " \(blocks)" : ""
        let title: String
        switch role {
        case .coordinator: title = "翻译 \(p.streamID)\(scope)「\(short)」"
        case .rescan: title = "再扫第 \(p.pass) 轮 \(p.streamID)\(scope)"
        case .regroup: title = "重组断句 \(p.streamID)\(scope)"
        case .translate, .scan: title = p.name.isEmpty ? "\(role == .translate ? "翻译" : "扫描") \(p.streamID)\(scope)" : p.name
        }
        return (title, out)
    }

    /// 工人没给名字时的名字（也是写笔记、认领用的 --agent）
    static func defaultName(_ role: Role, _ p: Params) -> String {
        let scope = p.someBlocks ? " " + p.blocks.joined(separator: ",") : ""
        switch role {
        case .translate: return "\(p.streamID) 翻译"
        case .scan: return "\(p.streamID) 扫描 \(p.pass)"
        case .regroup: return "\(p.streamID) 重组\(scope)"
        case .coordinator, .rescan: return "\(p.streamID) 统筹"
        }
    }

    // MARK: Alma

    public static func almaPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/alma", "/opt/homebrew/bin/alma", "/usr/local/bin/alma"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/alma" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func run(_ exe: String, _ args: [String]) throws -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// `alma project list` 里路径等于 `root` 的项目 id
    public static func project(for root: String, alma: String) throws -> String {
        let r = try run(alma, ["project", "list"])
        let want = URL(fileURLWithPath: root).standardizedFileURL.path
        for line in r.out.split(separator: "\n") {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let id = cols.first, cols.count >= 3 else { continue }
            // 路径可能带空格：取 id、名字之后到「[N threads]」之前的部分
            let rest = line.dropFirst(id.count).trimmingCharacters(in: .whitespaces)
            if rest.contains(want + "  [") || rest.hasSuffix(want) || rest.contains(" \(want) ") { return id }
        }
        throw Failure.noProject(root)
    }

    /// 在 Alma 里开线程跑这个角色，返回线程 id
    public static func spawn(_ role: Role, _ p: Params) throws -> (thread: String, title: String) {
        guard let alma = almaPath() else { throw Failure.noAlma }
        var p = p
        if p.project.isEmpty { p.project = try project(for: p.root, alma: alma) }
        let (title, prompt) = try render(role, p)
        let r = try run(alma, ["thread", "spawn", "--project", p.project, title, prompt])
        // 第一行是线程 id，第二行是「✅ Spawned …」
        guard r.status == 0, let id = r.out.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces),
              !id.isEmpty, !id.contains(" ") else { throw Failure.spawn(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return (id, title)
    }

    /// 拼参数：块（按成片顺序）、句数、下一轮的轮次
    public static func params(stream: StreamData, cut: Cut, blocks: [String]?, clipkit: String, root: String) -> Params {
        var seen = Set<String>()
        let all = cut.enabled.filter { seen.insert($0.id).inserted }
        let chosen = blocks.map { want in all.filter { want.contains($0.id) } } ?? all
        let lines = chosen.reduce(0) { $0 + (SubtitleDoc.load(stream.dir, block: $1.id)?.cues.count ?? 0) }
        var p = Params(streamID: stream.id, title: stream.info.title, blocks: chosen.map(\.id),
                       someBlocks: blocks != nil && chosen.count < all.count, lines: lines, clipkit: clipkit, root: root)
        p.pass = (chosen.map { Review.passes(stream.dir, block: $0.id) }.max() ?? 0) + 1
        return p
    }
}
