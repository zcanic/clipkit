import AppKit
import ClipCore
import SwiftUI

/// 块头上的「Agent」入口：按标准流程（SOP）把翻译交给 Alma，和命令行 `clipkit alma` 用同一套提示词模板。
struct AgentMenu: View {
    @Bindable var model: AppModel
    let seg: CutSegment
    @State private var busy = false
    @State private var report: Report?

    struct Report: Identifiable {
        let id = UUID()
        let title: String
        let detail: String
        let ok: Bool
        var alma = true
    }

    var body: some View {
        Menu {
            Button("交给 Alma：翻译这一块（翻译 → 两轮扫描 → 审校 → 重组断句）") { spawn(.coordinator, [seg.id]) }
            Button("交给 Alma：翻译整场") { spawn(.coordinator, nil) }
            Button("交给 Alma：这一块再扫一轮") { spawn(.rescan, [seg.id]) }
            Button("交给 Alma：这一块重组断句") { spawn(.regroup, [seg.id]) }
            Divider()
            Button("复制这一块的提示词") { copy(.coordinator, [seg.id]) }
            Button("编辑提示词模板…") { NSWorkspace.shared.open(AgentSOP.promptsDir(model.library.root)) }
            Button("打开 Alma") { openAlma() }
        } label: {
            // 固定尺寸：忙 / 不忙只换图标的样子，块头高度和宽度不变
            Image(systemName: "sparkles")
                .symbolEffect(.pulse, options: .repeating, isActive: busy)
                .frame(width: 18, height: 18)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(busy)
        .help("交给 agent 翻译：按 .claude/skills/clip-translate/prompts 里的标准流程在 Alma 里开线程")
        .popover(item: $report, arrowEdge: .bottom) { r in
            VStack(alignment: .leading, spacing: 8) {
                Label(r.title, systemImage: r.ok ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(r.ok ? Color.primary : Color.orange)
                Text(r.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if r.ok, r.alma {
                    HStack {
                        Spacer()
                        Button("打开 Alma") { openAlma(); report = nil }.buttonStyle(.quietProminent)
                    }
                }
            }
            .padding(12).frame(width: 320)
        }
    }

    private func params(_ blocks: [String]?) -> AgentSOP.Params? {
        guard let s = model.loaded?.data, let cut = model.cut else { return nil }
        let root = model.library.root
        let cli = root.appendingPathComponent("ClipKit/.build/release/clipkit").path
        return AgentSOP.params(stream: s, cut: cut, blocks: blocks, clipkit: cli, root: root.path)
    }

    private func spawn(_ role: AgentSOP.Role, _ blocks: [String]?) {
        guard let p = params(blocks) else { return }
        busy = true
        Task {
            let r = await Task.detached { Result { try AgentSOP.spawn(role, p) } }.value
            busy = false
            switch r {
            case .success(let (thread, title)):
                report = Report(title: "Alma 开工了：\(title)",
                                detail: "线程 \(thread)。字幕写进来是草稿（靛蓝色），这里 2 秒内能看到；做完会在 Alma 里汇报。",
                                ok: true)
            case .failure(let e):
                report = Report(title: "没开成", detail: (e as? AgentSOP.Failure)?.description ?? "\(e)", ok: false)
            }
        }
    }

    private func copy(_ role: AgentSOP.Role, _ blocks: [String]?) {
        guard let p = params(blocks) else { return }
        do {
            let (_, prompt) = try AgentSOP.render(role, p)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(prompt, forType: .string)
            report = Report(title: "提示词复制好了", detail: "贴进任何 agent（Alma、Claude Code）都能按同一套流程做。", ok: true, alma: false)
        } catch {
            report = Report(title: "没复制成", detail: (error as? AgentSOP.Failure)?.description ?? "\(error)", ok: false)
        }
    }

    private func openAlma() {
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.yetone.alma") {
            NSWorkspace.shared.openApplication(at: app, configuration: .init())
        }
    }
}
