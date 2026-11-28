import Foundation

/// 成片时间线上的一个片段：原片 [srcStart, srcEnd) 放在成片的 `offset` 处。
/// 完整版每块一个片段；紧缩版每块按空档切成多个。FCPXML 和 SRT 都从同一份列表生成，保证对齐。
public struct TimelineClip: Sendable, Equatable {
    public let segID: String
    public let title: String
    public let srcStart: Seconds
    public let srcEnd: Seconds
    public let offset: Seconds
    /// 是这一块的第一个片段（块标题标记打在这里）
    public let first: Bool

    public var duration: Seconds { srcEnd - srcStart }
}

/// 成片时间线上的一个标记（时间是成片时间，给达芬奇脚本用：FCPXML 里的标记达芬奇导入时会丢）
public struct TimelineMarker: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case block, note, gap, cut }
    public let time: Seconds
    public let duration: Seconds
    public let name: String
    public let kind: Kind
}

public enum Timeline {
    /// 块标题、备注里的时刻、（完整版的）空档 / 手动剪切 → 成片时间线上的标记。
    /// 备注时刻落在紧缩剪掉的地方，就放到这一块下一个留下的片段开头（和 FCPXML 同一规则）。
    public static func markers(cut: Cut, clips: [TimelineClip], transcript: [Cue]) -> [TimelineMarker] {
        var out: [TimelineMarker] = []
        func onTimeline(_ c: TimelineClip, _ at: Seconds) -> Seconds { c.offset + (at - c.srcStart) }
        for seg in cut.enabled {
            let mine = clips.filter { $0.segID == seg.id }
            guard let first = mine.first, let last = mine.last else { continue }
            out.append(TimelineMarker(time: first.offset, duration: 0, name: "\(seg.id) \(seg.title)", kind: .block))
            for (at, text) in Tighten.noteMarks(seg.note) where at >= seg.start && at < seg.end {
                let t: Seconds
                if let c = mine.first(where: { $0.srcStart <= at && at < $0.srcEnd }) { t = onTimeline(c, at) }
                else if let c = mine.first(where: { $0.srcStart > at }) { t = c.offset }
                else { t = last.offset + last.duration }
                out.append(TimelineMarker(time: t, duration: 0, name: text, kind: .note))
            }
            if !transcript.isEmpty, mine.count == 1 {   // 完整版：标出会被紧缩切掉的地方
                for r in Tighten.removals(seg, transcript: transcript) where r.removes {
                    let len = r.whole.upperBound - r.whole.lowerBound
                    out.append(TimelineMarker(time: onTimeline(first, r.whole.lowerBound), duration: len,
                                              name: (r.kind == .manual ? "剪掉 " : "空档 ") + "\(Int(len.rounded()))s",
                                              kind: r.kind == .manual ? .cut : .gap))
                }
            }
        }
        return out.sorted { $0.time < $1.time }
    }

    /// `fps`：时长按帧取整累加，FCPXML 和 SRT 用同一套取整，逐帧对齐
    public static func clips(cut: Cut, transcript: [Cue], tighten: Bool, fps: Int = 60) -> [TimelineClip] {
        func frames(_ s: Seconds) -> Seconds { Double(Int((s * Double(fps)).rounded())) / Double(fps) }
        var out: [TimelineClip] = []
        var offset: Seconds = 0
        for seg in cut.enabled {
            let parts = tighten ? Tighten.keep(seg, transcript: transcript) : [seg.start...seg.end]
            for (i, p) in parts.enumerated() {
                let a = frames(p.lowerBound), b = frames(p.upperBound)
                guard b > a else { continue }
                out.append(TimelineClip(segID: seg.id, title: seg.title, srcStart: a, srcEnd: b, offset: offset, first: i == 0))
                offset += b - a
            }
        }
        return out
    }
}

extension Tighten {
    /// 块里要切掉的一处
    public struct Removal: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            /// 自动空档（没台词）
            case gap
            /// 自动空档，但用户点了「留着」——不切，只是画出来方便再切
            case keptGap
            /// 手动剪掉的
            case manual
        }
        public let kind: Kind
        /// 真正切掉的范围（空档两头各留 `pad`；块首块尾整段切）
        public let range: ClosedRange<Seconds>
        /// 整个空档（手动的就是它自己）——点哪里都算点中它
        public let whole: ClosedRange<Seconds>
        public var duration: Seconds { range.upperBound - range.lowerBound }
        public var removes: Bool { kind != .keptGap }
    }

    /// 块里所有空档和手动剪切，按时间排序（包括被「留着」的空档）。参数不给就用这一块的设置（`seg.tightening`）
    public static func removals(_ seg: CutSegment, transcript: [Cue], minGap: Seconds? = nil, pad: Seconds? = nil) -> [Removal] {
        let pad = pad ?? seg.tightening.pad
        var out: [Removal] = []
        let kept = seg.kept ?? []
        for g in gaps(in: seg, transcript: transcript, minGap: minGap) {
            let from = g.lowerBound == seg.start ? seg.start : g.lowerBound + pad
            let to = g.upperBound == seg.end ? seg.end : g.upperBound - pad
            guard to - from > 0.05 else { continue }
            let keep = kept.contains { $0.overlaps(g.lowerBound, g.upperBound) }
            out.append(Removal(kind: keep ? .keptGap : .gap, range: from...to, whole: g))
        }
        for c in seg.cuts ?? [] {
            let a = max(seg.start, c.start), b = min(seg.end, c.end)
            guard b - a > 0.05 else { continue }
            out.append(Removal(kind: .manual, range: a...b, whole: a...b))
        }
        return out.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// 紧缩后保留的区间：块减去所有要切的范围（空档两头各留 `pad` 秒；块首、块尾的空档整段切掉）
    public static func keep(_ seg: CutSegment, transcript: [Cue], minGap: Seconds? = nil, pad: Seconds? = nil) -> [ClosedRange<Seconds>] {
        var out: [ClosedRange<Seconds>] = []
        var cursor = seg.start
        for r in removals(seg, transcript: transcript, minGap: minGap, pad: pad) where r.removes {
            if r.range.lowerBound > cursor { out.append(cursor...r.range.lowerBound) }
            cursor = max(cursor, r.range.upperBound)
        }
        if seg.end > cursor { out.append(cursor...seg.end) }
        return out.filter { $0.upperBound - $0.lowerBound > 0.05 }
    }
}

extension CutSegment {
    /// 点一处自动空档：切 ⇄ 留
    public mutating func toggleGap(_ gap: ClosedRange<Seconds>) {
        var k = kept ?? []
        if k.contains(where: { $0.overlaps(gap.lowerBound, gap.upperBound) }) {
            k.removeAll { $0.overlaps(gap.lowerBound, gap.upperBound) }
        } else {
            k.append(Span(gap.lowerBound, gap.upperBound))
        }
        kept = k.isEmpty ? nil : k.sorted { $0.start < $1.start }
    }

    /// 手动剪掉一段（和已有的手动剪切重叠/相接就并起来）
    public mutating func addCut(_ a: Seconds, _ b: Seconds) {
        var s = Span(max(start, a), min(end, b))
        guard s.duration > 0.05 else { return }
        var rest: [Span] = []
        for c in cuts ?? [] {
            if c.start <= s.end + 0.01 && s.start <= c.end + 0.01 { s = Span(min(s.start, c.start), max(s.end, c.end)) } else { rest.append(c) }
        }
        cuts = (rest + [s]).sorted { $0.start < $1.start }
    }

    /// 恢复和 [a, b] 重叠的手动剪切
    public mutating func removeCuts(overlapping a: Seconds, _ b: Seconds) {
        cuts?.removeAll { $0.overlaps(a, b) || ($0.start <= a && b <= $0.end) }
        if cuts?.isEmpty == true { cuts = nil }
    }
}

/// 交给达芬奇：FCPXML 时间线 + 与之对齐的 SRT。完整版和紧缩版各一套。
public enum ResolveExport {
    public struct Missing: Error, CustomStringConvertible {
        public let ids: [String]
        public var description: String { "这些段还没有素材，先下载：\(ids.joined(separator: " "))" }
    }

    public struct Result: Sendable {
        public let fcpxml: URL
        public let tightFCPXML: URL
        public let srt: URL
        public let clips: Int
        public let duration: Seconds
        public let tightDuration: Seconds
    }

    /// 写到 `streams/<ID>/export/`：
    /// `<ID>_cut.fcpxml / .srt / .both.srt`（完整块 + 空档标记）
    /// `<ID>_cut_tight.fcpxml / .srt / .both.srt`（空档已切掉）
    public static func write(cut: Cut, stream: StreamData) throws -> Result {
        let manifest = MediaManifest.load(from: stream.dir)
        let missing = cut.enabled.filter { !manifest.covers($0.start, $0.end) }.map(\.id)
        guard missing.isEmpty else { throw Missing(ids: missing) }
        let out = stream.dir.appendingPathComponent("export")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let fps = manifest.files.first?.fps ?? 60
        let video = stream.dir.appendingPathComponent("video")
        var urls: [URL] = []
        var durations: [Seconds] = []
        // 切空档看各块的字幕（手加 / 删掉的句子都算），不只看原始台词
        let speech = Speech.transcript(cut: cut, stream: stream)
        for tight in [false, true] {
            let base = "\(stream.id)_cut" + (tight ? "_tight" : "")
            let clips = Timeline.clips(cut: cut, transcript: speech, tighten: tight, fps: fps)
            let xml = fcpxml(cut: cut, clips: clips, manifest: manifest, videoDir: video, title: cut.title + (tight ? "（紧缩）" : ""),
                             transcript: tight ? [] : speech)
            let u = out.appendingPathComponent("\(base).fcpxml")
            try xml.write(to: u, atomically: true, encoding: .utf8)
            let marks = Timeline.markers(cut: cut, clips: clips, transcript: tight ? [] : speech)
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            try enc.encode(marks).write(to: out.appendingPathComponent("\(base).markers.json"), options: .atomic)
            // 有字幕文件的块用校对/翻译后的字幕（中文优先），没有的用台词初稿
            try SubtitleDoc.timelineSRT(clips: clips, cut: cut, stream: stream, lang: .zh)
                .write(to: out.appendingPathComponent("\(base).srt"), atomically: true, encoding: .utf8)
            try SubtitleDoc.timelineSRT(clips: clips, cut: cut, stream: stream, lang: .both)
                .write(to: out.appendingPathComponent("\(base).both.srt"), atomically: true, encoding: .utf8)
            // 中日两轨用：只有译文的中文、纯日语
            try SubtitleDoc.timelineSRT(clips: clips, cut: cut, stream: stream, lang: .zhOnly)
                .write(to: out.appendingPathComponent("\(base).zh.srt"), atomically: true, encoding: .utf8)
            try SubtitleDoc.timelineSRT(clips: clips, cut: cut, stream: stream, lang: .ja)
                .write(to: out.appendingPathComponent("\(base).ja.srt"), atomically: true, encoding: .utf8)
            urls.append(u)
            durations.append(clips.last.map { $0.offset + $0.duration } ?? 0)
        }
        return Result(fcpxml: urls[0], tightFCPXML: urls[1], srt: out.appendingPathComponent("\(stream.id)_cut.srt"),
                      clips: cut.enabled.count, duration: durations[0], tightDuration: durations[1])
    }

    // MARK: FCPXML 1.9（达芬奇 18 起支持导入）

    /// 完整版（每块一个片段）
    public static func fcpxml(cut: Cut, manifest: MediaManifest, videoDir: URL, title: String, transcript: [Cue] = []) -> String {
        let fps = manifest.files.first?.fps ?? 60
        return fcpxml(cut: cut, clips: Timeline.clips(cut: cut, transcript: transcript, tighten: false, fps: fps),
                      manifest: manifest, videoDir: videoDir, title: title, transcript: transcript)
    }

    /// `transcript` 不为空时，在块里加空档标记（紧缩线索）；备注里的时刻总会变成标记
    public static func fcpxml(cut: Cut, clips: [TimelineClip], manifest: MediaManifest, videoDir: URL, title: String, transcript: [Cue] = []) -> String {
        let fps = manifest.files.first?.fps ?? 60
        let first = manifest.files.first
        func t(_ s: Seconds) -> String { "\(Int((s * Double(fps)).rounded()))/\(fps)s" }
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }

        var assetIDs: [String: String] = [:]
        var assets: [String] = []
        for c in clips {
          for f in (manifest.pieces(c.srcStart, c.srcEnd, fps: fps) ?? []).map(\.file) where assetIDs[f.file] == nil {
            let id = "a\(assetIDs.count + 1)"
            assetIDs[f.file] = id
            let src = videoDir.appendingPathComponent(f.file).absoluteString
            assets.append("""
                <asset id="\(id)" name="\(esc(f.file))" start="0s" duration="\(t(f.duration))" hasVideo="1" hasAudio="1" format="r1" videoSources="1" audioSources="1" audioChannels="2" audioRate="\(f.audioRate)">
                  <media-rep kind="original-media" src="\(esc(src))"/>
                </asset>
            """)
          }
        }

        let segs = Dictionary(cut.segments.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // 备注里的时刻 → 放在哪个片段上。落在紧缩剪掉的空档里的不能丢（用户记的标记），挪到下一个留下的片段开头；
        // 后面没有了就放在这一块最后一个片段的末尾。
        var noteMarks: [Int: [(Seconds, String)]] = [:]
        for seg in cut.segments {
            let mine = clips.indices.filter { clips[$0].segID == seg.id }
            guard let last = mine.last else { continue }
            for (at, text) in Tighten.noteMarks(seg.note) where at >= seg.start && at < seg.end {
                if let i = mine.first(where: { clips[$0].srcStart <= at && at < clips[$0].srcEnd }) {
                    noteMarks[i, default: []].append((at, text))
                } else if let i = mine.first(where: { clips[$0].srcStart > at }) {
                    noteMarks[i, default: []].append((clips[i].srcStart, text))
                } else {
                    noteMarks[last, default: []].append((clips[last].srcEnd - 1 / Double(fps), text))
                }
            }
        }
        var items: [String] = []
        for (ci, c) in clips.enumerated() {
            guard let seg = segs[c.segID], let parts = manifest.pieces(c.srcStart, c.srcEnd, fps: fps) else { continue }
            let name = esc("\(seg.id) \(seg.title)")
            // 标记都用整场时刻记，放进它落在的那一段（素材由几个文件拼成时一个片段会拆成几段）
            var marks: [(at: Seconds, len: Seconds?, value: String)] = []
            if c.first { marks.append((c.srcStart, nil, name)) }
            for (at, text) in noteMarks[ci] ?? [] { marks.append((at, nil, esc(text))) }
            if !transcript.isEmpty {
                for r in Tighten.removals(seg, transcript: transcript) where r.removes && r.whole.lowerBound >= c.srcStart && r.whole.lowerBound < c.srcEnd {
                    let len = r.whole.upperBound - r.whole.lowerBound
                    let label = r.kind == .manual ? "剪掉" : "空档"
                    marks.append((r.whole.lowerBound, len, "\(label) \(Int(len.rounded()))s"))
                }
            }
            for (pi, p) in parts.enumerated() {
                guard let id = assetIDs[p.file.file] else { continue }
                let f = p.file
                let isLast = pi == parts.count - 1
                let mine = marks.filter { $0.at >= p.start && ($0.at < p.end || (isLast && $0.at <= p.end)) }
                let xmlMarks = mine.map { m in
                    "<marker start=\"\(t(m.at - f.start))\" duration=\"\(m.len.map(t) ?? "1/\(fps)s")\" value=\"\(m.value)\"/>"
                }
                items.append("""
                        <asset-clip ref="\(id)" name="\(name)" offset="\(t(c.offset + p.start - c.srcStart))" start="\(t(p.start - f.start))" duration="\(t(p.end - p.start))" format="r1" tcFormat="NDF">
                          \(xmlMarks.joined(separator: "\n                      "))
                        </asset-clip>
                """)
            }
        }
        let total = clips.last.map { $0.offset + $0.duration } ?? 0

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.9">
          <resources>
            <format id="r1" name="FFVideoFormat\(first?.height ?? 1080)p\(fps)" frameDuration="1/\(fps)s" width="\(first?.width ?? 1920)" height="\(first?.height ?? 1080)"/>
        \(assets.joined(separator: "\n"))
          </resources>
          <library>
            <event name="\(esc(title))">
              <project name="\(esc(title)) · \(cut.streamID)">
                <sequence format="r1" duration="\(t(total))" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k">
                  <spine>
        \(items.joined(separator: "\n"))
                  </spine>
                </sequence>
              </project>
            </event>
          </library>
        </fcpxml>

        """
    }

    /// 成片时间线上的台词 SRT（完整版）
    public static func timelineSRT(cut: Cut, transcript: [Cue], fps: Int = 60) -> String {
        let clips = Timeline.clips(cut: cut, transcript: transcript, tighten: false, fps: fps)
        return SRT.render(map(transcript.map { ($0, $0.text) }, through: clips))
    }

    /// 把整场时间的字幕映射到成片时间线：落在哪个片段里就平移到哪；跨片段边界的截断
    static func map(_ items: [(Cue, String)], through clips: [TimelineClip]) -> [Cue] {
        var out: [Cue] = []
        for c in clips {
            for (cue, text) in items where cue.end > c.srcStart && cue.start < c.srcEnd {
                let s = max(cue.start, c.srcStart), e = min(cue.end, c.srcEnd)
                guard e - s >= 0.2 else { continue }
                out.append(Cue(start: c.offset + s - c.srcStart, end: c.offset + e - c.srcStart, text: text))
            }
        }
        out.sort { $0.start < $1.start }
        for i in out.indices.dropLast() where out[i].end > out[i + 1].start { out[i].end = out[i + 1].start }
        return out
    }
}
