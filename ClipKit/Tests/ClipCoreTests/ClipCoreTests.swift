import AVFoundation
import Foundation
import Testing
@testable import ClipCore

@Suite struct ParserTests {
    @Test func vttRollingDedupe() {
        // YouTube 滚动字幕：cue 里夹着只有空格的行、10 ms 过渡条、上一行重复
        let vtt = """
        WEBVTT

        00:00:01.000 --> 00:00:03.500 align:start position:0%

        こんにちは<00:00:01.500><c>みなさん</c>

        00:00:03.500 --> 00:00:03.510 align:start position:0%
        こんにちはみなさん


        00:00:03.510 --> 00:00:06.000 align:start position:0%
        こんにちはみなさん
        今日は<00:00:04.000><c>マイクラ</c>

        00:00:06.000 --> 00:00:08.000 align:start position:0%
        今日はマイクラ
        やります
        """
        let cues = VTT.dedupeRolling(VTT.parse(vtt))
        #expect(cues == [
            Cue(start: 1.0, end: 3.5, text: "こんにちはみなさん"),
            Cue(start: 3.51, end: 6.0, text: "今日はマイクラ"),
            Cue(start: 6.0, end: 8.0, text: "やります"),
        ])
    }

    @Test func srtRoundTripWithOffset() {
        let cues = [Cue(start: 1.04, end: 3.36, text: "今日はマイクラをやっていきます。"), Cue(start: 3.6, end: 4.8, text: "え、ちょっと待って。")]
        let parsed = SRT.parse(SRT.render(cues), offset: 7200)
        #expect(parsed.count == 2)
        #expect(abs(parsed[0].start - 7201.04) < 0.001)
        #expect(parsed[1].text == "え、ちょっと待って。")
    }

    @Test func liveChatParsing() {
        let line = #"{"replayChatItemAction":{"actions":[{"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"message":{"runs":[{"text":"草"},{"emoji":{"shortcuts":[":_ｗｗｗ:"]}}]}}}}}],"videoOffsetTimeMsec":"12345"}}"#
        let msgs = LiveChat.parse(Data(line.utf8))
        #expect(msgs == [ChatMessage(time: 12.345, text: "草:_ｗｗｗ:", paid: false)])
        #expect(LiveChat.stripEmoji(msgs[0].text) == "草")
        #expect(LiveChat.display(":_ｗｗｗ::_ｗｗｗ:") == ("ｗｗｗ ｗｗｗ", true))
        #expect(LiveChat.display("あぶな:_ｗｗｗ:").emojiOnly == false)
    }

    @Test func notesSplitAndJoin() {
        let note = "え待って四時、やりすぎた · 6:19:47 楽しかった · 6:20:31 さようなら"
        let (free, marks) = Tighten.splitNote(note)
        #expect(free == "え待って四時、やりすぎた")
        #expect(marks.map(\.0) == [22787, 22831])
        #expect(Tighten.joinNote(free: free, marks: marks) == note)
        #expect(Tighten.joinNote(free: "", marks: [(510, "わんにゃん")]) == "0:08:30 わんにゃん")
    }

    @Test func timeParsing() {
        #expect(TimeFormat.parse("1:23:45") == 5025)
        #expect(TimeFormat.parse("83:45.5") == 5025.5)
        #expect(TimeFormat.hms(5025) == "1:23:45")
        #expect(TimeFormat.hm(5025) == "1:23")
    }

    @Test func tokenEstimate() {
        #expect(TokenEstimate.of("あいうえお") == 5)
        #expect(TokenEstimate.of("abcdefghij") == 3)
    }

    @Test func cancellingAJobStopsTheProcess() async throws {
        let sidecar = Sidecar(library: Library(root: FileManager.default.temporaryDirectory))
        let handle = JobHandle()
        let t0 = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { handle.cancel() }
        #expect(throws: JobCancelled.self) {
            try sidecar.runChecked(URL(fileURLWithPath: "/bin/sleep"), ["30"], handle: handle) { _ in }
        }
        #expect(Date().timeIntervalSince(t0) < 5)
    }

    @Test func fullASRProgressIsMonotonic() {
        let t = FullASRTracker()
        let lines = [
            #"@@ {"stage":"part","index":1,"total":2,"start":0,"skipped":true}"#,
            #"@@ {"stage":"part","index":2,"total":2,"start":1800,"skipped":false}"#,
            #"@@ {"stage":"asr","progress":0.5}"#,
            #"@@ {"stage":"asr","progress":1.0}"#,
            #"@@ {"stage":"merged","path":"x"}"#,
        ]
        let f = lines.compactMap { t.consume($0)?.fraction }
        #expect(f == f.sorted())
        #expect(f.first == 0 && f.last == 1)
        #expect(abs(f[2] - 0.725) < 0.001)   // (1 + 0.5×0.9) / 2
    }

    @Test func cutBasics() {
        var cut = Cut(streamID: "X", title: "t")
        cut.add(start: 100, end: 160, title: "a")
        cut.add(start: 10, end: 40, title: "b")
        #expect(cut.segments.map(\.id) == ["B", "A"])   // 按原片时间插入
        #expect(cut.total == 90)
        cut.segments[0].enabled = false
        #expect(cut.outputOffsets() == ["A": 0])
        // 冷开场在最前面时，新段不插到它前面
        var c2 = Cut(streamID: "X", title: "t", segments: [CutSegment(id: "Z", start: 500, end: 505, title: "cold"), CutSegment(id: "A", start: 10, end: 20, title: "a")])
        c2.add(start: 5, end: 8, title: "early")
        #expect(c2.segments.map(\.title) == ["cold", "early", "a"])
    }

    @Test func downloadPlanMergesAndSkips() {
        let cut = Cut(streamID: "X", title: "t", segments: [
            CutSegment(id: "A", start: 100, end: 160, title: ""),
            CutSegment(id: "B", start: 170, end: 200, title: ""),     // 离 A 10 秒 → 合并
            CutSegment(id: "C", start: 1000, end: 1030, title: ""),
            CutSegment(id: "D", start: 2000, end: 2010, title: ""),   // 已有素材 → 跳过
        ])
        let m = MediaManifest(files: [MediaFile(file: "x.mp4", start: 1990, end: 2020, fps: 60, width: 1920, height: 1080, audioRate: 44100)])
        let plan = DownloadPlan.make(cut: cut, manifest: m, duration: 3000)
        #expect(plan.ranges == [.init(start: 95, end: 205, ids: ["A", "B"]), .init(start: 995, end: 1035, ids: ["C"])])
    }

    @Test func downloadOnlyWhatIsMissing() throws {
        func file(_ n: String, _ a: Seconds, _ b: Seconds) -> MediaFile {
            MediaFile(file: n, start: a, end: b, fps: 60, width: 1920, height: 1080, audioRate: 44100)
        }
        // A 原来下了 95–165；出点从 160 拉到 200 → 只补 164–205（和旧文件重叠 1 秒）
        let m = MediaManifest(files: [file("a.mp4", 95, 165)])
        let cut = Cut(streamID: "X", title: "t", segments: [CutSegment(id: "A", start: 100, end: 200, title: "")])
        #expect(DownloadPlan.make(cut: cut, manifest: m, duration: 3000).ranges == [.init(start: 164, end: 205, ids: ["A"])])
        // 两头都拉长：两段各补，中间已有的不合并进来重下
        let both = Cut(streamID: "X", title: "t", segments: [CutSegment(id: "A", start: 60, end: 180, title: "")])
        #expect(DownloadPlan.make(cut: both, manifest: m, duration: 3000).ranges == [.init(start: 55, end: 96, ids: ["A"]), .init(start: 164, end: 185, ids: ["A"])])
        // 补完之后两个文件拼起来算齐了，不再下
        let m2 = MediaManifest(files: [file("a.mp4", 95, 165), file("b.mp4", 164, 205)])
        #expect(m2.covers(100, 200) && !m2.covers(100, 210))
        #expect(m2.missing(90, 210) == [90...95, 205...210])
        #expect(DownloadPlan.make(cut: cut, manifest: m2, duration: 3000).ranges.isEmpty)
        // 拆段：接缝对齐到帧、落在第一个文件里
        let p = try #require(m2.pieces(100, 200, fps: 60))
        #expect(p.map(\.file.file) == ["a.mp4", "b.mp4"] && p[0].end == 165 && p[1].start == 165 && p[1].end == 200)
        #expect(m2.pieces(100, 210) == nil)
        // FCPXML：一个片段拆成两段，第二段接着第一段
        let xml = ResolveExport.fcpxml(cut: cut, manifest: m2, videoDir: URL(fileURLWithPath: "/tmp/v"), title: "t")
        let items = try XMLDocument(xmlString: xml).nodes(forXPath: "//spine/asset-clip") as! [XMLElement]
        #expect(items.map { $0.attribute(forName: "offset")?.stringValue } == ["0s", "3900/60s"].map { $0 == "0s" ? "0/60s" : $0 })
        #expect(items[1].attribute(forName: "start")?.stringValue == "60/60s")      // 165 − 164
        #expect(items[1].attribute(forName: "duration")?.stringValue == "2100/60s") // 35 s
        #expect(try XMLDocument(xmlString: xml).nodes(forXPath: "//marker").count == 1)   // 块标题只在第一段
    }

    @Test func fcpxmlIsValidAndFrameAligned() throws {
        let cut = Cut(streamID: "X", title: "测试 & <片>", segments: [
            CutSegment(id: "A", start: 100.004, end: 110.5, title: "一"),
            CutSegment(id: "B", start: 200, end: 203.25, title: "二"),
        ])
        let m = MediaManifest(files: [
            MediaFile(file: "a b.mp4", start: 95, end: 115, fps: 60, width: 1920, height: 1080, audioRate: 44100),
            MediaFile(file: "c.mp4", start: 195, end: 208, fps: 60, width: 1920, height: 1080, audioRate: 44100),
        ])
        let xml = ResolveExport.fcpxml(cut: cut, manifest: m, videoDir: URL(fileURLWithPath: "/tmp/v"), title: cut.title)
        let doc = try XMLDocument(xmlString: xml)
        let clips = try doc.nodes(forXPath: "//spine/asset-clip") as! [XMLElement]
        #expect(clips.count == 2)
        // 第一段：入点 100.004-95 → 300/60s；时长 10.496s → 630/60s；第二段接在 630 帧之后
        #expect(clips[0].attribute(forName: "start")?.stringValue == "300/60s")
        #expect(clips[0].attribute(forName: "duration")?.stringValue == "630/60s")
        #expect(clips[1].attribute(forName: "offset")?.stringValue == "630/60s")
        #expect(clips[1].attribute(forName: "start")?.stringValue == "300/60s")
        let src = try doc.nodes(forXPath: "//media-rep/@src").first?.stringValue
        #expect(src == "file:///tmp/v/a%20b.mp4")
        // SRT 平移到成片时间
        let srt = ResolveExport.timelineSRT(cut: cut, transcript: [Cue(start: 201, end: 202, text: "テスト")])
        #expect(srt.contains("00:00:11,500 --> 00:00:12,500"))
    }

    @Test func tightenGapsAndNoteMarks() {
        let seg = CutSegment(id: "A", start: 100, end: 160, title: "", note: "0:01:45 最初 · 2:00:00 範囲外 · 1:49–1:57 赶路")
        let cues = [Cue(start: 102, end: 105, text: "a"), Cue(start: 106, end: 110, text: "b"), Cue(start: 130, end: 140, text: "c")]
        let g = Tighten.gaps(in: seg, transcript: cues)
        #expect(g == [110...130, 140...160])
        #expect(Tighten.estimate(seg, transcript: cues) == 21.5)   // 100–110.5 + 129.5–140.5
        let marks = Tighten.noteMarks(seg.note)
        #expect(marks.map(\.0) == [105, 7200])          // 「1:49–1:57」不算
        #expect(marks.first?.1 == "最初")
    }

    @Test func storyboardLocatesFrames() {
        let sb = Storyboard(level: "sb1", frameWidth: 160, frameHeight: 90, rows: 5, columns: 5, interval: 10,
                            sheets: (0..<3).map { _ in .init(url: "x", duration: 250) })
        #expect(sb.locate(0)! == (0, 0, 0))
        #expect(sb.locate(59)! == (0, 1, 0))      // 第 5 帧 → 第 2 行第 1 列
        #expect(sb.locate(250)! == (1, 0, 0))     // 第 25 帧 → 第 2 张图
        #expect(sb.locate(99999)!.sheet == 2)     // 超出末尾 → 最后一张
        #expect(sb.sheets(covering: 240, 510) == 0...2)
    }

    @Test(.enabled(if: ParityTests.lib.streamIDs().contains("8Me2smZujGY"))) func storyboardLevelsFromInfo() {
        let levels = Storyboard.available(in: ParityTests.lib.streamsDir.appendingPathComponent("8Me2smZujGY")).map(\.level)
        #expect(levels.contains("sb1") && levels.contains("sb0"))
    }

    @Test func subtitleEditing() throws {
        var doc = SubtitleDoc(streamID: "X", blockID: "A", blockStart: 0, blockEnd: 20, cues: [
            SubCue(start: 1, end: 3, asr: "あいうえ"), SubCue(start: 2.5, end: 5, asr: "かきくけ", zh: "测试一下"),
        ])
        doc.fixOverlaps()
        #expect(doc.cues[0].end == 2.5)
        let id = doc.cues[0].id
        let splitID = doc.split(id, at: 1.75)
        let new = try #require(splitID)
        #expect(doc.cues.count == 3 && doc.cues[0].asr == "あい" && doc.cues[1].asr == "うえ" && doc.cues[1].id == new)
        doc.mergeWithNext(id)
        #expect(doc.cues.count == 2 && doc.cues[0].asr == "あいうえ" && doc.cues[0].end == 2.5)
        // 每秒 > 12 字算过快：「测试一下」4 字 / 2.5 秒 = 1.6，不快
        #expect(doc.issues()[doc.cues[1].id]?.fast == false)
        let newID = doc.insert(at: 10)
        #expect(doc.cues.last?.id == newID && doc.cues.last?.end == 11.5)
        #expect(doc.progress.translated == 1)
        #expect(doc.srt(.both, relativeTo: 0).contains("测试一下\nかきくけ"))
    }

    @Test func waveformFromGeneratedTone() async throws {
        // 1 秒静音 + 1 秒 440 Hz 正弦（幅度 0.5），写成 wav 再读
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        do {   // 出了作用域 AVAudioFile 才会写完文件头
            let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 32000)!
            buf.frameLength = 32000
            for i in 0..<32000 { buf.floatChannelData![0][i] = i < 16000 ? 0 : 0.5 * sin(Float(i) * 2 * .pi * 440 / 16000) }
            try file.write(from: buf)
        }
        let w = try await Waveform.compute(media: LocalMedia(url: url, fileStart: 100, hasVideo: false), from: 100, to: 102)
        #expect(abs(w.mins.count - 200) <= 2)
        #expect(w.start == 100)
        #expect((w.maxs.prefix(90).max() ?? 1) < 0.01)
        #expect((w.maxs.suffix(90).min() ?? 0) > 0.45)
        let p = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).peaks")
        try w.save(to: p)
        let back = try #require(Waveform.load(from: p))
        #expect(back.start == 100 && back.mins.count == w.mins.count)
    }

    /// 12-01：频谱每次滚动都读一次音频，以前读的循环阻塞在 Swift 协作线程池里，同时读十几个就整池卡死（波形一直「正在计算」）。
    /// 现在解码在自己的 GCD 线程上：40 个读 + 一个波形同时跑也要全部读完；取消的读要停下来。
    @Test func manyConcurrentReadsDoNotDeadlock() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1])
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 16000 * 60)!
            buf.frameLength = 16000 * 60
            for i in 0..<Int(buf.frameLength) { buf.floatChannelData![0][i] = 0.3 * sin(Float(i) * 2 * .pi * 440 / 16000) }
            try file.write(from: buf)
        }
        let m = LocalMedia(url: url, fileStart: 0, hasVideo: false)
        let finished = try await withThrowingTaskGroup(of: Int.self) { g -> Int in
            g.addTask { _ = try await Waveform.compute(media: m, from: 0, to: 60); return 1 }
            for k in 0..<40 { g.addTask { _ = try await PCM.read(media: m, from: Double(k), to: Double(k) + 15); return 1 } }
            // 卡死的话这里 60 秒后报错，而不是让测试一直挂着
            g.addTask { try await Task.sleep(for: .seconds(60)); throw ClipError.missing("读音频卡死了") }
            var n = 0
            for try await x in g { n += x; if n == 41 { g.cancelAll(); break } }
            return n
        }
        #expect(finished == 41)
        let t = Task { try await PCM.read(media: m, from: 0, to: 60) }
        t.cancel()
        let r = await t.result
        if case .success(let s) = r { #expect(s.count <= 16000 * 60 + 2048) }   // 取消得太晚也可能读完，但不能卡住
    }

    @Test func spectrogramFindsTheTone() {
        // 2 秒：前 1 秒 440 Hz，后 1 秒 2000 Hz
        let sr = 16000.0
        let samples: [Float] = (0..<32000).map { i in
            let f: Float = i < 16000 ? 440 : 2000
            return 0.5 * sin(Float(i) * 2 * .pi * f / Float(sr))
        }
        let rows = 96
        let sp = Spectrogram.compute(samples: samples, from: 0, to: 2, columns: 40, rows: rows)
        func brightestRow(_ col: Int) -> Int { (0..<rows).max { sp.values[$0 * 40 + col] < sp.values[$1 * 40 + col] }! }
        #expect(abs(brightestRow(10) - Spectrogram.row(of: 440, rows: rows)) <= 2)
        #expect(abs(brightestRow(30) - Spectrogram.row(of: 2000, rows: rows)) <= 2)
        #expect(sp.image()?.width == 40)
    }

    @Test func tightenedTimeline() throws {
        // 块 100–160：台词 102–105、106–110、130–140 → 空档 110–130（20s）、140–160（块尾 20s）
        let seg = CutSegment(id: "A", start: 100, end: 160, title: "块")
        let cues = [Cue(start: 102, end: 105, text: "a"), Cue(start: 106, end: 110, text: "b"), Cue(start: 130, end: 140, text: "c")]
        let keep = Tighten.keep(seg, transcript: cues)
        #expect(keep == [100...110.5, 129.5...140.5])
        let cut = Cut(streamID: "X", title: "t", segments: [seg])
        let clips = Timeline.clips(cut: cut, transcript: cues, tighten: true)
        #expect(clips.count == 2 && clips[1].offset == 10.5 && clips.last!.offset + clips.last!.duration == 21.5)
        // 台词随片段平移：130 的那句落到 10.5 + 0.5 = 11.0
        let mapped = ResolveExport.map(cues.map { ($0, $0.text) }, through: clips)
        #expect(mapped.map(\.text) == ["a", "b", "c"])
        #expect(abs(mapped[2].start - 11.0) < 0.02)
        // FCPXML：两个片段，第二个接在第一个之后，入点跳过空档
        let m = MediaManifest(files: [MediaFile(file: "v.mp4", start: 95, end: 165, fps: 60, width: 1920, height: 1080, audioRate: 44100)])
        let xml = ResolveExport.fcpxml(cut: cut, clips: clips, manifest: m, videoDir: URL(fileURLWithPath: "/tmp"), title: "t")
        let doc = try XMLDocument(xmlString: xml)
        let items = try doc.nodes(forXPath: "//spine/asset-clip") as! [XMLElement]
        #expect(items.count == 2)
        #expect(items[1].attribute(forName: "offset")?.stringValue == "630/60s")
        #expect(items[1].attribute(forName: "start")?.stringValue == "2070/60s")   // 129.5 − 95 = 34.5 s
    }

    @Test func keptGapsAndManualCuts() {
        var seg = CutSegment(id: "A", start: 100, end: 160, title: "块")
        let cues = [Cue(start: 102, end: 105, text: "a"), Cue(start: 106, end: 110, text: "b"), Cue(start: 130, end: 140, text: "c")]
        // 留住 110–130 的空档：只剩块尾被切
        seg.toggleGap(110...130)
        #expect(Tighten.removals(seg, transcript: cues).map(\.kind) == [.keptGap, .gap])
        #expect(Tighten.keep(seg, transcript: cues) == [100...140.5])
        // 再点一次恢复切掉
        seg.toggleGap(110...130)
        #expect(seg.kept == nil)
        // 手动剪掉 102–105 那句；相接的剪切会合并
        seg.addCut(102, 104)
        seg.addCut(104, 105)
        #expect(seg.cuts == [Span(102, 105)])
        #expect(Tighten.keep(seg, transcript: cues) == [100...102, 105...110.5, 129.5...140.5])
        #expect(Tighten.estimate(seg, transcript: cues) == 18.5)
        // 块外的部分不算；恢复
        seg.addCut(150, 200)
        #expect(Tighten.removals(seg, transcript: cues).last!.range == 150...160)
        #expect(Tighten.keep(seg, transcript: cues).last == 129.5...140.5)
        seg.removeCuts(overlapping: 103, 103)
        seg.removeCuts(overlapping: 155, 155)
        #expect(seg.cuts == nil)
        // 旧的 cut.json（没有这两个字段）照样能读
        let old = #"{"id":"A","start":1,"end":2,"title":"t","note":"","enabled":true}"#
        #expect((try? JSONDecoder().decode(CutSegment.self, from: Data(old.utf8)))?.cuts == nil)
    }

    @Test func loudnessCountsBurstsNotSustainedMusic() {
        // 20 分钟常态 -40 dB；第 3 分钟有 2 秒尖叫（-15），第 10–13 分钟是持续大声的音乐（-20）
        var db = [Float](repeating: -40, count: 1200)
        db[200] = -15; db[201] = -15
        for i in 600..<780 { db[i] = -20 }
        let ex = Loudness(db: db).peakExcess(minutes: 20)
        #expect(ex[3] > 20)
        #expect(ex[11] < 3)            // 整分钟都响 = BGM，不算激动
        #expect(ex[5] == 0)
        let peaks = Loudness(db: db).peakExcess(minutes: 20)
        #expect(peaks.indices.max { peaks[$0] < peaks[$1] } == 3)
    }

    @Test func browserLoginErrorsAreToldApart() {
        let blocked = #"ERROR: could not find chrome cookies database in "/Users/x/Library/Application Support/Google/Chrome""#
        guard case .browserBlocked("chrome")? = Sidecar.classify(blocked, browser: "chrome") else { Issue.record("应是 browserBlocked"); return }
        guard case .keychainDenied? = Sidecar.classify("ERROR: Failed to decrypt with DPAPI", browser: "chrome") else { Issue.record("应是 keychainDenied"); return }
        guard case .botCheck? = Sidecar.classify("ERROR: Sign in to confirm you’re not a bot", browser: nil) else { Issue.record("应是 botCheck"); return }
        // 用 cookies.txt 时不会误判成浏览器问题
        #expect(Sidecar.classify(blocked, browser: nil) == nil)
    }

    @Test func numberedLinesWriteWithoutClobberingHumanEdits() {
        let block = CutSegment(id: "A", start: 0, end: 60, title: "")
        var doc = SubtitleDoc.draft(transcript: [Cue(start: 1, end: 3, text: "一。"), Cue(start: 10, end: 12, text: "二。"), Cue(start: 20, end: 22, text: "三。")],
                                    streamID: "X", block: block)
        doc.cues[1].zh = "人写的"
        let lines = SubtitleDoc.parseNumbered("1\t第一\r\n#2\t第二\n# 注释\n7\t越界\n3\t第三\n")
        #expect(lines.map(\.n) == [1, 2, 7, 3])
        let r = doc.apply(lines, field: .zh)
        #expect(r.changed == 2 && r.kept == [2] && r.missing == [7])
        #expect(doc.cues.map(\.zh) == ["第一", "人写的", "第三"])
        #expect(doc.cues.map(\.isDraft) == [true, false, true] && doc.drafts == 2)
        // agent 可以改自己的草稿，人写的照样不碰
        let r2 = doc.apply([(1, "第一（改）"), (2, "又来")], field: .zh)
        #expect(r2.changed == 1 && r2.kept == [2] && doc.cues[0].zh == "第一（改）")
        // 人确认过的草稿就算人的了
        doc.cues[2].draft = nil
        #expect(doc.apply([(3, "再改")], field: .zh).kept == [3])
        #expect(doc.apply(lines, field: .zh, overwrite: true).changed == 2)   // 第 3 句本来就是「第三」
        #expect(doc.cues[1].zh == "第二")
        #expect(doc.apply([(1, "一！")], field: .ja).changed == 1 && doc.cues[0].isProofread)
    }

    @Test func laterASRReplacesOnlyUntouchedLines() {
        let block = CutSegment(id: "A", start: 0, end: 60, title: "")
        // 初稿时只有 YouTube 字幕
        let yt = [Cue(start: 1, end: 3, text: "ゆーちゅーぶ一"), Cue(start: 10, end: 12, text: "ゆーちゅーぶ二"), Cue(start: 20, end: 22, text: "ゆーちゅーぶ三")]
        var doc = SubtitleDoc.draft(transcript: yt, streamID: "X", block: block)
        #expect(doc.cues.count == 3)
        doc.cues[1].zh = "已经翻好的"            // 第二句动过
        // 后来 0–30 秒跑了 ASR
        let asr = [Cue(start: 1.2, end: 3, text: "えーえすあーる一"), Cue(start: 10.1, end: 12, text: "えーえすあーる二"), Cue(start: 20.5, end: 22, text: "えーえすあーる三")]
        let isASR = { (c: Cue) in c.text.hasPrefix("えー") }
        let n = doc.adoptASR(transcript: asr, asrCoverage: [0...30], isASR: isASR, block: block)
        #expect(n == 2)
        #expect(doc.cues.map(\.asr) == ["えーえすあーる一", "ゆーちゅーぶ二", "えーえすあーる三"])
        #expect(doc.cues[1].zh == "已经翻好的")
        // 再来一次：已经是 ASR 了，不动（手调的时间也不会被冲掉）
        doc.cues[0].end = 2.5
        #expect(doc.adoptASR(transcript: asr, asrCoverage: [0...30], isASR: isASR, block: block) == 0)
        #expect(doc.cues[0].end == 2.5)
        // ASR 没覆盖的时段不动
        var doc2 = SubtitleDoc.draft(transcript: yt, streamID: "X", block: block)
        #expect(doc2.adoptASR(transcript: asr, asrCoverage: [30...60], isASR: isASR, block: block) == 0)

        // agent 在 YouTube 底稿上写的草稿：跟着换掉（中文作废）；人确认过的照样留
        var doc3 = SubtitleDoc.draft(transcript: yt, streamID: "X", block: block)
        _ = doc3.apply([(1, "机器一"), (2, "机器二"), (3, "机器三")], field: .zh)
        doc3.cues[1].draft = nil                     // 第二句人确认了
        #expect(doc3.adoptASR(transcript: asr, asrCoverage: [0...30], isASR: isASR, block: block) == 2)
        #expect(doc3.cues.map(\.asr) == ["えーえすあーる一", "ゆーちゅーぶ二", "えーえすあーる三"])
        #expect(doc3.cues.map(\.zh) == ["", "机器二", ""])
        // 在 ASR 底稿上重翻的草稿，下次打开不会再被换掉
        _ = doc3.apply([(1, "新一"), (3, "新三")], field: .zh)
        #expect(doc3.adoptASR(transcript: asr, asrCoverage: [0...30], isASR: isASR, block: block) == 0)
        #expect(doc3.cues.map(\.zh) == ["新一", "机器二", "新三"])
    }

    @Test func edgeShortcutTargetsLineAtPlayheadOrNext() {
        let a = SubCue(start: 10, end: 12, asr: "a"), b = SubCue(start: 15, end: 18, asr: "b"), c = SubCue(start: 17, end: 20, asr: "c")
        let doc = SubtitleDoc(streamID: "X", blockID: "A", blockStart: 0, blockEnd: 30, cues: [a, b, c])
        // 播放头在 a 里 → a
        #expect(doc.edgeTarget(at: 11, selected: nil, last: nil)?.id == a.id)
        // 空档里 → 下一句
        #expect(doc.edgeTarget(at: 13, selected: nil, last: nil)?.id == b.id)
        // b、c 重叠处：选中的优先
        #expect(doc.edgeTarget(at: 17.5, selected: c.id, last: nil)?.id == c.id)
        #expect(doc.edgeTarget(at: 17.5, selected: nil, last: nil)?.id == b.id)
        // 播放头在 a 里时，选中的不是 a 也调 a
        #expect(doc.edgeTarget(at: 11.5, selected: b.id, last: a.id)?.id == a.id)   // 播放头仍在 a 里
        // a 的起点被推过了播放头：还选着 a、刚调过 a → 继续调 a
        let moved = SubtitleDoc(streamID: "X", blockID: "A", blockStart: 0, blockEnd: 30,
                                cues: [SubCue(id: a.id, start: 11.6, end: 12, asr: "a"), b, c])
        #expect(moved.edgeTarget(at: 11.5, selected: a.id, last: a.id)?.id == a.id)
        // 没选着它了 → 回到「下一句」规则
        #expect(moved.edgeTarget(at: 11.5, selected: nil, last: a.id)?.id == a.id)  // 下一句恰好也是 a
        #expect(moved.edgeTarget(at: 12.5, selected: nil, last: a.id)?.id == b.id)
        // 最后一句之后 → 没有
        #expect(doc.edgeTarget(at: 25, selected: nil, last: nil) == nil)
    }

    @Test func importHandwrittenCutTable() {
        let md = """
        | # | 起 | 止 | 长 | 内容 | 关键台词 | 字卡 |
        |---|---|---|---|---|---|---|
        | 0 | 2:26:44 | 2:26:49 | 0:05 | 冷开场 | やばい | 定格 |
        | 1 | 0:08:25 | 0:09:15 | 0:50 | **鹿なのにワンニャン** 👀 | 角 | 弹幕 |
        """
        let cut = Cut.importMarkdown(md, streamID: "X", title: "t")
        #expect(cut.segments.map(\.id) == ["A", "B"])
        #expect(cut.segments[0].start == 8804)
        #expect(cut.segments[1].title == "鹿なのにワンニャン")
        #expect(cut.segments[1].note == "角 · 弹幕")
    }

    @Test func videoIDs() {
        #expect(Sidecar.videoID(from: "https://www.youtube.com/live/8Me2smZujGY?si=U3t4bU6mrq6WlW4X") == "8Me2smZujGY")
        #expect(Sidecar.videoID(from: "https://www.youtube.com/watch?v=McUkLff3U8U&t=10s") == "McUkLff3U8U")
        #expect(Sidecar.videoID(from: "https://youtu.be/McUkLff3U8U") == "McUkLff3U8U")
        #expect(Sidecar.videoID(from: "not a url") == nil)
    }

    @Test func cookieImportKeepsOnlyYouTube() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = dir.appendingPathComponent("all.txt"), dst = dir.appendingPathComponent("cookies.txt")
        try """
        # Netscape HTTP Cookie File
        .youtube.com\tTRUE\t/\tTRUE\t0\tSID\tx
        #HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t0\tHSID\ty
        .bilibili.com\tTRUE\t/\tFALSE\t0\tSESSDATA\tz
        mail.google.com\tFALSE\t/\tTRUE\t0\tGX\tw
        """.write(to: src, atomically: true, encoding: .utf8)
        let r = try Cookies.importNetscape(from: src, to: dst)
        #expect(r.kept == 2 && r.dropped == 2)
        let out = try String(contentsOf: dst, encoding: .utf8)
        #expect(!out.contains("bilibili") && !out.contains("mail.google"))
        let perms = try FileManager.default.attributesOfItem(atPath: dst.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
    }
}

/// 用 ~/clip/streams 里的真实数据，和 Python 版 scout.py 的结果对齐。数据不在时跳过。
@Suite struct ParityTests {
    static let lib = Library(root: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    static var hasBridge: Bool { lib.streamIDs().contains("McUkLff3U8U") }

    @Test(.enabled(if: hasBridge)) func bridgeStreamMatchesPython() throws {
        let s = try Self.lib.load("McUkLff3U8U")
        #expect(s.youtubeSubs.count == 2337)  // Python: 字幕 2337 行
        #expect(s.transcriptSource == .youtube || s.transcriptSource == .mixed)
        #expect(s.chat.count == 1419)         // 1413 条普通弹幕 + 3 SC + 3 会员
        let peaks = Signals.compute(s, discountGreetings: false).peaks(top: 10)
        // Python peaks.md 的前 5 个：4:21, 1:33, 4:25–4:27, 0:23, 0:45–0:46
        #expect(peaks.prefix(5).map(\.first) == [261, 93, 265, 23, 45])
        #expect(peaks[2].last == 267)
        #expect(abs(peaks[0].score - 4.0) < 0.05)
    }

    /// 成片预览拼出来的长度要和导出的时间线一致（完整 / 紧缩）
    @Test(.enabled(if: lib.streamIDs().contains("8Me2smZujGY"))) func cutPreviewMatchesTimeline() async throws {
        let s = try Self.lib.load("8Me2smZujGY")
        guard let cut = Cut.load(from: s.dir), MediaManifest.load(from: s.dir).files.count >= cut.enabled.count else { return }
        for tight in [false, true] {
            let b = try await CutPreview.build(cut: cut, stream: s, tight: tight)
            #expect(abs(b.composition.duration.seconds - b.duration) < 0.1)
            #expect(b.clip(at: 0)?.segID == cut.enabled.first?.id)
            #expect(!b.cues.isEmpty)
        }
    }

    @Test(.enabled(if: lib.streamIDs().contains("8Me2smZujGY"))) func greetingsAreDiscounted() throws {
        let s = try Self.lib.load("8Me2smZujGY")
        // 开场 0:00–0:03 的峰值只是「こんまほ」「きちゃ」：降权后不应再排进前 5
        let raw = Signals.compute(s, discountGreetings: false).peaks(top: 5).map(\.first)
        let adj = Signals.compute(s).peaks(top: 5).map(\.first)
        #expect(raw.contains { $0 <= 2 })
        #expect(!adj.contains { $0 <= 2 })
        #expect(adj.contains(146))   // 2:26 落下死危機仍然在
    }

    @Test(.enabled(if: hasBridge)) func asrPatchesYouTubeSubsOnlyWhereItCovers() throws {
        let s = try Self.lib.load("McUkLff3U8U")
        guard s.transcriptSource == .mixed else { return }   // 没补过 ASR 就跳过
        // 4:21 补转过 → ASR；开头 → YouTube
        #expect(s.transcript.filter { $0.start >= 15661 && $0.start < 15700 }.allSatisfy { s.origin(of: $0) == .asr })
        #expect(s.transcript.filter { $0.start < 300 }.allSatisfy { s.origin(of: $0) == .youtube })
        // 补转的区间外仍是 YouTube 字幕：开头几分钟必须有台词
        #expect(s.transcript.contains { $0.start < 300 })
        #expect(s.transcript.count > 2000)
    }

    @Test(.enabled(if: lib.streamIDs().contains("8Me2smZujGY"))) func embeddingsFindKnownMoments() throws {
        let s = try Self.lib.load("8Me2smZujGY")
        let idx = try EmbeddingIndex.cached(for: s)
        #expect(idx.dim == 512)
        // 话题断点里要有骑马线的开头（1:44±3）和结尾（2:30±3）
        let b = idx.boundaries()
        #expect(b.contains { abs($0 - 104) <= 3 })
        #expect(b.contains { abs($0 - 150) <= 3 })
        // 换说法的查询也能找到已知段落
        let search = HybridSearch(stream: s, index: idx)
        #expect(search.search("ブロックが卵焼きみたいで気持ち悪い", k: 1).first.map { abs($0.minute - 44) <= 1 } == true)
        #expect(search.search("明日の朝は寝てるから挨拶しない", k: 1).first.map { abs($0.minute - 244) <= 2 } == true)
        // 漂移：每分钟一个 0–1 的值，开头没有「之前」的窗口时为 0
        let drift = idx.drift()
        #expect(drift.count == idx.minutes.count)
        #expect(drift.allSatisfy { $0 >= 0 && $0 <= 1 })
        #expect(drift[0] == 0)
        // 缓存往返
        let again = try #require(EmbeddingIndex.load(from: s.dir))
        #expect(again.fingerprint == idx.fingerprint && again.minutes.count == idx.minutes.count)
    }

    @Test(.enabled(if: hasBridge)) func digestStaysInBudget() throws {
        let d = Digest(stream: try Self.lib.load("McUkLff3U8U"))
        #expect(TokenEstimate.of(d.card()) <= 200)
        for budget in [1000, 3000] {
            #expect(TokenEstimate.of(d.overview(budget: budget)) <= budget)
        }
        #expect(TokenEstimate.of(d.window(at: 15690, radius: 90, budget: 1500)) <= 1500)
    }
}

@Suite struct TriageTests {
    @Test func commentTimestamps() {
        #expect(Comments.stamps(in: "1:23:45 ここ好き 12:05 も草", duration: 6000) == [725, 5025])
        #expect(Comments.stamps(in: "35：00 かわいい", duration: nil) == [2100])
        #expect(Comments.stamps(in: "3:99 は時刻じゃない、2:00:00 は長さ超え", duration: 3600).isEmpty)
        let toc = Comment(text: "", likes: 0, stamps: [1, 2, 3, 4, 5])
        #expect(toc.isTOC)
    }

    @Test func chaptersFromDescription() {
        let d = "今日の配信\n0:00 開始\n12:30 - 馬\n1:02:03 〆\nおわり"
        let ch = Comments.chapters(fromDescription: d, duration: 7200)
        #expect(ch.map(\.start) == [0, 750, 3723])
        #expect(ch[1].title == "馬")
        #expect(Comments.chapters(fromDescription: "0:00 開始", duration: nil).isEmpty)
    }

    @Test func aucAndRobustZ() {
        #expect(Triage.auc([1, 2, 3, 4, 5, 6], [false, false, false, true, true, true]) == 1)
        #expect(Triage.auc([1, 1, 1, 1, 1, 1], [false, false, false, true, true, true]) == 0.5)
        // 后半段整体变多不算高光；只有突然的一格冒出来
        var x = [Double](repeating: 5, count: 40) + [Double](repeating: 20, count: 40)
        x[60] = 60
        let z = Triage.robustZ(x, window: 20)
        #expect(z[60] > 3)
        #expect(abs(z[70]) < 1 && abs(z[10]) < 1)
    }

    /// 合成一场：平时稀稀拉拉，第 40 分钟刷屏大笑、复读主播刚说的词，评论也点到这里
    @Test func syntheticStreamFindsTheMoment() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("triage-\(UUID().uuidString)")
        let src = dir.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try #"{"id":"SYNTH","title":"t","duration":5400}"#.write(to: src.appendingPathComponent("src.info.json"), atomically: true, encoding: .utf8)
        var lines: [String] = []
        func msg(_ t: Double, _ text: String, _ a: Int) {
            lines.append(#"{"replayChatItemAction":{"actions":[{"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"message":{"runs":[{"text":"\#(text)"}]},"authorExternalChannelId":"U\#(a)"}}}}],"videoOffsetTimeMsec":"\#(Int(t * 1000))"}}"#)
        }
        let chatter = ["畑", "今日も雑談", "マイクラ楽しい", "ねむい", "それな", "なるほど", "水分補給して"]
        var r = SystemRandomNumberGenerator()
        for t in Swift.stride(from: 5.0, to: 5400, by: 12) { msg(t, chatter.randomElement(using: &r)!, Int.random(in: 0..<50, using: &r)) }
        for k in 0..<60 { msg(2410 + Double(k) * 0.5, k % 3 == 0 ? "お馬さん草" : "wwwww", 100 + k) }
        try lines.joined(separator: "\n").write(to: src.appendingPathComponent("src.live_chat.json"), atomically: true, encoding: .utf8)
        func stamp(_ t: Double) -> String { String(format: "%02d:%02d:%06.3f", Int(t) / 3600, Int(t) / 60 % 60, t.truncatingRemainder(dividingBy: 60)) }
        var vtt = "WEBVTT\n\n"
        for t in Swift.stride(from: 0, to: 5400, by: 6) {
            let text = t == 2394 ? "お馬さんになってよ" : ["今日は畑を作ります", "えっとね", "そうそう", "ここに置いて"][t / 6 % 4]
            vtt += "\(stamp(Double(t))) --> \(stamp(Double(t) + 5))\n\(text)\n\n"
        }
        try vtt.write(to: src.appendingPathComponent("src.ja.vtt"), atomically: true, encoding: .utf8)
        let comments = #"{"comments":[{"text":"40:15 お馬さんｗｗｗ","like_count":30,"parent":"root"},{"text":"40:20 ここ","like_count":2,"parent":"root"}]}"#
        try comments.write(to: src.appendingPathComponent("comments.info.json"), atomically: true, encoding: .utf8)

        let s = try StreamData.load(dir: dir)
        #expect(s.chat.first?.author != nil)
        #expect(s.comments.count == 2)
        let t = Triage.compute(s)
        let top = try #require(t.peaks.first)
        #expect(abs(top.time - 2400) <= 60)
        #expect(t.available.contains(.comments) && t.available.contains(.authors))
        let blind = Triage.compute(s, options: { var o = TriageOptions(); o.useComments = false; return o }())
        #expect(abs((blind.peaks.first?.time ?? 0) - 2400) <= 60)
    }
}

@Suite struct PoolTests {
    @Test func chatTableRoundTrip() {
        let msgs = [ChatMessage(time: 1.5, text: "草\tw\nほんと", paid: false, author: "UCx"), ChatMessage(time: 9, text: "", paid: true)]
        let back = ChatTable.parse(ChatTable.render(msgs))
        #expect(back.count == 2)
        #expect(back[0].text == "草 w ほんと" && back[0].author == "UCx" && back[1].paid && back[1].author == nil)
    }

    /// CLIPKIT_SLIM_TEST_DIR 指向一份 src/ 的副本时，精简它并确认精简前后算出来的粗筛一样
    @Test func slimKeepsTriageIdentical() throws {
        guard let path = ProcessInfo.processInfo.environment["CLIPKIT_SLIM_TEST_DIR"] else { return }
        let dir = URL(fileURLWithPath: path)
        let before = Triage.compute(try StreamData.load(dir: dir))
        let (a, b) = try Pool.slim(dir.appendingPathComponent("src"))
        let after = Triage.compute(try StreamData.load(dir: dir))
        print("slim \(a) → \(b) bytes")
        #expect(b < a)
        #expect(before.peaks.map(\.time) == after.peaks.map(\.time))
        #expect(before.stats.chat == after.stats.chat && before.stats.comments == after.stats.comments)
    }
}

@Test func gapsFollowBlockSubtitles() {
    let seg = CutSegment(id: "A", start: 0, end: 60, title: "")
    // 原始台词：0–10 有话，10–30 空档，30–40 有话，40–60 空档
    let base = [Cue(start: 0, end: 10, text: "あ"), Cue(start: 30, end: 40, text: "い")]
    func gaps(_ doc: SubtitleDoc?) -> [ClosedRange<Seconds>] { Tighten.gaps(in: seg, transcript: Speech.cues(for: seg, base: base, doc: doc)) }
    #expect(gaps(nil) == [10...30, 40...60])
    // 在 10–30 的空档里手加一句（只有中文）→ 那段不再整个是空档
    let added = SubtitleDoc(streamID: "x", blockID: "A", blockStart: 0, blockEnd: 60, cues: [
        SubCue(start: 0, end: 10, asr: "あ"), SubCue(start: 18, end: 21, asr: "", zh: "手加的"), SubCue(start: 30, end: 40, asr: "い"),
    ])
    #expect(gaps(added) == [10...18, 21...30, 40...60])
    // 删掉 30–40 那句 → 10 秒之后全是空档；文字全空的句子也不算有人说话
    let removed = SubtitleDoc(streamID: "x", blockID: "A", blockStart: 0, blockEnd: 60, cues: [
        SubCue(start: 0, end: 10, asr: "あ"), SubCue(start: 30, end: 40, asr: " ", ja: "", zh: ""),
    ])
    #expect(gaps(removed) == [10...60])
    // 块后来拉长到 60，但字幕文件只覆盖 0–35：35 之后照旧用原始台词（30–40 那句在 35 之后的部分还算有人说话，不会凭空多出空档）
    let short = SubtitleDoc(streamID: "x", blockID: "A", blockStart: 0, blockEnd: 35, cues: [SubCue(start: 0, end: 10, asr: "あ")])
    #expect(gaps(short) == [10...35, 40...60])
    // 别的块的字幕文件不算
    let other = SubtitleDoc(streamID: "x", blockID: "B", blockStart: 0, blockEnd: 60, cues: [])
    #expect(gaps(other) == [10...30, 40...60])
}

@Test func overlappingASRUsesNewestFile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("asr-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    // 旧：25:00 开始的一小段；新：0 开始的整段，覆盖了旧的
    let old = dir.appendingPathComponent("seg_01500.ja.srt"), new = dir.appendingPathComponent("seg_00000.ja.srt")
    try "1\n00:00:15,000 --> 00:00:16,000\n旧的一句\n\n".write(to: old, atomically: true, encoding: .utf8)
    try "1\n00:25:15,000 --> 00:25:16,000\n新的一句\n\n2\n00:29:00,000 --> 00:29:01,000\n结尾\n\n".write(to: new, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: old.path)
    let (cues, covered) = StreamData.loadASR(dir)
    #expect(cues.map(\.text) == ["新的一句", "结尾"])
    #expect(covered.count == 2)
    // 反过来：小段更新，就用小段那一句
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: new.path)
    #expect(StreamData.loadASR(dir).0.map(\.text) == ["旧的一句", "结尾"])
}

@Test func classifiesNetworkTimeout() {
    let log = """
    [download] Destination: /x/seg_00900.m4a
    [tcp @ 0x1] Connection to tcp://rr1---sn-x.googlevideo.com:443 failed: Operation timed out
    Error opening input file https://rr1---sn-x.googlevideo.com/videoplayback?expire=1&sig=abc.
    Error opening input files: Operation timed out
    ERROR: ffmpeg exited with code 196
    """
    guard case .network(let why)? = Sidecar.classify(log, browser: nil) else { Issue.record("没认成网络问题"); return }
    #expect(!why.contains("sig="))
    // launchd 只给了大写的：要补上 ffmpeg 认的小写
    let add = Sidecar.systemProxyEnv(["HTTPS_PROXY": "http://x:1", "NO_PROXY": "localhost"], system: [:])
    #expect(add["http_proxy"] == "http://x:1" && add["https_proxy"] == "http://x:1" && add["no_proxy"] == "localhost")
    #expect(add["HTTPS_PROXY"] == nil)
    // 什么都没有：用系统设置
    let sys = Sidecar.systemProxyEnv([:], system: ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 1082])
    #expect(sys["http_proxy"] == "http://127.0.0.1:1082")
    #expect(Sidecar.systemProxyEnv([:], system: [:]).isEmpty)
}

@Test func classifiesOutdatedYtdlp() {
    // 11-27：YouTube 换了播放器，旧 yt-dlp 的 n 验证失败，只剩缩略图，最后的 ERROR 看不出原因
    let log = """
    WARNING: [youtube] 8EqvMGx7kWI: n challenge solving failed: Some formats may be missing.
    WARNING: Only images are available for download. use --list-formats to see them
    ERROR: [youtube] 8EqvMGx7kWI: Requested format is not available. Use --list-formats for a list of available formats
    """
    guard case .outdated = Sidecar.classify(log, browser: "chrome") else { Issue.record("应该认成 yt-dlp 过时"); return }
    #expect(Sidecar.classify("ERROR: Sign in to confirm you’re not a bot", browser: nil).map { "\($0)" } == "\(Sidecar.Failure.botCheck)")
    #expect(Sidecar.classify("ERROR: Requested format is not available", browser: nil) == nil)
}

@Suite struct TranslationTests {
    /// 130 句，第 70 句后停 20 秒；第 2 句是人定稿的、第 3 句是 agent 草稿；10 秒处刷了 3 次「かわいい」
    func fixture() throws -> (StreamData, CutSegment, SubtitleDoc, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tr-\(UUID().uuidString)")
        let src = dir.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try #"{"id":"TR","title":"测试场","duration":2000}"#.write(to: src.appendingPathComponent("src.info.json"), atomically: true, encoding: .utf8)
        func msg(_ t: Double, _ text: String) -> String {
            #"{"replayChatItemAction":{"actions":[{"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"message":{"runs":[{"text":"\#(text)"}]},"authorExternalChannelId":"U1"}}}}],"videoOffsetTimeMsec":"\#(Int(t * 1000))"}}"#
        }
        try [msg(10, "かわいい"), msg(11, "かわいい"), msg(12, "かわいい"), msg(13, "草")].joined(separator: "\n")
            .write(to: src.appendingPathComponent("src.live_chat.json"), atomically: true, encoding: .utf8)
        try "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nx\n\n".write(to: src.appendingPathComponent("src.ja.vtt"), atomically: true, encoding: .utf8)
        let s = try StreamData.load(dir: dir)
        var t = 5.0
        var cues: [SubCue] = []
        for i in 1...130 {
            cues.append(SubCue(start: t, end: t + 2, asr: "日本語\(i)"))
            t += i == 70 ? 22 : 3
        }
        cues[1].zh = "人写的"
        cues[2].zh = "机器写的"; cues[2].draft = true
        let seg = CutSegment(id: "D", start: 0, end: t, title: "块标题", note: "想法备注 · 0:00:20 标记一")
        return (s, seg, SubtitleDoc(streamID: "TR", blockID: "D", blockStart: 0, blockEnd: t, cues: cues), dir)
    }

    @Test func chunksBreakAtPauses() throws {
        let (_, _, doc, dir) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let parts = Translation.chunks(doc, size: 60)
        #expect(parts.first == 1...70)              // 目标 60 附近（45–75）停顿最长的是 70 后面
        #expect(parts.last?.upperBound == 130)
        #expect(zip(parts, parts.dropFirst()).allSatisfy { $0.upperBound + 1 == $1.lowerBound })
    }

    @Test func packHasStatesChatAndWriteBack() throws {
        let (s, seg, doc, dir) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = Translation.pack(stream: s, seg: seg, doc: doc, from: 1, to: 5, glossary: "まほろ → 真秀", command: "/x/clipkit")
        #expect(p.contains("2\t00:08\t日本語2\t人写的\t定稿"))
        #expect(p.contains("3\t00:11\t日本語3\t机器写的\t草稿"))
        #expect(p.contains("1\t00:05\t日本語1\t\t空"))
        #expect(p.contains("かわいい ×3") && p.contains("草"))
        #expect(p.contains("まほろ → 真秀"))
        #expect(p.contains("标记：00:20 标记一") && p.contains("备注：想法备注"))
        #expect(p.contains("## 写回（4 句要写）"))                   // 5 句里 1 句定稿
        #expect(p.contains("/x/clipkit subs set TR D <<'EOF'"))
        #expect(p.contains("6\t日本語6"))                             // 后文
        let mid = Translation.pack(stream: s, seg: seg, doc: doc, from: 10, to: 12)
        #expect(mid.contains("## 前文") && mid.contains("4\t日本語4") && !mid.contains("3\t日本語3\t"))  // 前 6 句
    }

    @Test func planSkipsFinishedChunks() throws {
        let (s, seg, doc, dir) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        var done = doc
        for i in 0..<70 { done.cues[i].zh = "好"; done.cues[i].draft = nil }
        let plan = Translation.plan(stream: s, blocks: [(seg, done)], size: 60, cli: "/x/clipkit", root: "/r")
        let task = try #require(plan.tasks.first)
        #expect(task.blocks.map(\.id) == ["P1", "R"])            // 1–70 都定稿了，只剩 71–130
        #expect(task.blocks[0].instructions.contains("--from 71 --to 130"))
        #expect(task.blocks[1].type == "review" && task.blocks[1].deps == ["P1"])
        for i in 70..<130 { done.cues[i].zh = "好" }
        #expect(Translation.plan(stream: s, blocks: [(seg, done)], size: 60, cli: "k", root: "/r").tasks.isEmpty)
    }
}

@Suite struct ReviewTests {
    @Test func windowsOverlapAndCoverEverything() {
        let w = Review.windows(count: 100, size: 30, overlap: 10)
        #expect(w.first == 1...30 && w[1] == 21...50)
        #expect(w.last?.upperBound == 100)
        #expect(zip(w, w.dropFirst()).allSatisfy { $0.upperBound - $1.lowerBound + 1 == 10 || $1.upperBound == 100 })
        #expect(Review.windows(count: 39, size: 30, overlap: 10) == [1...30, 21...39])
        #expect(Review.windows(count: 33, size: 30, overlap: 10) == [1...33])   // 剩下的不到半个窗口，并进前一个
        #expect(Review.windows(count: 12) == [1...12])
    }

    @Test func claimsAreExclusiveAndExpire() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = Review.windows(count: 70)                      // 1-30 21-50 41-70
        // 8 个 agent 同时抢：每个窗口正好被一个人拿到
        let got = UnsafeMutableBufferPointer<ClosedRange<Int>?>.allocate(capacity: 8)
        defer { got.deallocate() }
        DispatchQueue.concurrentPerform(iterations: 8) { k in
            got[k] = try? Review.claimNext(dir, block: "D", pass: 1, windows: w, agent: "a\(k)")
        }
        let taken = got.compactMap { $0 }
        #expect(taken.count == 3 && Set(taken.map(\.lowerBound)) == [1, 21, 41])
        #expect(try Review.claimNext(dir, block: "D", pass: 1, windows: w, agent: "late") == nil)
        // 第 2 轮是独立的
        #expect(try Review.claimNext(dir, block: "D", pass: 2, windows: w, agent: "b") == 1...30)
        // 扫完一个；另外两个过期后可以重新认领
        try Review.markDone(dir, block: "D", pass: 1, window: 1...30, agent: "a0")
        let later = Date().addingTimeInterval(Review.staleAfter + 60)
        #expect(Review.state(dir, block: "D", pass: 1, window: 1...30, now: later) == .done)
        #expect(try Review.claimNext(dir, block: "D", pass: 1, windows: w, agent: "c", now: later) == 21...50)
        #expect(Review.progress(dir, block: "D", pass: 1, windows: w).done == 1)
        #expect(Review.passes(dir, block: "D") == 2)
    }

    @Test func notesAppendConcurrently() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        DispatchQueue.concurrentPerform(iterations: 40) { k in
            try? Review.append(dir, block: "D", Review.Note(pass: 1, agent: "a\(k % 4)", line: k + 1, kind: .lookup,
                                                            text: String(repeating: "查", count: 200), source: "https://example.com/\(k)"))
        }
        let notes = Review.notes(dir, block: "D")
        #expect(notes.count == 40 && Set(notes.map(\.line)).count == 40)
    }

    @Test func lintFlagsCommas() {
        var doc = SubtitleDoc(streamID: "X", blockID: "D", blockStart: 0, blockEnd: 10, cues: [
            SubCue(start: 0, end: 1, asr: "a", zh: "不对，是持续伤害"),
            SubCue(start: 1, end: 2, asr: "b", zh: "不对 是持续伤害"),
        ])
        doc.cues[0].draft = true
        let issues = Translation.lint([1, 2], doc: doc, glossary: nil)
        #expect(issues.contains { $0.contains("逗号") && $0.hasSuffix("：1") })
    }
}

@Suite struct AgentSOPTests {
    @Test func templatesFillEveryPlaceholder() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var p = AgentSOP.Params(streamID: "X1", title: "【Minecraft】テスト配信", blocks: ["A", "D"], someBlocks: true,
                                lines: 120, clipkit: "/k", root: root.path)
        p.name = "X1 翻译 1"
        for role in AgentSOP.Role.allCases {
            let (title, prompt) = try AgentSOP.render(role, p)
            #expect(!prompt.contains("{{"), "\(role) 还有没填的空")
            #expect(!title.isEmpty)
        }
        let (_, c) = try AgentSOP.render(.coordinator, p)
        #expect(c.contains("/k alma X1 --blocks A,D --role translate"))
        p.someBlocks = false
        let (_, all) = try AgentSOP.render(.coordinator, p)
        #expect(all.contains("/k alma X1 --role translate"))
    }
}

@Suite struct ASRPlanTests {
    @Test func onlyUntranscribedGaps() {
        let covered: [ClosedRange<Seconds>] = [100...400, 380...600, 900...1000]
        #expect(ASRPlan.gaps(covered: covered, from: 0, to: 1200) == [0...100, 600...900, 1000...1200])
        #expect(ASRPlan.gaps(covered: covered, from: 150, to: 550).isEmpty)
        // 两段之间 3 秒的缝不转
        #expect(ASRPlan.gaps(covered: [0...100, 103...200], from: 0, to: 200).isEmpty)
        // 太长的切开
        let long = ASRPlan.gaps(covered: [], from: 0, to: 4000, maxLength: 1800)
        #expect(long.count == 3 && long.first?.lowerBound == 0 && long.last?.upperBound == 4000)
    }

    @Test func splitAtLocalFiles() {
        #expect(ASRPlan.split([0...100], at: [40, 70, 99.5, 300]) == [0...40, 40...70, 70...100])
        #expect(ASRPlan.split([0...100], at: []) == [0...100])
    }
}

@Suite struct TighteningTests {
    @Test func perBlockThreshold() throws {
        // 台词 0–2、5–7、20–22：默认（≥4 秒）只有 7–20 一个空档；阈值调到 2.5 秒，2–5 也算
        let cues = [Cue(start: 100, end: 102, text: "a"), Cue(start: 105, end: 107, text: "b"), Cue(start: 120, end: 122, text: "c")]
        var seg = CutSegment(id: "A", start: 100, end: 122, title: "")
        #expect(Tighten.gaps(in: seg, transcript: cues) == [107...120])
        #expect(Tighten.removals(seg, transcript: cues).map(\.range) == [107.5...119.5])
        seg.tighten = Tightening(minGap: 2.5, pad: 0.2)
        #expect(Tighten.gaps(in: seg, transcript: cues) == [102...105, 107...120])
        let r = Tighten.removals(seg, transcript: cues).map(\.range)
        #expect(abs(r[1].lowerBound - 107.2) < 1e-9 && abs(r[1].upperBound - 119.8) < 1e-9)
        #expect(Tighten.estimate(seg, transcript: cues) < Tighten.estimate(CutSegment(id: "A", start: 100, end: 122, title: ""), transcript: cues))
        // 默认不写进 cut.json
        let json = String(decoding: try JSONEncoder().encode(CutSegment(id: "A", start: 0, end: 1, title: "")), as: UTF8.self)
        #expect(!json.contains("tighten"))
        #expect(Tightening(minGap: 0.3, pad: 5).clamped() == Tightening(minGap: 1, pad: 0.5))
    }
}

@Suite struct RegroupTests {
    func doc() -> (SubtitleDoc, [Cue]) {
        let frags = [Cue(start: 0, end: 1, text: "これは"), Cue(start: 1, end: 2, text: "お菓子"),
                     Cue(start: 2.2, end: 3, text: "だよ。"), Cue(start: 3.5, end: 4, text: "うん。")]
        var a = SubCue(start: 0, end: 2, asr: "これはお菓子", zh: "这是"); a.draft = true
        var b = SubCue(start: 2.2, end: 3, asr: "だよ。", zh: "零食啦"); b.draft = true
        let c = SubCue(start: 3.5, end: 4, asr: "うん。", zh: "嗯")   // 人写的
        return (SubtitleDoc(streamID: "x", blockID: "A", blockStart: 0, blockEnd: 4, cues: [a, b, c]), frags)
    }
    func frag(_ f: [Cue]) -> Regroup.Fragments { { c in f.filter { $0.start >= c.start - 0.01 && $0.start < c.end } } }

    @Test func mergeAndSplit() throws {
        var (d, f) = doc()
        let r = try Regroup.apply(try Regroup.parse("1@これは\t这个\n1-2\t是零食啦\n"), to: &d, fragments: frag(f))
        #expect(d.cues.count == 3)
        #expect(d.cues[0].japanese == "これは" && d.cues[0].end == 1)
        #expect(d.cues[1].japanese == "お菓子だよ。" && d.cues[1].start == 1 && d.cues[1].end == 3)
        #expect(d.cues[1].zh == "是零食啦" && d.cues[1].isDraft)
        #expect(r.map[2] == 2 && r.map[3] == 3)
    }

    @Test func refusesHumanLinesAndDangling() throws {
        var (d, f) = doc()
        #expect(throws: Regroup.Failure.self) { try Regroup.apply(try Regroup.parse("2-3\t零食啦嗯\n"), to: &d, fragments: frag(f)) }
        #expect(throws: Regroup.Failure.self) { try Regroup.apply(try Regroup.parse("1@これは\t这个\n"), to: &d, fragments: frag(f)) }
        #expect(d.cues.count == 3)
    }

    @Test func oneRegrouperPerBlock() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rg-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try Regroup.claim(dir, block: "A", agent: "a"))
        #expect(try Regroup.claim(dir, block: "A", agent: "a"))      // 同一个人续上
        #expect(try !Regroup.claim(dir, block: "A", agent: "b"))
        #expect(Review.activeClaims(dir, block: "A").isEmpty)        // 自己的重组认领不挡自己写
        try Regroup.finish(dir, block: "A", agent: "a")
        #expect(Regroup.state(dir, block: "A").0 == .done)
        #expect(try !Regroup.claim(dir, block: "A", agent: "b"))
    }

    @Test func suspectsFlagBrokenLines() {
        let (d, _) = doc()
        var e = d
        e.cues[0].asr = "口がめっちゃ"; e.cues[1].start = 2.1; e.cues[1].asr = "に反応"
        #expect(Regroup.suspects(e)[1] != nil)
    }
}

@Suite struct AlignTests {
    @Test func subtitlesFollowAMovedBlock() {
        // 字幕是块在 100–200 时做的；块挪到 1000–1100
        var a = SubCue(start: 120, end: 122, asr: "旧", zh: "旧的草稿"); a.draft = true
        let human = SubCue(start: 150, end: 152, asr: "人", zh: "人写的")
        var d = SubtitleDoc(streamID: "x", blockID: "B", blockStart: 100, blockEnd: 200, cues: [a, human])
        let t = [Cue(start: 1010, end: 1012, text: "新しい"), Cue(start: 1050, end: 1052, text: "台詞")]
        let block = CutSegment(id: "B", start: 1000, end: 1100, title: "")
        #expect(d.drift(block: block) == .init(outside: 1, humanOutside: 1))
        let r = d.align(transcript: t, block: block)
        #expect(r.moved.map(\.zh) == ["旧的草稿"] && r.added == 2)
        #expect(d.cues.contains { $0.zh == "人写的" })           // 人写的不动
        #expect(d.cues.filter { $0.start >= 1000 }.count == 2)
        // 幂等
        let again = d.align(transcript: t, block: block)
        #expect(again.moved.isEmpty && again.added == 0)
    }
}

@Suite struct ClaimResumeTests {
    @Test func aWorkerGetsItsOwnClaimBack() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cl-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = [1...10, 11...20]
        #expect(try Review.claimNext(dir, block: "A", pass: 0, windows: w, agent: "a") == 1...10)
        #expect(try Review.claimNext(dir, block: "A", pass: 0, windows: w, agent: "b") == 11...20)
        #expect(try Review.claimNext(dir, block: "A", pass: 0, windows: w, agent: "a") == 1...10)   // 断了重来：还是自己那段
        #expect(try Review.claimNext(dir, block: "A", pass: 0, windows: w, agent: "c") == nil)
    }
}

@Suite struct RetimeTests {
    @Test func flashesGrowIntoTheGap() {
        var a = SubCue(start: 10, end: 10.3, asr: "嗯", zh: "嗯"); a.draft = true
        var b = SubCue(start: 10.6, end: 12, asr: "そうだね", zh: "是啊"); b.draft = true
        var c = SubCue(start: 20, end: 20.2, asr: "わ", zh: "哇"); c.draft = true
        let human = SubCue(start: 30, end: 30.2, asr: "え", zh: "诶")
        var d = SubtitleDoc(streamID: "x", blockID: "A", blockStart: 0, blockEnd: 40, cues: [a, b, c, human])
        #expect(d.retime() == 2)
        #expect(d.cues[0].end <= d.cues[1].start)                 // 不压到下一句
        #expect(d.cues[0].duration >= 0.75)                       // 往前借了空档
        #expect(abs(d.cues[2].duration - 0.8) < 0.01)
        #expect(d.cues[3].duration < 0.3)                         // 定稿不动
    }
}
