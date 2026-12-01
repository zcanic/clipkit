import AVKit
import ClipCore
import Foundation
import Observation

/// 直播库里一场的概要（侧边栏用）。
struct StreamSummary: Identifiable, Hashable {
    let id: String
    let title: String
    let shortTitle: String
    let uploadDate: String
}

/// 当前打开的一场：原始数据 + 信号 + 候选。
struct LoadedStream {
    let data: StreamData
    let signals: Signals
    /// 候选（按分钟取整）：有弹幕时来自粗筛 Triage，没有才退回旧的分钟级综合分
    let peaks: [Peak]
    /// 粗筛结果：「粗筛」轨、候选段、候选栏里的「为什么」
    var triage: Triage? = nil
    /// 和 peaks 一一对应的粗筛峰（退回旧分数时为空）
    var notes: [TriagePeak] = []
    /// 嵌入（缓存有效时才有）
    let embeddings: EmbeddingIndex?
    let drift: [Double]
    let chapters: [Int]

    /// 一次算齐：分钟级信号（画轨道）+ 粗筛（排候选）
    static func make(data: StreamData, loudness: Loudness?, embeddings: EmbeddingIndex?) -> LoadedStream {
        let sig = Signals.compute(data, loudness: loudness)
        var opts = TriageOptions()
        opts.topPeaks = 12
        let t = Triage.compute(data, loudness: loudness, options: opts)
        var peaks: [Peak] = [], notes: [TriagePeak] = []
        for p in t.peaks {
            let a = Int(p.start / 60), b = max(a, Int((p.end - 0.01) / 60))
            // 两个峰落在同一段分钟里只留分高的那个（已按分数排好）
            if peaks.contains(where: { $0.first == a && $0.last == b }) { continue }
            peaks.append(Peak(first: a, last: b, score: p.score))
            notes.append(p)
        }
        if peaks.isEmpty { peaks = sig.peaks(top: 12); notes = [] }
        return LoadedStream(data: data, signals: sig, peaks: peaks, triage: t, notes: notes, embeddings: embeddings,
                            drift: embeddings?.drift() ?? [], chapters: embeddings?.boundaries() ?? [])
    }
}

enum Workspace: String, CaseIterable, Identifiable {
    case triage = "粗筛", scout = "侦察", cut = "剪辑"
    var id: String { rawValue }
}

@MainActor @Observable
final class AppModel {
    let library: Library
    var streams: [StreamSummary] = []
    var selectedID: String? {
        didSet {
            guard selectedID != oldValue else { return }
            if let selectedID { Self.remember(selectedID, "lastStream") }
            open(selectedID)
        }
    }

    /// 上次关掉时开着的场次 / 页面 / 块：下次启动接着来。无界面任务、截图、测速时不记（它们会随便切）
    static let remembers = !ProcessInfo.processInfo.environment.keys.contains {
        $0 == "CLIPKIT_JOB" || $0.hasPrefix("CLIPKIT_SNAPSHOT") || $0.hasPrefix("CLIPKIT_BENCH")
    }
    static func remember(_ value: String, _ key: String) {
        if remembers { UserDefaults.standard.set(value, forKey: key) }
    }
    static func recalled(_ key: String) -> String? { remembers ? UserDefaults.standard.string(forKey: key) : nil }
    var loaded: LoadedStream?
    var loading = false
    var workspace: Workspace = .scout {
        didSet {
            guard workspace != oldValue else { return }
            Self.remember(workspace.rawValue, "lastWorkspace")
            // 停播、交焦点、打开字幕块放到这一帧之后：切页那一帧只翻 isHidden
            let old = oldValue, ws = workspace
            DispatchQueue.main.async { [weak self] in self?.afterSwitch(from: old, to: ws) }
        }
    }

    func afterSwitch(from old: Workspace, to ws: Workspace) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        switch old {
        case .scout: stopPlayer()
        case .cut: subs.pause(); cutPreview.stop()
        case .triage: break
        }
        if ws == .triage { pool.refresh(library) }
        if ws == .cut, loaded != nil, !loading { subs.open(subs.blockID ?? cutSelection ?? cut?.enabled.first?.id) }
    }

    /// 选区（分钟，含两端）
    var selection: ClosedRange<Int>?

    /// 割点
    var cut: Cut?
    var cutSelection: String? {
        didSet {
            guard let id = cutSelection, id != oldValue else { return }
            if let s = selectedID { Self.remember(id, "lastBlock.\(s)") }
            if previewingCut { cutPreview.seek(toBlock: id) }
            // 剪辑页下半部分就是这一块的字幕编辑器
            subs.open(id)
        }
    }
    /// 割点页下半部分：选中段详情 / 成片预览
    var previewingCut = false { didSet { if !previewingCut { cutPreview.stop() } } }
    let cutPreview = CutPreviewModel()

    /// 搜索
    var query = ""
    var results: [HybridSearch.Hit] = []
    var searching = false

    /// 一次性的提示（导入 cookie 等）
    var jobLine: String?
    var jobError: String?
    let jobs: JobQueue
    /// YouTube 登录来源："chrome" 等浏览器名 = 每次现读浏览器；"" = 用 cookies.txt
    /// ⌘E 送进达芬奇时字幕怎么放
    var resolveSubs: ResolveBridge.SubtitleMode = ResolveBridge.SubtitleMode(rawValue: UserDefaults.standard.string(forKey: "resolveSubs") ?? "") ?? .zh {
        didSet { UserDefaults.standard.set(resolveSubs.rawValue, forKey: "resolveSubs") }
    }
    var cookieBrowser: String = UserDefaults.standard.string(forKey: "cookieBrowser") ?? "chrome" {
        didSet { UserDefaults.standard.set(cookieBrowser, forKey: "cookieBrowser"); jobs.sidecar = sidecar }
    }
    var sidecar: Sidecar { Sidecar(library: library, browser: cookieBrowser) }
    var loginCheck: String?
    let thumbs = Thumbnails()
    @ObservationIgnored private(set) var subs: SubtitleEditor!
    /// 预览时刻（悬停轨道、台词、胶片条时更新），nil 表示跟随选区/选中段
    var previewTime: Seconds?

    // 播放
    var player: AVPlayer?
    var playerOrigin: Seconds = 0
    /// 预览正在播的整场时刻（播放时每 0.25 秒更新；没在播为 nil）：侦察页台词 / 弹幕跟着它走
    var playerTime: Seconds?
    @ObservationIgnored var playerObserver: Any?
    var playerLoading = false
    var playerError: String?
    var streamURL: (id: String, url: URL, at: Date)?

    /// 上次读/写 cut.json 时它的修改时间：外部（命令行、agent）改了就重新加载
    var cutStamp: Date?
    /// cut.json 读不出来时那份坏文件的修改时间（同一份只提示一次）
    var cutBrokenStamp: Date?

    init(library: Library = .locate()) {
        self.library = library
        self.jobs = JobQueue(sidecar: Sidecar(library: library, browser: UserDefaults.standard.string(forKey: "cookieBrowser") ?? "chrome"))
        thumbs.requestFetch = { [weak self] level, a, b in self?.fetchStoryboard(level, from: a, to: b) }
        subs = SubtitleEditor(app: self)
        // 每 2 秒看一眼 cut.json 有没有被外部改过
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(2))
                self?.reloadCutIfChangedOnDisk()
                self?.subs?.reloadIfChangedOnDisk()
            }
        }
        refresh()
        jobs.onFinished = { [weak self] item in self?.jobFinished(item) }
        if let w = Self.recalled("lastWorkspace").flatMap(Workspace.init(rawValue:)) { workspace = w }
        let last = Self.recalled("lastStream")
        selectedID = streams.first { $0.id == last }?.id ?? streams.first?.id
        open(selectedID)
    }

    /// 故事板很小（sb1 整场约 5 MB，sb0 一张约 80 KB），不进任务队列，免得排在转写后面
    func fetchStoryboard(_ level: String, from: Seconds? = nil, to: Seconds? = nil) {
        guard let dir = thumbs.streamDir, let sb = Storyboard.level(level, in: dir) else { return }
        let range = (from != nil && to != nil) ? sb.sheets(covering: from!, to!) : nil
        Task {
            let n = await Task.detached(priority: .utility) { (try? sb.fetch(streamDir: dir, sheets: range)) ?? 0 }.value
            if n > 0, self.thumbs.streamDir == dir { self.thumbs.refresh() }
        }
    }

    /// 设置页的「测试」：用当前登录方式解析一个视频的串流地址
    func testLogin() {
        guard let id = loaded?.data.id ?? streams.first?.id else { loginCheck = "先在库里打开一场"; return }
        loginCheck = "测试中…"
        let sc = sidecar
        Task {
            let r: Result<URL, Error> = await Task.detached { Result { try sc.previewURL(id: id) } }.value
            switch r {
            case .success: self.loginCheck = "✓ 登录可用"
            case .failure(let e): self.loginCheck = "\(e)"
            }
        }
    }

    func refresh() {
        streams = library.streamIDs().compactMap { id in
            guard let info = try? JSONDecoder().decode(StreamInfo.self, from: Data(contentsOf: library.streamsDir.appendingPathComponent("\(id)/src/src.info.json"))) else { return nil }
            return StreamSummary(id: id, title: info.title, shortTitle: Self.shortTitle(info.title), uploadDate: info.uploadDate ?? "")
        }.sorted { $0.uploadDate > $1.uploadDate }
    }

    /// 【Minecraft】ミリ鯖で畑作りしながら雑談したい(∂ω∂)【鹿乃まほろ/ミリプロ】 → ミリ鯖で畑作りしながら雑談したい
    nonisolated static func shortTitle(_ t: String) -> String {
        var s = t.replacingOccurrences(of: #"【[^】]*】"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces).isEmpty ? t : s.trimmingCharacters(in: .whitespaces)
    }

    /// 有整场音频但还没算过响度：后台算一遍（6 小时约 10 秒），算完加上「声」轨、重排候选
    private func computeLoudness(_ r: LoadedStream) {
        let dir = r.data.dir, data = r.data
        guard !Loudness.sources(streamDir: dir).isEmpty else { return }
        Task {
            let emb = r.embeddings
            let next: LoadedStream? = await Task.detached(priority: .utility) {
                guard let l = try? await Loudness.compute(streamDir: dir, duration: data.duration) else { return nil }
                try? l.save(to: dir)
                return LoadedStream.make(data: data, loudness: l, embeddings: emb)
            }.value
            guard let next, let cur = self.loaded, cur.data.id == data.id else { return }
            self.loaded = next
        }
    }

    func open(_ id: String?, keepSelection: Bool = false) {
        if id != loaded?.data.id { subs?.reset() }
        guard let id else { loaded = nil; return }
        loading = loaded?.data.id != id
        let kept = keepSelection ? selection : nil
        if !keepSelection { selection = nil }
        let lib = library
        Task {
            let result: LoadedStream? = await Task.detached(priority: .userInitiated) {
                guard let data = try? lib.load(id) else { return nil }
                let emb = EmbeddingIndex.load(from: data.dir).flatMap { $0.fingerprint == EmbeddingIndex.fingerprint(of: data) ? $0 : nil }
                return LoadedStream.make(data: data, loudness: Loudness.load(from: data.dir), embeddings: emb)
            }.value
            guard self.selectedID == id else { return }
            self.loaded = result
            self.loading = false
            self.loadCut()
            if let r = result {
                self.thumbs.attach(r.data.dir)
                if self.workspace == .cut { self.subs.open(self.cutSelection ?? self.cut?.enabled.first?.id) }
                if !self.thumbs.hasFilmstrip { self.fetchStoryboard("sb1") }
            }
            if let p = self.pendingSelection { self.selection = p; self.pendingSelection = nil }
            else if let kept { self.selection = kept }
            else if let first = result?.peaks.first { self.selection = first.first...first.last }
            self.results = []
            // 没有嵌入缓存（或台词变了）就自动排一个嵌入任务，几秒钟
            if let r = result, r.embeddings == nil, r.data.transcriptSource != .none {
                self.jobs.enqueue(.embed(id: id))
            }
            if let r = result, !r.signals.hasLoud { self.computeLoudness(r) }
        }
    }

    // MARK: 任务

    /// 粗筛页 → 侦察页：打开这场，可选地选中一段（整场秒）
    func openInScout(_ id: String, range: ClosedRange<Seconds>? = nil) {
        let r = range.map { Int($0.lowerBound / 60)...max(Int($0.lowerBound / 60), Int(($0.upperBound - 0.01) / 60)) }
        workspace = .scout
        if selectedID == id, loaded?.data.id == id {
            if let r { selection = r }
        } else {
            pendingSelection = r
            selectedID = id
        }
    }

    /// 打开别的场次时，载入完成后要选中的范围（粗筛页点进来的）
    var pendingSelection: ClosedRange<Int>?
    /// 粗筛页
    let pool = PoolModel()

    func scout(_ url: String) {
        guard Sidecar.videoID(from: url) != nil else { jobError = "认不出这个链接"; return }
        jobError = nil
        jobs.enqueue(.scout(url: url))
    }

    func runSearch() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard let s = loaded, !q.isEmpty else { results = []; return }
        searching = true
        Task {
            let hits = await Task.detached(priority: .userInitiated) {
                HybridSearch(stream: s.data, index: s.embeddings).search(q, k: 12)
            }.value
            guard self.query.trimmingCharacters(in: .whitespaces) == q else { return }
            self.results = hits
            self.searching = false
            if let top = hits.first { self.selection = max(0, top.minute - 1)...top.minute + 1 }
        }
    }

    func fetchComments() {
        guard let id = selectedID else { return }
        jobs.enqueue(.comments(id: id))
    }

    func transcribeAll() {
        guard let id = selectedID else { return }
        jobs.enqueue(.asrFull(id: id))
    }

    /// 转写剪辑里的块（不给 = 所有启用的块）：只补没 ASR 的部分，本地有素材就直接切、不下载
    func transcribeCut(_ blocks: [String] = []) {
        guard let id = selectedID, cut?.enabled.isEmpty == false else { return }
        jobs.enqueue(.asrCut(id: id, blocks: blocks))
    }

    /// 剪辑块里还要转写多少、其中要下载多少（菜单上显示）
    func cutASRPlan(_ blocks: [String] = []) -> (total: Seconds, download: Seconds)? {
        guard let s = loaded?.data, let cut else { return nil }
        let segs = blocks.isEmpty ? cut.enabled : cut.segments.filter { blocks.contains($0.id) }
        let p = ASRPlan.make(stream: s, ranges: ASRPlan.blockRanges(segs))
        let d = { (x: ASRPlan.Piece) in x.range.upperBound - x.range.lowerBound }
        return (p.reduce(0) { $0 + d($1) }, p.filter { $0.local == nil }.reduce(0) { $0 + d($1) })
    }

    func transcribeSelection() {
        guard let id = selectedID, let s = selection else { return }
        jobs.enqueue(.asrRange(id: id, from: Double(s.lowerBound) * 60, to: Double(s.upperBound + 1) * 60))
    }

    private func jobFinished(_ item: JobItem) {
        if case .scan = item.kind { pool.refresh(library); return }
        guard let id = item.kind.streamID else { return }
        if case .scout = item.kind { pool.refresh(library) }
        refresh()
        if case .scout = item.kind {
            selectedID = id
        } else if id == selectedID {
            open(id, keepSelection: true)
        }
    }

    func importCookies(from url: URL) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        do {
            let r = try Cookies.importNetscape(from: url, to: sidecar.cookies)
            jobError = nil
            jobLine = "已导入 \(r.kept) 行 YouTube cookie"
            Task { try? await Task.sleep(for: .seconds(3)); self.jobLine = nil }
        } catch {
            jobError = "\(error)"
        }
    }

    // MARK: 选区内容

    /// 选区里的台词。ASR 常把一句话切成「ませ」「ん」这样的碎片，
    /// 显示时把间隔很短的相邻碎片接成一句（只影响显示，不改原始时间戳）。
    func lines(in range: ClosedRange<Int>) -> [Cue] {
        guard let d = loaded?.data else { return [] }
        let a = Double(range.lowerBound) * 60, b = Double(range.upperBound + 1) * 60
        var out: [Cue] = []
        for c in d.transcript where c.start >= a && c.start < b {
            // 普通碎片：间隔 <1.2 秒就接上；只有一两个字的碎片（「ませ」「ん」）放宽到 3 秒
            let tiny = (out.last?.text.count ?? 99) <= 3 || c.text.count <= 3
            if var last = out.last, d.origin(of: last) == d.origin(of: c), c.start - last.end < (tiny ? 3 : 1.2), last.text.count + c.text.count <= 36,
               !last.text.hasSuffix("。"), !last.text.hasSuffix("？"), !last.text.hasSuffix("！") {
                last.text += c.text
                last.end = c.end
                out[out.count - 1] = last
            } else {
                out.append(c)
            }
        }
        return out
    }

    func origin(_ c: Cue) -> TranscriptSource {
        loaded?.data.origin(of: c) ?? .asr
    }

    func chat(in range: ClosedRange<Int>) -> [ChatMessage] {
        guard let d = loaded?.data else { return [] }
        let a = Double(range.lowerBound) * 60, b = Double(range.upperBound + 1) * 60
        return d.chat.filter { $0.time >= a && $0.time < b && !$0.text.isEmpty }
    }
}
