import AppKit
import AVFoundation
import ClipCore
import Foundation
import Observation

/// 字幕页的状态：当前块、字幕文档、选中条、播放头、波形、播放器、撤销栈。
@MainActor @Observable
final class SubtitleEditor {
    var blockID: String?
    var doc: SubtitleDoc?
    var selected: UUID?
    /// 播放头（整场时间）
    var time: Seconds = 0
    var playing = false
    var wave: Waveform?
    var waveLoading = false
    /// 时间轴可见范围
    var viewStart: Seconds = 0
    var viewSpan: Seconds = 30
    var media: LocalMedia?
    /// 可见范围的频谱（只算 ≤3 分钟的范围）
    var spectro: (start: Seconds, end: Seconds, image: CGImage)?
    @ObservationIgnored private var spectroKey = ""
    @ObservationIgnored private var spectroTask: Task<Void, Never>?
    @ObservationIgnored private var waveTask: Task<Void, Never>?
    var player: AVPlayer?
    var message: String?
    /// 选中一条就从头播放它
    var autoPlay = UserDefaults.standard.object(forKey: "subAutoPlay") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoPlay, forKey: "subAutoPlay") }
    }
    /// 请检查器把光标放进中文框（菜单「下一条」等用）
    var focusZH = false
    /// 播放时跳过要剪掉的地方（= 成片里的样子）
    var skipCuts = UserDefaults.standard.object(forKey: "subSkipCuts") as? Bool ?? true {
        didSet { UserDefaults.standard.set(skipCuts, forKey: "subSkipCuts") }
    }
    /// 正在 ⇧ 拖出的剪切范围（时间轴画出来）
    var pendingCut: ClosedRange<Seconds>?

    private var undoStack: [SubtitleDoc] = []
    private var redoStack: [SubtitleDoc] = []
    private var timeObserver: Any?
    /// 拖动时的「追着跳」：同一时间只发一次精确 seek，跳完再跳到最新的位置。
    /// 每帧都发 seek 会把前一个取消掉，长距离拖时 AVPlayer 一直在找关键帧，声音和画面就停了
    private var seeking = false
    private var pendingSeek: Seconds?
    private var stopAt: Seconds?
    private(set) weak var app: AppModel?

    init(app: AppModel) { self.app = app }

    var block: CutSegment? {
        guard doc?.streamID == app?.loaded?.data.id else { return nil }
        return app?.cut?.segments.first { $0.id == blockID }
    }

    /// 换了一场：清空，等字幕页重新打开
    func reset() { blockID = nil; doc = nil; wave = nil; spectro = nil; spectroKey = ""; selected = nil; message = nil; teardownPlayer() }
    var selectedCue: SubCue? { doc?.cues.first { $0.id == selected } }
    var current: SubCue? { doc?.cues.first { $0.start <= time && time < $0.end } }

    // MARK: 打开一块

    func open(_ id: String?) {
        guard let app, let s = app.loaded, let id, let seg = app.cut?.segments.first(where: { $0.id == id }) else {
            blockID = nil; doc = nil; teardownPlayer(); return
        }
        // 同一块再打开（比如 ASR 跑完、整场重新载入）：只看看有没有新 ASR 可换
        if id == blockID, doc?.streamID == s.data.id { adoptASR(); return }
        blockID = id
        undoStack = []; redoStack = []
        stamp = Self.mtime(SubtitleDoc.url(s.data.dir, block: id))
        if let d = SubtitleDoc.load(s.data.dir, block: id) { doc = d } else {
            doc = SubtitleDoc.draft(stream: s.data, block: seg)
            save()
        }
        selected = doc?.cues.first?.id
        time = seg.start
        viewStart = seg.start
        // 默认看 20 秒：字幕块够宽，文字放得下
        viewSpan = min(20, max(8, seg.duration))
        message = nil
        adoptASR()
        loadWave(stream: s.data, seg: seg)
        setupPlayer(stream: s.data, seg: seg)
    }

    private func loadWave(stream: StreamData, seg: CutSegment) {
        wave = nil
        waveTask?.cancel(); waveTask = nil
        waveLoading = false
        let cache = stream.dir.appendingPathComponent("subs/\(seg.id).peaks")
        if let w = Waveform.load(from: cache), w.start <= seg.start + 0.05, w.end >= seg.end - 0.05 { wave = w; return }
        guard let media = LocalMedia.find(streamDir: stream.dir, from: seg.start, to: seg.end) else { return }
        waveLoading = true
        let id = seg.id
        waveTask?.cancel()
        waveTask = Task {
            let w = try? await Waveform.compute(media: media, from: seg.start, to: seg.end)
            guard self.blockID == id, !Task.isCancelled else { return }
            self.wave = w
            self.waveLoading = false
            try? w?.save(to: cache)
        }
    }

    // MARK: 频谱：可见范围变了就重算（停 150 ms 再算，拖动时不卡）

    static let spectroMaxSpan: Seconds = 180

    @ObservationIgnored private var lastWidth = 0

    func requestSpectrogram(width: Int) {
        if width > 10 { lastWidth = width }
        // 播放器还没就绪（media 为空）时先记下宽度，attach 之后再补算
        guard width > 10, let blockMedia = localAudio else { return }
        let a = viewStart, span = viewSpan
        guard span <= Self.spectroMaxSpan else { spectro = nil; spectroKey = ""; return }
        let key = "\(Int(a * 20))-\(Int(span * 20))-\(width)"
        guard key != spectroKey else { return }
        spectroKey = key
        spectroTask?.cancel()
        spectroTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let cols = min(width, 2400)
            // 直接 await（不套 Task.detached）：视图又变了、这个 Task 被取消时，正在读的音频也跟着停下，不会越积越多
            guard let samples = try? await PCM.read(media: blockMedia, from: a, to: a + span), !Task.isCancelled else { return }
            let img: CGImage? = await Task.detached(priority: .userInitiated) {
                Spectrogram.compute(samples: samples, from: a, to: a + span, columns: cols).image()
            }.value
            guard !Task.isCancelled, self.spectroKey == key, let img else { return }
            self.spectro = (a, a + span, img)
        }
    }

    /// 频谱和波形只用本地文件（串流的不读）
    private var localAudio: LocalMedia? { media?.url.isFileURL == true ? media : nil }

    // MARK: 播放：本地视频 → 本地音频（画面用故事板）→ 串流

    private func setupPlayer(stream: StreamData, seg: CutSegment) {
        if let m = LocalMedia.find(streamDir: stream.dir, from: seg.start, to: seg.end) {
            // 换块时同一个文件：留着播放器，只跳过去（不重建、画面不黑一下）
            if m == media, let p = player {
                p.pause(); playing = false; stopAt = nil
                seek(seg.start)
                return
            }
            // 换文件：直接换上新播放器，不先置空（置空那一帧画面会跳成故事板再跳回来）。画面那边等新的一帧出来才换掉旧的
            media = m
            attach(AVPlayer(url: m.url))
            seek(seg.start)
            return
        }
        teardownPlayer()
        // 没有本地媒体：串流（需要 cookie）
        let sidecar = app!.sidecar, sid = stream.id
        message = "没有本地素材，正在获取串流…"
        Task {
            let r: Result<URL, Error> = await Task.detached { Result { try sidecar.previewURL(id: sid) } }.value
            guard self.blockID == seg.id else { return }
            switch r {
            case .success(let u):
                self.media = LocalMedia(url: u, fileStart: 0, hasVideo: true)
                self.attach(AVPlayer(url: u)); self.seek(seg.start); self.message = nil
            case .failure(let e):
                self.message = "\(e)"
            }
        }
    }

    private func attach(_ p: AVPlayer) {
        if let o = timeObserver { player?.removeTimeObserver(o) }
        timeObserver = nil
        player?.pause()
        playing = false; stopAt = nil
        seeking = false; pendingSeek = nil
        player = p
        if lastWidth > 0 { spectroKey = ""; requestSpectrogram(width: lastWidth) }
        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, let m = self.media else { return }
                let now = m.fileStart + t.seconds
                self.time = now
                self.playing = p.rate != 0
                if let stop = self.stopAt, now >= stop { p.pause(); self.stopAt = nil; self.playing = false }
                // 试看成片：播到要剪掉的地方直接跳过去（只播一句时不跳）
                if self.playing, self.skipCuts, self.stopAt == nil, let r = self.removal(at: now), r.range.upperBound - now > 0.1 {
                    self.seek(r.range.upperBound)
                }
                // 播放头跑出可见范围时翻页
                if self.playing, now > self.viewStart + self.viewSpan * 0.9 { self.viewStart = now - self.viewSpan * 0.1 }
            }
        }
    }

    func teardownPlayer() {
        if let o = timeObserver { player?.removeTimeObserver(o) }
        timeObserver = nil
        player?.pause()
        player = nil
        media = nil
        playing = false
    }

    func seek(_ t: Seconds) {
        time = t
        if t < viewStart || t > viewStart + viewSpan { viewStart = max(0, t - viewSpan * 0.2) }
        guard player != nil, media != nil else { return }
        if seeking { pendingSeek = t; return }
        startSeek(t)
    }

    private func startSeek(_ t: Seconds) {
        guard let p = player, let m = media else { seeking = false; return }
        // 本地素材只有块前后几秒：拖到素材外面就停在边上（不然播放器跑到文件尾，没声音也不再走）
        var local = max(0, t - m.fileStart)
        if let d = p.currentItem?.duration.seconds, d.isFinite, d > 0 { local = min(local, max(0, d - 0.05)) }
        seeking = true
        p.seek(to: CMTime(seconds: local, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if let next = self.pendingSeek { self.pendingSeek = nil; self.startSeek(next) } else { self.seeking = false }
            }
        }
    }

    func pause() { player?.pause(); playing = false; stopAt = nil }

    func togglePlay() {
        guard let p = player else { return }
        stopAt = nil
        if p.rate == 0 { p.play() } else { p.pause() }
        playing = p.rate != 0
    }

    /// L：只播当前选中的这一条
    func playSelected() {
        guard let c = selectedCue else { return }
        seek(c.start)
        stopAt = c.end
        player?.play()
    }

    // MARK: 编辑（每次编辑进撤销栈并立即保存）

    func edit(_ change: (inout SubtitleDoc) -> Void, undoable: Bool = true) {
        guard var d = doc else { return }
        let before = d
        change(&d)
        // 没变就不写（文字框失焦时也会「设置」一次同样的值）
        guard d != before else { return }
        if undoable { undoStack.append(before); if undoStack.count > 200 { undoStack.removeFirst() }; redoStack = [] }
        doc = d
        save()
    }

    func updateCue(_ id: UUID, undoable: Bool = true, _ change: (inout SubCue) -> Void) {
        edit({ d in if let i = d.cues.firstIndex(where: { $0.id == id }) { change(&d.cues[i]) } }, undoable: undoable)
    }

    /// 拖拽开始时调用一次，之后的连续更新不再进撤销栈
    func beginGesture() { if let d = doc { undoStack.append(d); redoStack = [] } }
    // 注：拖拽开始时先进撤销栈；如果最后没有真的拖动，这一步撤销等于空操作

    func undo() { guard let prev = undoStack.popLast(), let d = doc else { return }; redoStack.append(d); doc = prev; save() }
    func redo() { guard let next = redoStack.popLast(), let d = doc else { return }; undoStack.append(d); doc = next; save() }
    var canUndo: Bool { !undoStack.isEmpty }

    func nudge(start: Bool, by d: Seconds) {
        guard let id = selected else { return }
        updateCue(id) { c in
            if start { c.start = min(c.end - 0.05, max(0, c.start + d)) } else { c.end = max(c.start + 0.05, c.end + d) }
        }
    }

    /// 上一次用 Ctrl / ⇧ −= 调的是哪一句：起点调过了播放头之后播放头不在它里面了，还要接着调它
    @ObservationIgnored private var nudgeTarget: UUID?

    /// Ctrl −/=（起点）、⇧ −/=（终点）：调播放头处那一句；播放头不在任何一句里就调下一句
    func nudgeAtPlayhead(start: Bool, by d: Seconds) {
        guard let c = doc?.edgeTarget(at: time, selected: selected, last: nudgeTarget) else { return }
        nudgeTarget = c.id
        if selected != c.id { selected = c.id; reveal(c) }
        updateCue(c.id) { c in
            if start { c.start = min(c.end - 0.05, max(0, c.start + d)) } else { c.end = max(c.start + 0.05, c.end + d) }
        }
    }

    func setEdgeToPlayhead(start: Bool) {
        guard let id = selected else { return }
        let t = time
        updateCue(id) { c in if start { c.start = min(t, c.end - 0.05) } else { c.end = max(t, c.start + 0.05) } }
    }

    func newCue() { var newID: UUID?; edit { newID = $0.insert(at: time) }; selected = newID }
    func split() { guard let id = selected else { return }; var n: UUID?; edit { n = $0.split(id, at: time) }; if let n { selected = n } }
    func mergeNext() { guard let id = selected else { return }; edit { $0.mergeWithNext(id) } }
    func deleteSelected() {
        guard let id = selected, let i = doc?.cues.firstIndex(where: { $0.id == id }) else { return }
        edit { $0.cues.remove(at: i) }
        selected = doc?.cues[safe: min(i, (doc?.cues.count ?? 1) - 1)]?.id
    }

    func select(offset: Int) {
        guard let cues = doc?.cues, !cues.isEmpty else { return }
        let i = cues.firstIndex { $0.id == selected } ?? 0
        choose(cues[max(0, min(cues.count - 1, i + offset))].id)
    }

    /// 选中一条：跳过去，开了「选中即播」就只播这一条
    func choose(_ id: UUID) {
        guard let c = doc?.cues.first(where: { $0.id == id }) else { return }
        selected = id
        reveal(c)
        if autoPlay { playSelected() } else { seek(c.start) }
    }

    /// 让这一条在时间轴里看得见：不在视图中间 70% 里就把它挪到左边 30% 处（前后都留上下文）
    func reveal(_ c: SubCue) {
        if c.duration > viewSpan * 0.7 { viewSpan = min(120, c.duration / 0.6) }
        if c.start < viewStart + viewSpan * 0.1 || c.end > viewStart + viewSpan * 0.85 {
            viewStart = max(0, c.start - viewSpan * 0.3)
        }
    }

    // MARK: 块内剪切（写回割点表，导出 / 成片 / 长度估算都会跟着变）

    @ObservationIgnored private var removalCache: (CutSegment, Int, SubtitleDoc?, [Tighten.Removal])?

    /// 这一块里的空档和手动剪切（包括被「留着」的空档）。空档按正在编辑的字幕算：加一句、删一句、拖起止，斜纹马上跟着变
    var removals: [Tighten.Removal] {
        guard let seg = block, let data = app?.loaded?.data else { return [] }
        let d = doc?.blockID == seg.id ? doc : nil
        if let (s, n, cd, r) = removalCache, s == seg, n == data.transcript.count, cd == d { return r }
        let r = Tighten.removals(seg, transcript: Speech.cues(for: seg, stream: data, doc: d))
        removalCache = (seg, data.transcript.count, d, r)
        return r
    }

    /// 时刻 t 正被切掉的那一处
    func removal(at t: Seconds) -> Tighten.Removal? {
        removals.first { $0.removes && $0.range.contains(t) }
    }

    /// 点一处：空档 切 ⇄ 留；手动剪切 恢复
    func toggleRemoval(_ r: Tighten.Removal) {
        guard let id = blockID else { return }
        app?.updateSegment(id) { seg in
            if r.kind == .manual { seg.removeCuts(overlapping: r.whole.lowerBound, r.whole.upperBound) } else { seg.toggleGap(r.whole) }
        }
    }

    func cut(_ a: Seconds, _ b: Seconds) {
        guard let id = blockID, b - a > 0.1 else { return }
        app?.updateSegment(id) { $0.addCut(a, b) }
    }

    /// X：剪掉选中这一句 / 已剪掉就恢复
    /// 播放头附近（±1 秒）有标记就删掉，没有就在播放头加一个，文字取这一刻的台词。
    /// 标记存在块备注里（「h:mm:ss 文字」），胶片条上是黄旗，导出时进达芬奇。
    func toggleMarkHere() {
        guard let id = blockID else { return }
        let t = time
        let line = current.map { $0.isTranslated ? $0.zh : $0.japanese } ?? ""
        app?.updateSegment(id) { s in
            var p = Tighten.splitNote(s.note)
            if let i = p.marks.firstIndex(where: { abs($0.0 - t) <= 1 }) { p.marks.remove(at: i) }
            else { p.marks.append((t, line.isEmpty ? "标记" : String(line.prefix(24)))); p.marks.sort { $0.0 < $1.0 } }
            s.note = Tighten.joinNote(free: p.free, marks: p.marks)
        }
    }

    func toggleCutSelected() {
        guard let c = selectedCue, let id = blockID else { return }
        if isCut(c) {
            app?.updateSegment(id) { $0.removeCuts(overlapping: c.start + 0.01, c.end - 0.01) }
        } else {
            cut(c.start, c.end)
        }
    }

    /// 这一句整个落在要切掉的范围里（成片里看不到）
    func isCut(_ c: SubCue) -> Bool {
        removals.contains { $0.removes && $0.range.lowerBound <= c.start + 0.05 && c.end - 0.05 <= $0.range.upperBound }
    }

    /// 时间轴上拖块的入点 / 出点（写回割点表）
    func moveBlockEdge(start: Bool, to t: Seconds) {
        guard let id = blockID else { return }
        app?.updateSegment(id) { seg in
            if start { seg.start = min(seg.end - 1, max(0, t)) } else { seg.end = max(seg.start + 1, t) }
        }
    }

    /// 定稿当前条，进入下一条（中文框回车）：agent 的草稿到这里算人确认过了
    func advance() {
        if let id = selected, selectedCue?.isDraft == true { updateCue(id) { $0.draft = nil } }
        select(offset: 1); focusZH = true
    }

    /// 跳到当前之后的下一句草稿（到底了从头找）
    func selectNextDraft() {
        guard let cues = doc?.cues, !cues.isEmpty else { return }
        let from = (cues.firstIndex { $0.id == selected } ?? -1) + 1
        let order = Array(cues[min(from, cues.count)...]) + Array(cues[..<min(from, cues.count)])
        guard let c = order.first(where: \.isDraft) else { return }
        selected = c.id
        seek(c.start)
        focusZH = true
    }

    /// 打开 / 块的范围变了：先让字幕跟上块（块外的草稿存档、块里没字幕的地方补初稿），再看有没有新 ASR 可换。都可撤销。
    func adoptASR() {
        guard let s = app?.loaded, let seg = block, doc?.streamID == s.data.id else { return }
        var report: SubAlign.Report?
        edit { report = try? SubAlign.run(&$0, stream: s.data, block: seg) }
        if let report {
            if let sel = selected, doc?.cues.contains(where: { $0.id == sel }) != true { selected = doc?.cues.first?.id }
            message = report.description + "（⌘Z 撤销）"
        }
        guard !s.data.asrCoverage.isEmpty else { return }
        var n = 0
        edit { n = $0.adoptASR(from: s.data, block: seg) }
        if n > 0 {
            if let sel = selected, doc?.cues.contains(where: { $0.id == sel }) != true { selected = doc?.cues.first?.id }
            let m = "已用 ASR 替换 \(n) 句没动过的字幕（⌘Z 撤销）"
            message = m
            Task { try? await Task.sleep(for: .seconds(6)); if self.message == m { self.message = nil } }
        }
    }

    /// 重新从台词生成初稿（会丢掉校对和翻译，可撤销）
    func redraft() {
        guard let app, let s = app.loaded, let seg = block else { return }
        edit { $0 = SubtitleDoc.draft(stream: s.data, block: seg) }
        selected = doc?.cues.first?.id
    }

    func save() {
        guard let d = doc, let s = app?.loaded else { return }
        try? d.save(to: s.data.dir)
        stamp = Self.mtime(SubtitleDoc.url(s.data.dir, block: d.blockID))
    }

    /// 上次读/写字幕文件时它的修改时间：命令行、agent 改了就重新读
    @ObservationIgnored private var stamp: Date?

    func reloadIfChangedOnDisk() {
        guard let s = app?.loaded, let id = blockID, doc?.streamID == s.data.id else { return }
        let url = SubtitleDoc.url(s.data.dir, block: id)
        let now = Self.mtime(url)
        guard now != stamp, let fresh = SubtitleDoc.load(s.data.dir, block: id) else { return }
        stamp = now
        guard let before = doc, fresh != before else { return }
        // 外部（命令行 / agent）改的也进撤销栈：不满意 ⌘Z 一下就回到改之前
        undoStack.append(before); if undoStack.count > 200 { undoStack.removeFirst() }; redoStack = []
        doc = fresh
        if let sel = selected, !fresh.cues.contains(where: { $0.id == sel }) { selected = fresh.cues.first?.id }
        let changed = zip(before.cues, fresh.cues).filter { $0 != $1 }.count + abs(before.cues.count - fresh.cues.count)
        let m = "外部改了 \(changed) 句，已载入（⌘Z 撤销）"
        message = m
        Task { try? await Task.sleep(for: .seconds(6)); if self.message == m { self.message = nil } }
    }

    static func mtime(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// ⌘S：导出这一块的 SRT（中文、双语各一份；时间相对块起点）并在 Finder 里显示
    func exportBlock() {
        guard let d = doc, let s = app?.loaded, let seg = block else { return }
        let dir = s.data.dir.appendingPathComponent("export")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let zh = dir.appendingPathComponent("\(s.data.id)_\(seg.id).zh.srt"), both = dir.appendingPathComponent("\(s.data.id)_\(seg.id).both.srt")
        try? d.srt(.zh, relativeTo: seg.start).write(to: zh, atomically: true, encoding: .utf8)
        try? d.srt(.both, relativeTo: seg.start).write(to: both, atomically: true, encoding: .utf8)
        NSWorkspace.shared.activateFileViewerSelecting([zh, both])
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
