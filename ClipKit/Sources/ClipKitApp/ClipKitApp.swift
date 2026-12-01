import AppKit
import ClipCore
import SwiftUI

@main
struct ClipKitApp: App {
    @State private var model = AppModel()

    init() {
        // 以裸可执行文件运行（swift run）时也要有菜单栏和 Dock 图标
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        Window("ClipKit", id: "main") {
            RootView(model: model)
                .environment(model)
                .frame(minWidth: 1080, minHeight: 680)
                .onAppear { NSApp.activate(ignoringOtherApps: true) }
                .task { await HeadlessJob.runIfRequested(model); await Snapshots.runIfRequested(model); await SwitchBench.runIfRequested(model) }
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(after: .newItem) {
                Button("刷新直播库") { model.refresh() }.keyboardShortcut("r")
            }
            CommandGroup(replacing: .undoRedo) {
                // 剪辑页且不在文字框里输入时，撤销的是字幕编辑；否则交给文字框
                Button("撤销") {
                    if model.workspace == .cut, !(NSApp.keyWindow?.firstResponder is NSText) { model.subs.undo() }
                    else { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) }
                }.keyboardShortcut("z")
                Button("重做") {
                    if model.workspace == .cut, !(NSApp.keyWindow?.firstResponder is NSText) { model.subs.redo() }
                    else { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) }
                }.keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {
                Button("导出字幕 SRT") { model.subs.exportBlock() }
                    .keyboardShortcut("s")
                    .disabled(model.workspace != .cut)
            }
            CommandMenu("字幕") {
                Button("上一条") { model.subs.select(offset: -1); model.subs.focusZH = true }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                Button("下一条") { model.subs.advance() }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                Button("重播当前条") { model.subs.playSelected() }
                    .keyboardShortcut("j")
                Divider()
                Button("切分（播放头处）") { model.subs.split() }
                Button("与下一条合并") { model.subs.mergeNext() }
                Button("从台词重新生成初稿") { model.subs.redraft() }
            }
            CommandMenu("剪辑") {
                Button("加入剪辑") { model.addSelectionToCut() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.selection == nil || model.workspace != .scout)
                Divider()
                Button("下载素材") { model.fetchCutMedia() }
                    .disabled(model.cut?.enabled.isEmpty ?? true)
                Button("导出到达芬奇…") { model.exportToResolve() }
                    .keyboardShortcut("e")
                    .disabled(model.cut?.enabled.isEmpty ?? true)
                Button("刷新达芬奇里的字幕") { model.refreshResolveSubs() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.cut?.enabled.isEmpty ?? true)
            }
            CommandMenu("转写") {
                Button("转写剪辑里的块") { model.transcribeCut() }
                    .disabled(model.cut?.enabled.isEmpty ?? true)
                Button("转写选区") { model.transcribeSelection() }
                    .keyboardShortcut("t")
                    .disabled(model.selection == nil)
                Button("整场转写") { model.transcribeAll() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                    .disabled(model.loaded == nil)
            }
        }

        Settings {
            SettingsView(model: model)
        }
    }
}

struct RootView: View {
    @Bindable var model: AppModel
    @State private var showInspector = true

    var selectionLabel: String {
        guard let s = model.selection else { return "转写选区" }
        return "转写选区 \(TimeFormat.hms(Double(s.lowerBound) * 60))–\(TimeFormat.hms(Double(s.upperBound + 1) * 60))"
    }

    /// 「转写剪辑里的块」后面写还要转多少、要不要下载（菜单打开时才算）
    var cutASRLabel: String {
        guard let p = model.cutASRPlan() else { return "转写剪辑里的块" }
        if p.total < 1 { return "剪辑里的块都转写过了" }
        return "转写剪辑里的块（还有 \(TimeFormat.hms(p.total))" + (p.download > 0 ? "，要下载 \(TimeFormat.hms(p.download)) 音频）" : "，全部本地切）")
    }

    var transcriptHelp: String {
        switch model.loaded?.data.transcriptSource {
        case .asr?: return "台词：整场 ASR"
        case .mixed?: return "台词：部分 ASR，其余 YouTube 字幕"
        case .youtube?: return "台词：YouTube 自动字幕"
        default: return "没有台词"
        }
    }

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model)
                .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        } detail: {
            // 照 FlowDown 的做法：两页各是一个常驻的 AppKit 视图，切换只翻 isHidden——
            // 被藏起来的那页 AppKit 不画、不接点击，SwiftUI 也不用重算它；没有淡入淡出（实测淡入、
            // 整页翻 allowsHitTesting、换工具栏按钮各要十几到三十几毫秒，切一次卡 100 ms 左右）。
            PageStack(model: model, workspace: model.workspace, showInspector: $showInspector)
        }
        .searchable(text: $model.query, placement: .toolbar, prompt: "搜台词和弹幕")
        .onSubmit(of: .search) { model.runSearch() }
        .task(id: model.query) {
            // 停止输入 0.4 秒后自动搜索
            guard !model.query.isEmpty else { model.results = []; return }
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { model.runSearch() }
        }
        .navigationTitle(model.loaded.map { AppModel.shortTitle($0.data.info.title) } ?? "ClipKit")
        .navigationSubtitle(model.loaded.map { TimeFormat.hms($0.data.duration) } ?? "")
        .toolbar {
            ToolbarItem(placement: .principal) {
                WorkspaceTabs(selection: $model.workspace)
            }
            .sharedBackgroundVisibility(.hidden)
            // 工具栏两页一样：换按钮会让整条工具栏重新排版（实测每次十几毫秒），所以不按页增减
            if let c = model.cut {
                // 长度只是读数，不是按钮：单独一项、不套玻璃底，和左边的切换、右边的按钮各隔开
                ToolbarSpacer(.fixed)
                ToolbarItem {
                    CutLength(total: c.total, estimate: model.loaded.map { Speech.estimate(c, stream: $0.data) })
                        .padding(.horizontal, 6)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.fixed)
                ToolbarItemGroup {
                    Toggle(isOn: Binding(get: { model.previewingCut && model.workspace == .cut },
                                         set: { on in if on { model.workspace = .cut }; model.previewingCut = on })) {
                        Label("成片", systemImage: "play.rectangle")
                    }
                    .help("把剪辑里的块拼起来直接播（完整 / 紧缩）；在侦察页点会切到剪辑页")
                    Button { model.exportToResolve() } label: { Label("导出到达芬奇", systemImage: "square.and.arrow.up") }
                        .help("完整版和紧缩版各一套 FCPXML + SRT（⌘E）；素材不全会先自动排下载")
                }
            }
            ToolbarItemGroup {
                // 不常用的收进一个菜单：转写、手动下载素材
                Menu {
                    Button(cutASRLabel) { model.transcribeCut() }
                        .disabled(model.cut?.enabled.isEmpty ?? true)
                    Button("整场转写") { model.transcribeAll() }
                        .disabled(model.loaded == nil)
                    Button(selectionLabel) { model.transcribeSelection() }
                        .disabled(model.selection == nil)
                    Divider()
                    Button("下载剪辑要用的素材") { model.fetchCutMedia() }
                        .disabled(model.cut == nil)
                    Button("抓评论（纯文字，粗筛用）") { model.fetchComments() }
                        .disabled(model.loaded == nil)
                } label: {
                    Label("转写", systemImage: "waveform")
                }
                .help(transcriptHelp)
                JobsToolbarButton(queue: model.jobs)
                Button {
                    // 候选栏属于侦察页：在剪辑页点就切回侦察页并打开
                    if model.workspace != .scout { model.workspace = .scout; showInspector = true } else { showInspector.toggle() }
                } label: { Image(systemName: "sidebar.right") }
                    .help("候选")
            }
        }
    }
}


/// 两页叠在一个 AppKit 容器里，各自一个 NSHostingView，切换只翻 isHidden（FlowDown 切会话就是这么做的）。
/// 页面状态（滚动位置、选中、播放头）都留着；剪辑页第一次切过去才建。
private struct PageStack: NSViewRepresentable {
    let model: AppModel
    let workspace: Workspace
    @Binding var showInspector: Bool

    func makeNSView(context: Context) -> PageContainer { PageContainer() }

    func updateNSView(_ v: PageContainer, context: Context) {
        let model = self.model
        if v.scout == nil {
            let binding = $showInspector
            v.scout = v.host(AnyView(
                ScoutView(model: model)
                    // 候选栏只属于侦察页：挂在侦察页自己身上
                    .inspector(isPresented: binding) {
                        // 实底：macOS 26 的检查器默认是玻璃，会透出底下的东西（报错文字、曲线）染色
                        CandidatesInspector(model: model)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: .windowBackgroundColor))
                            .inspectorColumnWidth(min: 240, ideal: 300, max: 380)
                    }
                    .environment(model)))
        }
        if workspace == .triage, v.triage == nil {
            v.triage = v.host(AnyView(TriagePage(model: model).environment(model)))
        }
        if workspace == .cut, v.cut == nil {
            v.cut = v.host(AnyView(CutView(model: model).environment(model)))
        }
        v.show(workspace)
    }
}

private final class PageContainer: NSView {
    var scout: NSHostingView<AnyView>?
    var cut: NSHostingView<AnyView>?
    var triage: NSHostingView<AnyView>?

    func host(_ root: AnyView) -> NSHostingView<AnyView> {
        let h = NSHostingView(rootView: root)
        // 尺寸由外面定（窗口最小尺寸在根视图上），不让页面的理想尺寸反过来撑窗口
        h.sizingOptions = []
        h.frame = bounds
        h.autoresizingMask = [.width, .height]
        addSubview(h)
        return h
    }

    func show(_ ws: Workspace) {
        scout?.isHidden = ws != .scout
        cut?.isHidden = ws != .cut
        triage?.isHidden = ws != .triage
    }
}


/// 粗筛 / 侦察 / 剪辑：三个文字标签，不套胶囊。选中的用正文色加粗、下面一道短横线；⌘1 / ⌘2 / ⌘3 切换。
private struct WorkspaceTabs: View {
    @Binding var selection: Workspace
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 18) {
            ForEach(Array(Workspace.allCases.enumerated()), id: \.element) { i, w in
                let on = w == selection
                Button { selection = w } label: {
                    Text(w.rawValue)
                        .font(.system(size: 13, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                        .padding(.vertical, 6)
                        .overlay(alignment: .bottom) {
                            if on {
                                Capsule().fill(Color.accentColor).frame(width: 16, height: 2.5)
                                    .matchedGeometryEffect(id: "bar", in: ns)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                .help("\(w.rawValue)（⌘\(i + 1)）")
            }
        }
        .padding(.horizontal, 10)
        .animation(.snappy(duration: 0.18), value: selection)
    }
}
