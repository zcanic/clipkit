import AppKit
import ClipCore
import Foundation

/// 割点板的状态和操作。改动立即写回 cut.json / cut.md。
extension AppModel {
    func loadCut() {
        guard let s = loaded else { cut = nil; return }
        cut = Cut.load(from: s.data.dir) ?? Cut(streamID: s.data.id, title: AppModel.shortTitle(s.data.info.title))
        cutStamp = Self.mtime(Cut.url(s.data.dir))
        // 这一场上次停在哪一块（块还在的话）；换场时不沿用上一场的块名
        let ids = cut?.segments.map(\.id) ?? []
        if let last = Self.recalled("lastBlock.\(s.data.id)"), ids.contains(last) {
            if cutSelection != last { cutSelection = last }
        } else if cutSelection == nil || !ids.contains(cutSelection!) {
            cutSelection = ids.first
        }
    }

    func saveCut() {
        guard let c = cut, let s = loaded else { return }
        do {
            try c.save(to: s.data.dir)
            cutStamp = Self.mtime(Cut.url(s.data.dir))
        } catch { jobError = "保存割点表失败：\(error)" }
    }

    /// 命令行或 agent 改了 cut.json → 重新读；app 自己写的不算
    func reloadCutIfChangedOnDisk() {
        guard let s = loaded else { return }
        let url = Cut.url(s.data.dir)
        let now = Self.mtime(url)
        guard now != cutStamp else { return }
        // 文件在但读不出来（agent 手改出了 JSON 错）：绝不能换成空表——下一次编辑就会把空表写回去，块全没了。
        // 保留 app 里的版本，把坏文件另存一份，提示一下；修好之后下一轮自动载入。
        if now != nil, Cut.load(from: s.data.dir) == nil {
            if cutBrokenStamp != now {
                cutBrokenStamp = now
                try? FileManager.default.removeItem(at: url.appendingPathExtension("broken"))
                try? FileManager.default.copyItem(at: url, to: url.appendingPathExtension("broken"))
                jobError = "cut.json 读不出来（JSON 有误？），先沿用 app 里的割点表；坏文件另存为 cut.json.broken。修好后自动载入，在 app 里改动会覆盖它。"
            }
            return
        }
        cutBrokenStamp = nil
        loadCut()
    }

    static func mtime(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// 把侦察屏的选区加进割点表；标题取选区里最长的一句台词
    /// 粗筛候选段已经被哪一块盖住了大半（> 50%）
    func blockCovering(clip c: TriageClip) -> String? {
        cut?.segments.first { overlap($0, c.start, c.end) > 0.5 * (c.end - c.start) }?.id
    }

    /// 粗筛候选段 → 剪辑块：用吸附后的精确起止（不按分钟取整）；标题取段内最强峰的台词，
    /// 段内每个峰写成「h:mm:ss 台词」放进备注，app 会把它们显示成块的标记
    func addTriageClip(_ index: Int) {
        guard let s = loaded, let t = s.triage, t.clips.indices.contains(index) else { return }
        let c = t.clips[index]
        if cut == nil { loadCut() }
        let inside = s.notes.filter { $0.time >= c.start && $0.time < c.end }
        func lineAt(_ p: TriagePeak) -> String {
            let a = Int(p.start / 60), b = max(a, Int((p.end - 0.01) / 60))
            return lines(in: a...b).map(\.text).max { $0.count < $1.count } ?? p.line ?? ""
        }
        let best = inside.max { $0.score < $1.score }
        let title = best.map { String(lineAt($0).prefix(18)) } ?? ""
        let marks = inside.sorted { $0.time < $1.time }.map { p -> String in
            let h = Int(p.time) / 3600, m = Int(p.time) / 60 % 60, sec = Int(p.time) % 60
            return String(format: "%d:%02d:%02d ", h, m, sec) + String(lineAt(p).prefix(24))
        }
        let seg = cut?.add(start: c.start, end: c.end, title: title, note: marks.joined(separator: " · "))
        cutSelection = seg?.id
        saveCut()
        jobLine = "已加入剪辑 \(seg?.id ?? "")（粗筛段 \(index + 1)）"
        Task { try? await Task.sleep(for: .seconds(2)); if self.jobLine?.hasPrefix("已加入") == true { self.jobLine = nil } }
    }

    func addSelectionToCut() {
        guard let sel = selection, let s = loaded else { return }
        // 选区正好是某个粗筛候选段（点了「段 N」）：用它的精确起止和标记
        if let i = s.triage?.clips.firstIndex(where: { Int($0.start / 60) == sel.lowerBound && max(Int($0.start / 60), Int(($0.end - 0.01) / 60)) == sel.upperBound }) {
            return addTriageClip(i)
        }
        if cut == nil { loadCut() }
        let lines = self.lines(in: sel).map(\.text)
        let hook = lines.max { $0.count < $1.count } ?? ""
        let seg = cut?.add(start: Double(sel.lowerBound) * 60, end: Double(sel.upperBound + 1) * 60,
                           title: String(hook.prefix(18)), note: "")
        cutSelection = seg?.id
        saveCut()
        jobLine = "已加入剪辑 \(seg?.id ?? "")"
        Task { try? await Task.sleep(for: .seconds(2)); if self.jobLine?.hasPrefix("已加入") == true { self.jobLine = nil } }
    }

    func updateSegment(_ id: String, _ change: (inout CutSegment) -> Void) {
        guard let i = cut?.segments.firstIndex(where: { $0.id == id }) else { return }
        var seg = cut!.segments[i]
        change(&seg)
        // 没变就不写：文字框失焦时会「设置」一次同样的值，别把外部改动覆盖掉
        guard seg != cut!.segments[i] else { return }
        cut!.segments[i] = seg
        saveCut()
    }

    func removeSegment(_ id: String) {
        cut?.segments.removeAll { $0.id == id }
        saveCut()
    }

    /// 拖卡片排序：把 `id` 放到 `before` 前面（nil = 放到最后）
    func moveSegment(_ id: String, before: String?) {
        guard id != before, var segs = cut?.segments, let i = segs.firstIndex(where: { $0.id == id }) else { return }
        let seg = segs.remove(at: i)
        let j = before.flatMap { b in segs.firstIndex { $0.id == b } } ?? segs.count
        segs.insert(seg, at: j)
        cut?.segments = segs
        saveCut()
    }

    /// 去侦察页看这一块：选中它所在的几分钟
    func showInScout(_ id: String) {
        guard let seg = cut?.segments.first(where: { $0.id == id }) else { return }
        selection = Int(seg.start / 60)...max(Int(seg.start / 60), Int((seg.end - 0.01) / 60))
        previewTime = seg.start
        workspace = .scout
    }

    /// 侦察页：和当前选区重叠的块
    var blockAtSelection: CutSegment? {
        guard let s = selection else { return nil }
        let a = Double(s.lowerBound) * 60, b = Double(s.upperBound + 1) * 60
        return cut?.segments.max { overlap($0, a, b) < overlap($1, a, b) }.flatMap { overlap($0, a, b) > 0 ? $0 : nil }
    }
    private func overlap(_ seg: CutSegment, _ a: Seconds, _ b: Seconds) -> Seconds { max(0, min(seg.end, b) - max(seg.start, a)) }

    /// 侦察页：把这一块的范围改成当前选区（整分钟）
    func setBlockRangeToSelection(_ id: String) {
        guard let s = selection else { return }
        updateSegment(id) { $0.start = Double(s.lowerBound) * 60; $0.end = Double(s.upperBound + 1) * 60 }
    }

    func moveSegments(from: IndexSet, to: Int) {
        cut?.segments.move(fromOffsets: from, toOffset: to)
        saveCut()
    }

    func fetchCutMedia() {
        guard let id = selectedID else { return }
        jobs.enqueue(.fetchCut(id: id))
    }

    /// 改了字幕之后：只换掉上次送进达芬奇当前项目的那两条时间线上的字幕（不新建时间线）
    func refreshResolveSubs() {
        guard let c = cut, let s = loaded else { return }
        let resolveOpen = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.blackmagic-design.DaVinciResolve").isEmpty
        guard resolveOpen, ResolveBridge.installed else { jobError = "达芬奇没开"; return }
        jobError = nil
        jobLine = "正在刷新达芬奇里的字幕…"
        let data = s.data
        let fps = MediaManifest.load(from: data.dir).files.first?.fps ?? 60
        let folder = "ClipKit \(data.id)"
        let template = ResolveBridge.templateCache(library)
        Task {
            let result = await Task.detached {
                Result { () throws -> ResolveBridge.RefreshReport in
                    let targets = try ResolveBridge.refreshTargets(cut: c, stream: data, timeline: nil, version: nil, mode: nil)
                    return try ResolveBridge.refresh(targets, fps: fps, folder: folder, template: template, force: false)
                }
            }.value
            switch result {
            case .success(let rep):
                let done = rep.timelines.filter { !$0.skipped }
                let skipped = rep.timelines.filter(\.skipped)
                let changed = done.reduce(0) { $0 + $1.updated + $1.added + $1.removed }
                self.jobLine = done.isEmpty ? nil : "已刷新达芬奇「\(rep.project)」里的字幕：" + done.map { "\($0.name) 改动 \($0.updated + $0.added + $0.removed) 句" }.joined(separator: "、")
                    + (changed == 0 ? "（没有变化）" : "")
                if !skipped.isEmpty {
                    self.jobError = skipped.map(\.name).joined(separator: "、") + " 的视频和现在的割点对不上，没刷新：割点改过就按 ⌘E 重新送"
                } else if done.contains(where: { $0.subtitles < $0.subtitlesWanted }) {
                    self.jobError = "有字幕没放对，看一下达芬奇里的时间线"
                }
            case .failure(let e):
                self.jobLine = nil
                self.jobError = "\(e)"
            }
        }
    }

    /// 导出 FCPXML + SRT；素材不全时自动排下载任务
    func exportToResolve() {
        guard let c = cut, let s = loaded else { return }
        do {
            let r = try ResolveExport.write(cut: c, stream: s.data)
            jobError = nil
            let lengths = "完整 \(TimeFormat.hms(r.duration)) · 紧缩 \(TimeFormat.hms(r.tightDuration))"
            // 达芬奇开着：直接送进当前项目（时间线 + 标记 + 字幕轨）；没开：在访达里给出文件，手动「文件 › 导入 › 时间线」
            let resolveOpen = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.blackmagic-design.DaVinciResolve").isEmpty
            guard resolveOpen, ResolveBridge.installed else {
                jobLine = "已导出：\(lengths)（达芬奇开着时会直接送进去）"
                NSWorkspace.shared.activateFileViewerSelecting([r.fcpxml, r.tightFCPXML])
                return
            }
            jobLine = "正在送进达芬奇…"
            let subs = resolveSubs
            let items = ResolveBridge.items(r, title: c.title, subs: subs)
            let fps = MediaManifest.load(from: s.data.dir).files.first?.fps ?? 60
            let folder = "ClipKit \(s.data.id)"
            let template = ResolveBridge.templateCache(library)
            Task {
                let result = await Task.detached { Result { try ResolveBridge.send(items, fps: fps, folder: folder, template: template) } }.value
                switch result {
                case .success(let rep):
                    ResolveBridge.recordSent(rep, items: items, subs: subs, exportDir: r.fcpxml.deletingLastPathComponent())
                    let lost = rep.timelines.contains { $0.markers < $0.markersWanted }
                    if rep.timelines.contains(where: { $0.subtitles < $0.subtitlesWanted }) {
                        self.jobError = subs == .tracks ? "时间线已送进达芬奇，但有字幕片段没放对，看一下 V2 / V3"
                            : "时间线已送进达芬奇，但字幕没放上去：达芬奇偶尔会拒绝往时间线上加字幕，重启达芬奇后再按一次 ⌘E"
                    }
                    self.jobLine = "已送进达芬奇「\(rep.project)」：\(lengths)" + (lost ? "（有标记没加上）" : "")
                case .failure(let e):
                    self.jobError = "\(e)"
                    self.jobLine = "已导出：\(lengths)"
                    NSWorkspace.shared.activateFileViewerSelecting([r.fcpxml, r.tightFCPXML])
                }
            }
        } catch let e as ResolveExport.Missing {
            jobError = "\(e)。已排下载任务，完成后再导出"
            fetchCutMedia()
        } catch {
            jobError = "导出失败：\(error)"
        }
    }

    /// 某段的台词，前后各带 `pad` 秒上下文（显示用，碎片接成句）
    func contextLines(_ seg: CutSegment, pad: Seconds) -> [Cue] {
        let a = max(0, Int((seg.start - pad) / 60)), b = Int((seg.end + pad) / 60)
        return lines(in: a...max(a, b)).filter { $0.start >= seg.start - pad && $0.start < seg.end + pad }
    }

    struct SegmentStats { let chatPeak: Int; let laugh: Int; let chat: [ChatMessage] }

    func segmentStats(_ seg: CutSegment) -> SegmentStats {
        guard let s = loaded else { return SegmentStats(chatPeak: 0, laugh: 0, chat: []) }
        let a = Int(seg.start / 60), b = min(s.signals.minutes.count - 1, Int(seg.end / 60))
        let ms = a <= b ? Array(s.signals.minutes[a...b]) : []
        let chat = s.data.chat.filter { $0.time >= seg.start && $0.time < seg.end && !$0.text.isEmpty }
        return SegmentStats(chatPeak: ms.map { $0.chat - $0.greetings }.max() ?? 0,
                            laugh: ms.map { $0.reactions[.laugh, default: 0] }.reduce(0, +), chat: chat)
    }
}
