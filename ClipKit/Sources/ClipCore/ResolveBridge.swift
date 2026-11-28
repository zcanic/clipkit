import Foundation

/// 通过达芬奇的脚本接口（Studio，偏好设置 › 系统 › 常规 › 外部脚本 = 本地）把导出的时间线直接送进当前项目：
/// 导入 FCPXML → 加标记（FCPXML 里的标记达芬奇导入时会丢）→ 加字幕轨导入 SRT，或把中日字幕做成两条视频轨上的 Text+ 片段。
/// 达芬奇只提供 Python 接口，这里写一个小脚本交给系统的 python3 跑。
public enum ResolveBridge {
    /// 字幕怎么进达芬奇。达芬奇的脚本接口只能往第一条字幕轨里放（试过锁轨、禁用轨、trackIndex、
    /// 在上面插空轨、FCPXML caption，都不行），FCPXML 里的标题片段导入时也会丢。
    /// 两种语言各占一轨只能走视频轨：媒体池里的 Text+ 当模板，按帧 AppendToTimeline 到 V2 / V3，再逐个填字。
    public enum SubtitleMode: String, Codable, Sendable, CaseIterable {
        /// 一轨：中文，没翻译的句子显示日语
        case zh
        /// 一轨：每句两行，中文在上日语在下（同一种样式）
        case both
        /// 两条视频轨：V2 日语、V3 中文（只有译文），每句一个 Text+ 片段
        case tracks

        public var label: String {
            switch self {
            case .zh: return "中文字幕轨（没翻译的显示日语）"
            case .both: return "中日一条字幕轨，每句两行"
            case .tracks: return "中日两条视频轨（Text+ 片段）"
            }
        }
    }

    /// 一条 Text+ 视频轨
    public struct TextTrack: Codable, Sendable {
        public let srt: String
        public let track: Int
        public let name: String
        public let font: String
        public let style: String
        public let size: Double
        /// 画面里的竖直位置（0 底 1 顶）
        public let y: Double
    }

    public struct Item: Codable, Sendable {
        public let name: String
        public let fcpxml: String
        /// 放进字幕 1 的
        public let srt: String?
        /// 两条视频轨模式：每条轨一份 SRT
        public let textTracks: [TextTrack]
        public let markers: String
        /// full / tight
        public let version: String
        public init(name: String, fcpxml: URL, srt: URL?, textTracks: [TextTrack] = [], markers: URL, version: String = "full") {
            self.name = name; self.fcpxml = fcpxml.path; self.srt = srt?.path; self.textTracks = textTracks; self.markers = markers.path
            self.version = version
        }
    }
    struct Plan: Codable { let fps: Int; let folder: String; let template: String?; let timelines: [Item] }

    public struct Report: Codable, Sendable {
        public struct Line: Codable, Sendable {
            public let name: String
            public let clips: Int
            public let minutes: Double
            public let markers: Int
            public let markersWanted: Int
            public let subtitles: Int
            public let subtitlesWanted: Int
        }
        public let project: String
        public let timelines: [Line]
    }

    public enum Failure: Error, CustomStringConvertible {
        case notReachable(String)
        case failed(String)
        case noTemplate
        public var description: String {
            switch self {
            case .noTemplate: return "媒体池里没有 Text+ 模板：在达芬奇「特效库 › 工具箱 › 标题」里把 Text+ 拖进媒体池（拖一次就行，ClipKit 会存一份以后自动导入），再送一次"
            case .notReachable(let s): return "连不上达芬奇：\(s)。要先打开达芬奇（Studio），并在「偏好设置 › 系统 › 常规 › 外部脚本」选「本地」"
            case .failed(let s): return "达芬奇：\(s)"
            }
        }
    }

    /// 导出结果 → 要送的时间线（完整 / 紧缩）；字幕用中文 SRT（没翻译的句子是日语）
    public static func items(_ r: ResolveExport.Result, title: String, full: Bool = true, tight: Bool = true, subs: SubtitleMode = .zh) -> [Item] {
        func item(_ x: URL, _ label: String, _ version: String) -> Item {
            let base = x.deletingPathExtension()
            let srt: URL?, text: [TextTrack]
            switch subs {
            case .zh: srt = base.appendingPathExtension("srt"); text = []
            case .both: srt = base.appendingPathExtension("both.srt"); text = []
            case .tracks:
                srt = nil
                text = [TextTrack(srt: base.appendingPathExtension("ja.srt").path, track: 2, name: "日语",
                                  font: "Hiragino Sans", style: "W6", size: 0.045, y: 0.07),
                        TextTrack(srt: base.appendingPathExtension("zh.srt").path, track: 3, name: "中文",
                                  font: "PingFang SC", style: "Semibold", size: 0.07, y: 0.155)]
            }
            return Item(name: "\(title) · \(label)", fcpxml: x, srt: srt, textTracks: text,
                        markers: base.appendingPathExtension("markers.json"), version: version)
        }
        return (full ? [item(r.fcpxml, "完整", "full")] : []) + (tight ? [item(r.tightFCPXML, "紧缩", "tight")] : [])
    }

    static let modules = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting/Modules"
    static let lib = "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fusionscript.so"

    public static var installed: Bool { FileManager.default.fileExists(atPath: lib) }

    /// Text+ 模板的本机缓存（达芬奇导出的媒体夹，里面有本机缓存路径，不进仓库）
    public static func templateCache(_ lib: Library) -> URL { lib.root.appendingPathComponent("resolve/ClipKit Text+.drb") }

    /// 把 `items` 送进达芬奇当前打开的项目；媒体池里放进 `folder` 文件夹。
    public static func send(_ items: [Item], fps: Int, folder: String, template: URL? = nil, onLine: (@Sendable (String) -> Void)? = nil) throws -> Report {
        try run(prologue + helpers + sendBody, Plan(fps: fps, folder: folder, template: template?.path, timelines: items), onLine: onLine)
    }

    // MARK: 送过之后改了字幕：只刷新时间线上的字幕

    /// 送进达芬奇的记录（`export/resolve/sent.json`），刷新字幕时默认找这几条
    public struct Sent: Codable, Sendable {
        public let project: String
        public let timeline: String
        public let version: String
        public let subs: SubtitleMode
        public let date: Date
    }

    static func sentFile(_ exportDir: URL) -> URL { exportDir.appendingPathComponent("resolve/sent.json") }

    /// 送完记一笔：同一项目里同名的旧记录换掉，最新的在前
    public static func recordSent(_ rep: Report, items: [Item], subs: SubtitleMode, exportDir: URL) {
        var all = loadSent(exportDir)
        let new = zip(rep.timelines, items).map { Sent(project: rep.project, timeline: $0.name, version: $1.version, subs: subs, date: Date()) }
        all.removeAll { old in new.contains { $0.project == old.project && $0.timeline == old.timeline } }
        all.insert(contentsOf: new, at: 0)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]; enc.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: sentFile(exportDir).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? enc.encode(Array(all.prefix(40))).write(to: sentFile(exportDir), options: .atomic)
    }

    public static func loadSent(_ exportDir: URL) -> [Sent] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Sent].self, from: Data(contentsOf: sentFile(exportDir)))) ?? []
    }

    public struct RefreshTarget: Codable, Sendable {
        public let timeline: String
        /// nil = 看时间线上现有的字幕猜
        public let mode: SubtitleMode?
        public let srt: String
        public let bothSRT: String
        public let textTracks: [TextTrack]
        /// 按现在的割点，V1 上每个片段的起止（秒）
        public let expect: [[Double]]
    }

    public struct RefreshReport: Codable, Sendable {
        public struct Line: Codable, Sendable {
            public let name: String
            public let mode: String
            /// V1 和现在的割点对得上（对不上又没 force 就跳过）
            public let v1Match: Bool
            public let v1Diff: Int
            public let skipped: Bool
            /// 原样留着 / 只改了字 / 新加 / 删掉
            public let kept: Int
            public let updated: Int
            public let added: Int
            public let removed: Int
            public let subtitles: Int
            public let subtitlesWanted: Int
        }
        public let project: String
        public let timelines: [Line]
    }

    /// 要刷新的那一版（full / tight）：重新生成 SRT 后，拿它们和 V1 的期望位置
    public static func refreshTarget(_ r: ResolveExport.Result, cut: Cut, stream: StreamData, version: String,
                                     timeline: String, mode: SubtitleMode?) -> RefreshTarget {
        let tight = version == "tight"
        let x = tight ? r.tightFCPXML : r.fcpxml
        let base = x.deletingPathExtension()
        let manifest = MediaManifest.load(from: stream.dir)
        let fps = manifest.files.first?.fps ?? 60
        let clips = Timeline.clips(cut: cut, transcript: Speech.transcript(cut: cut, stream: stream), tighten: tight, fps: fps)
        // 素材由几个文件拼成时，V1 上一个片段是几段（和 FCPXML 里一样拆）
        let spans: [[Double]] = clips.flatMap { c -> [[Double]] in
            guard let parts = manifest.pieces(c.srcStart, c.srcEnd, fps: fps) else { return [[c.offset, c.offset + c.duration]] }
            return parts.map { [c.offset + $0.start - c.srcStart, c.offset + $0.end - c.srcStart] }
        }
        let text = items(r, title: "", full: !tight, tight: tight, subs: .tracks).first?.textTracks ?? []
        return RefreshTarget(timeline: timeline, mode: mode, srt: base.appendingPathExtension("srt").path,
                             bothSRT: base.appendingPathExtension("both.srt").path, textTracks: text,
                             expect: spans)
    }

    /// 要刷新哪几条：给了 `timeline` 就是它（版本按名字里有没有「紧缩」猜，或用 `version`）；
    /// 没给就找这场送进**当前项目**的记录里还在的、每个版本最新的一条。会重新生成导出文件。
    public static func refreshTargets(cut: Cut, stream: StreamData, timeline: String?, version: String?,
                                      mode: SubtitleMode?) throws -> [RefreshTarget] {
        let r = try ResolveExport.write(cut: cut, stream: stream)
        let dir = r.fcpxml.deletingLastPathComponent()
        if let timeline {
            let v = version ?? (timeline.contains("紧缩") ? "tight" : "full")
            return [refreshTarget(r, cut: cut, stream: stream, version: v, timeline: timeline, mode: mode)]
        }
        let st = try status()
        let names = Set(st.timelines.map(\.name))
        var seen = Set<String>(), out: [RefreshTarget] = []
        for s in loadSent(dir) where s.project == st.project && names.contains(s.timeline) && !seen.contains(s.version) {
            if let version, s.version != version { continue }
            seen.insert(s.version)
            out.append(refreshTarget(r, cut: cut, stream: stream, version: s.version, timeline: s.timeline, mode: mode ?? s.subs))
        }
        guard !out.isEmpty else {
            throw Failure.failed("没找到这场送进当前项目「\(st.project)」、现在还在的时间线（ClipKit 送的才有记录）。用 --timeline 指定，或先送一次")
        }
        return out
    }

    /// 在已经送进去的时间线上换字幕：Text+ 两轨按句子比对——起止没变的只改字（保留你调过的样式），
    /// 没了的删掉，新的照着同轨已有片段的样式加上；字幕轨整条换掉。V1 和现在的割点对不上就跳过（`force` 硬来）。
    public static func refresh(_ targets: [RefreshTarget], fps: Int, folder: String, template: URL?, force: Bool,
                               onLine: (@Sendable (String) -> Void)? = nil) throws -> RefreshReport {
        struct P: Codable { let fps: Int; let folder: String; let template: String?; let force: Bool; let targets: [RefreshTarget] }
        return try run(prologue + helpers + refreshBody, P(fps: fps, folder: folder, template: template?.path, force: force, targets: targets), onLine: onLine)
    }

    // MARK: 给 agent 看的：状态、某一刻的画面

    public struct Status: Codable, Sendable {
        public struct Timeline: Codable, Sendable {
            public let name: String
            public let minutes: Double
            /// 每条视频轨上的片段数（V1、V2…）
            public let video: [Int]
            public let videoNames: [String]
            /// 每条字幕轨上的字幕条数
            public let subtitles: [Int]
            public let markers: Int
            public let current: Bool
        }
        public let project: String
        public let page: String
        public let timelines: [Timeline]
        /// 媒体池里有没有 Text+（Fusion 标题）模板
        public let templateInPool: Bool
        public var templateCached: Bool?
    }

    /// 达芬奇当前项目里有什么
    public static func status(template: URL? = nil) throws -> Status {
        struct P: Codable { let x: Int }
        var st: Status = try run(prologue + statusBody, P(x: 0))
        if let template { st.templateCached = FileManager.default.fileExists(atPath: template.path) }
        return st
    }

    public struct Still: Codable, Sendable {
        public struct Layer: Codable, Sendable {
            /// "V2"、"ST1" 这样
            public let track: String
            public let trackName: String
            public let clip: String
            /// Text+ 的文字 / 字幕的文字
            public let text: String?
            /// 片段在时间线上的起止（秒，从时间线开头算）
            public let start: Double
            public let end: Double
        }
        public let timeline: String
        public let timecode: String
        /// 从时间线开头算的秒数
        public let at: Double
        public let path: String?
        /// 播放头下面每条轨上的东西（V1 视频、V2/V3 文字、字幕轨）
        public let layers: [Layer]
        public init(timeline: String, timecode: String, at: Double, path: String?, layers: [Layer]) {
            self.timeline = timeline; self.timecode = timecode; self.at = at; self.path = path; self.layers = layers
        }
    }

    /// 切到 `timeline`（名字或名字里的一段；nil = 当前），播放头放到 `at` 秒，把这一帧存成 PNG（`out` 为 nil 就不存），
    /// 并列出播放头下面每条轨上的片段和文字
    public static func still(timeline: String?, at: Double?, out: URL?) throws -> Still {
        struct P: Codable { let timeline: String?; let at: Double?; let out: String? }
        return try run(prologue + stillBody, P(timeline: timeline, at: at, out: out?.path))
    }

    /// 跑一段 Python（`prologue` + 正文），计划用 JSON 传进去，结果是一行 `REPORT <json>`
    static func run<P: Encodable, R: Decodable>(_ source: String, _ plan: P, onLine: (@Sendable (String) -> Void)? = nil) throws -> R {
        guard installed else { throw Failure.notReachable("没找到达芬奇") }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("clipkit-resolve-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let script = tmp.appendingPathComponent("run.py"), planURL = tmp.appendingPathComponent("plan.json")
        try source.write(to: script, atomically: true, encoding: .utf8)
        try JSONEncoder().encode(plan).write(to: planURL)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", script.path, planURL.path]
        var env = ProcessInfo.processInfo.environment
        env["RESOLVE_SCRIPT_API"] = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting"
        env["RESOLVE_SCRIPT_LIB"] = lib
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        var report: R?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("REPORT ") {
                do { report = try JSONDecoder().decode(R.self, from: Data(line.dropFirst(7).utf8)) }
                catch { throw Failure.failed("看不懂脚本的输出：\(error)") }
            }
            else if line.hasPrefix("UNREACHABLE ") { throw Failure.notReachable(String(line.dropFirst(12))) }
            else if line.hasPrefix("NOTEMPLATE") { throw Failure.noTemplate }
            else if line.hasPrefix("ERROR ") { throw Failure.failed(String(line.dropFirst(6))) }
            else { onLine?(String(line)) }
        }
        // 有 REPORT 就算成功（退出码可能是脚本库退出时的段错误，和结果无关）
        guard let report else {
            throw Failure.failed(errText.split(separator: "\n").suffix(3).joined(separator: " ").nilIfBlank ?? "python3 退出码 \(p.terminationStatus)")
        }
        return report
    }

    /// 连上达芬奇、读计划；之后的正文能用 plan / resolve / pm / project / mp / root
    static let prologue = #"""
import sys, os, json, time, re, shutil
sys.path.append("/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting/Modules")
try:
    import DaVinciResolveScript as dvr
except Exception as e:
    print("UNREACHABLE 载入达芬奇脚本模块失败 " + str(e)); sys.stdout.flush(); os._exit(0)

plan = json.load(open(sys.argv[1], encoding="utf-8"))
resolve = None
for _ in range(5):
    resolve = dvr.scriptapp("Resolve")
    if resolve: break
    time.sleep(1)
if not resolve:
    print("UNREACHABLE 达芬奇没开，或没打开外部脚本"); sys.stdout.flush(); os._exit(0)
pm = resolve.GetProjectManager()
project = pm.GetCurrentProject()
if not project:
    print("ERROR 达芬奇里没有打开的项目"); sys.stdout.flush(); os._exit(0)
mp = project.GetMediaPool()
root = mp.GetRootFolder()

def walk(f):
    for c in f.GetClipList() or []: yield f, c
    for s in f.GetSubFolderList() or []: yield from walk(s)

def is_title(c):
    t = c.GetClipProperty("Type") or ""
    return "Fusion" in t and ("Title" in t or "标题" in t)

def done(obj):
    print("REPORT " + json.dumps(obj, ensure_ascii=False), flush=True)
    # 达芬奇的脚本库在解释器退出清理时偶尔段错误（退出码 139）：直接结束，不走清理
    os._exit(0)

"""#

    /// 送和刷新共用：媒体池文件夹、Text+ 模板、SRT 读帧、往轨上放字
    static let helpers = #"""
fps = plan["fps"]
folder = next((f for f in (root.GetSubFolderList() or []) if f.GetName() == plan["folder"]), None) or mp.AddSubFolder(root, plan["folder"]) or root
mp.SetCurrentFolder(folder)

COLORS = {"block": "Blue", "note": "Yellow", "gap": "Sand", "cut": "Red"}
existing = {project.GetTimelineByIndex(i).GetName() for i in range(1, project.GetTimelineCount() + 1)}

stamp = time.strftime("%m%d-%H%M%S")

def timeline_ids():
    return {project.GetTimelineByIndex(i).GetUniqueId() for i in range(1, project.GetTimelineCount() + 1)}

def import_once(path):
    # 导入的返回值不可靠：有时返回的是当前打开的那条旧时间线。按导入前后多出来的那条认
    before = timeline_ids()
    mp.ImportTimelineFromFile(path)
    for i in range(1, project.GetTimelineCount() + 1):
        t = project.GetTimelineByIndex(i)
        if t.GetUniqueId() not in before: return t
    return None

def import_timeline(path):
    # FCPXML 里的项目名和已有时间线重名时达芬奇会拒绝导入，而且同一次连接里失败过一次，后面的导入也会失败
    # （还会返回上一条时间线）。所以一开始就导入一份项目名带时间戳的副本，导入后再改名
    text = open(path, encoding="utf-8").read()
    text = re.sub(r'(<project name=")([^"]*)', lambda m: m.group(1) + m.group(2) + " " + stamp, text, count=1)
    alt = os.path.join(os.path.dirname(path), "resolve", os.path.basename(path).replace(".fcpxml", f" {stamp}.fcpxml"))
    os.makedirs(os.path.dirname(alt), exist_ok=True)
    open(alt, "w", encoding="utf-8").write(text)
    return import_once(alt)

def set_name(tl, name):
    # 时间线名里不能有冒号；重名就加 2、3…
    name = name.replace(":", "：")
    for n in range(1, 100):
        cand = name if n == 1 else f"{name} {n}"
        if cand in existing: continue
        if tl.SetName(cand): existing.add(cand); return cand
    return tl.GetName()

def find_template():
    # 媒体池里随便哪儿的 Fusion 标题都行，优先「ClipKit 模板」文件夹里的
    found = [(f, c) for f, c in walk(root) if is_title(c)]
    found.sort(key=lambda fc: fc[0].GetName() != "ClipKit 模板")
    return found[0] if found else (None, None)

template = None
def get_template():
    global template
    if template: return template
    f, c = find_template()
    cache = plan.get("template")
    if not c and cache and os.path.exists(cache):
        mp.ImportFolderFromFile(cache)
        f, c = find_template()
    if not c:
        print("NOTEMPLATE", flush=True); os._exit(0)
    # 导出的是整个文件夹：只有模板一个的文件夹才存
    if cache and not os.path.exists(cache) and len(f.GetClipList() or []) == 1 and f.GetName() != root.GetName():
        os.makedirs(os.path.dirname(cache), exist_ok=True)
        # Export 导出的其实是当前文件夹：先切过去，存完检查里面确实是这个文件夹
        mp.SetCurrentFolder(f)
        f.Export(cache)
        try:
            import zipfile
            # zip 里的中文名是按 cp437 存的
            want = {f.GetName(), f.GetName().encode("utf-8").decode("cp437", "replace")}
            if not any(w in n for n in zipfile.ZipFile(cache).namelist() for w in want): os.remove(cache)
        except Exception:
            try: os.remove(cache)
            except OSError: pass
    mp.SetCurrentFolder(folder)
    template = c
    return c

def srt_frames(path, tfps):
    out = []
    for b in open(path, encoding="utf-8").read().replace("\r", "").strip().split("\n\n"):
        l = b.split("\n")
        if len(l) < 3 or "-->" not in l[1]: continue
        m = re.findall(r"(\d+):(\d+):(\d+),(\d+)", l[1])
        sec = lambda h, mi, se, ms: int(h) * 3600 + int(mi) * 60 + int(se) + int(ms) / 1000
        a, z = round(sec(*m[0]) * tfps), round(sec(*m[1]) * tfps)
        if z > a: out.append((a, z, "\n".join(l[2:])))
    return out

TAG = "ClipKit 字幕"

def alive(it):
    """达芬奇放失败时返回的对象上，方法全是 None（调用就是 'NoneType' object is not callable）"""
    try:
        return it is not None and callable(getattr(it, "GetUniqueId", None)) and bool(it.GetUniqueId())
    except Exception:
        return False

def text_tool(it):
    try:
        if not alive(it): return None
        comp = it.GetFusionCompByIndex(1) if it.GetFusionCompCount() else None
        return comp.FindToolByID("TextPlus") if comp else None
    except Exception:
        return None

def make_current(tl):
    """AppendToTimeline 放到的是达芬奇「当前」时间线：送的过程中用户点了别的时间线，就会放错地方。每批放之前都切回来"""
    want = tl.GetUniqueId()
    for _ in range(5):
        cur = project.GetCurrentTimeline()
        if cur and cur.GetUniqueId() == want: return True
        project.SetCurrentTimeline(tl); time.sleep(0.1)
    return False

CHUNK = 40   # 一批多少句：用户中途切时间线，最多影响这一批（核对后删掉重放）

def add_text(tl, start, tt, cues, style=None):
    """把 cues 放到 tt["track"]；style = 去掉了文字和时长的 .setting（照着它的样式），None 用默认字体。返回放对了几句"""
    if not cues: return 0
    tpl = get_template()
    make_current(tl)
    while tl.GetTrackCount("video") < tt["track"]: tl.AddTrack("video")
    if not tl.GetTrackName("video", tt["track"]) or tl.GetTrackName("video", tt["track"]).startswith("视频"):
        tl.SetTrackName("video", tt["track"], tt["name"])
    placed, todo, warned = 0, list(cues), False
    tid = tl.GetUniqueId()
    for attempt in range(4):   # 没放上的（被切走、被拒）再放，每轮多等一会儿
        if attempt: time.sleep(0.5 * attempt)
        failed = []
        for k in range(0, len(todo), CHUNK):
            part = todo[k:k + CHUNK]
            if not make_current(tl):
                failed += part; continue
            # endFrame 按开区间算：片段时长 = endFrame - startFrame
            infos = [{"mediaPoolItem": tpl, "startFrame": 0, "endFrame": z - a, "trackIndex": tt["track"],
                      "recordFrame": start + a, "mediaType": 1} for a, z, _ in part]
            got = mp.AppendToTimeline(infos) or []
            cur = project.GetCurrentTimeline()
            # 放之前、放之后当前时间线都是它，就是放在它上面了；中途被切过才去读轨道核对（整条轨读一遍要好几百毫秒）
            mine = None if cur and cur.GetUniqueId() == tid else \
                {x.GetUniqueId() for x in (tl.GetItemListInTrack("video", tt["track"]) or []) if alive(x)}
            stray = []
            for n, (a, z, text) in enumerate(part):
                it = got[n] if n < len(got) else None
                ok = alive(it) and (mine is None or it.GetUniqueId() in mine) and it.GetStart() == start + a and it.GetEnd() == start + z \
                    and it.GetTrackTypeAndIndex() == ["video", tt["track"]]
                tool = text_tool(it) if ok else None
                if not tool:
                    if alive(it) and mine is not None and it.GetUniqueId() not in mine: stray.append(it)
                    failed.append((a, z, text)); continue
                try:
                    # 打个记号：刷新字幕时只动 ClipKit 放的片段
                    names = it.GetFusionCompNameList() or []
                    if names and TAG not in names: it.RenameFusionCompByName(names[0], TAG)
                    if style:
                        tool.LoadSettings(style)
                    else:
                        tool.SetInput("Font", tt["font"]); tool.SetInput("Style", tt["style"])
                        tool.SetInput("Size", tt["size"]); tool.SetInput("Center", {1: 0.5, 2: tt["y"], 3: 0})
                    tool.SetInput("StyledText", text)
                    placed += 1
                except Exception:
                    failed.append((a, z, text))
            if stray:
                # 放到了用户中途点开的那条时间线上：删掉（不波纹），这几句下一轮重放
                if cur and cur.GetUniqueId() != tid: cur.DeleteClips(stray, False)
                if not warned:
                    print("WARN 送的过程中达芬奇切到了别的时间线，放错的已删掉重放；送完之前别点别的时间线", flush=True); warned = True
        todo = failed
        if not todo: break
    make_current(tl)
    return placed

def place_text(tl, start, tfps, tt):
    cues = srt_frames(tt["srt"], tfps)
    return add_text(tl, start, tt, cues), len(cues)

def put_subtitles(tl, srt, name):
    """字幕轨 1 是空的时候把 srt 放上去；返回 (放上去的条数, 应有条数)"""
    wanted = open(srt, encoding="utf-8").read().count("-->")
    subs = 0
    # 每次导入一份新的副本：媒体池里已有的字幕再往时间线上加，达芬奇会把它接在视频末尾而不是从头开始
    # （也别给 AppendToTimeline 传 recordFrame 之类的字典：字幕这样加会让达芬奇崩溃）
    copy = os.path.join(os.path.dirname(srt), "resolve", os.path.basename(srt).replace(".srt", f" {stamp}.srt"))
    os.makedirs(os.path.dirname(copy), exist_ok=True)
    shutil.copyfile(srt, copy)
    got = mp.ImportMedia([copy]) or []
    if got:
        if tl.GetTrackCount("subtitle") == 0: tl.AddTrack("subtitle")
        if not (tl.GetItemListInTrack("subtitle", 1) or []) and make_current(tl):
            mp.AppendToTimeline(got[:1])
        items = tl.GetItemListInTrack("subtitle", 1) or []
        subs = len(items)
        video = tl.GetItemListInTrack("video", 1) or []
        if items and video and items[0].GetStart() >= video[-1].GetEnd():
            print(f"WARN {name}：字幕被接到了视频后面", flush=True)
    print(f"{name}：字幕 {subs}/{wanted} 条", flush=True)
    if subs < wanted:
        print(f"WARN {name}：字幕没放上去（达芬奇偶尔会拒绝往时间线上加字幕，重启达芬奇后再送一次就好）", flush=True)
    return subs, wanted

"""#

    static let sendBody = #"""
lines = []
for item in plan["timelines"]:
    tl = import_timeline(item["fcpxml"])
    if not tl:
        print("ERROR 导入时间线失败：" + os.path.basename(item["fcpxml"])); sys.stdout.flush(); os._exit(0)
    name = set_name(tl, item["name"])
    project.SetCurrentTimeline(tl)
    start = tl.GetStartFrame()
    tfps = float(tl.GetSetting("timelineFrameRate") or fps)

    marks = json.load(open(item["markers"], encoding="utf-8"))
    added = 0
    for m in marks:
        f = int(round(m["time"] * tfps))
        dur = max(1, int(round(m["duration"] * tfps)))
        for k in range(30):  # 同一帧已有标记就往后挪一帧
            if tl.AddMarker(f + k, COLORS.get(m["kind"], "Blue"), m["name"], "", dur, ""):
                added += 1; break
    print(f"{name}：标记 {added}/{len(marks)}", flush=True)

    subs = 0
    wanted = 0
    if item.get("srt"):
        subs, wanted = put_subtitles(tl, item["srt"], name)

    for tt in item.get("textTracks") or []:
        placed, n = place_text(tl, start, tfps, tt)
        subs += placed; wanted += n
        print(f"{name}：{tt['name']} V{tt['track']} {placed}/{n} 句", flush=True)

    v = tl.GetItemListInTrack("video", 1) or []
    lines.append({"name": name, "clips": len(v), "minutes": (tl.GetEndFrame() - start) / tfps / 60,
                  "markers": len(tl.GetMarkers() or {}), "markersWanted": len(marks), "subtitles": subs, "subtitlesWanted": wanted})

pm.SaveProject()
done({"project": project.GetName(), "timelines": lines})
"""#

    static let statusBody = #"""
cur = project.GetCurrentTimeline()
cur_id = cur.GetUniqueId() if cur else None
tls = []
for i in range(1, project.GetTimelineCount() + 1):
    tl = project.GetTimelineByIndex(i)
    tfps = float(tl.GetSetting("timelineFrameRate") or 60)
    nv, ns = tl.GetTrackCount("video"), tl.GetTrackCount("subtitle")
    tls.append({"name": tl.GetName(), "minutes": (tl.GetEndFrame() - tl.GetStartFrame()) / tfps / 60,
                "video": [len(tl.GetItemListInTrack("video", k) or []) for k in range(1, nv + 1)],
                "videoNames": [tl.GetTrackName("video", k) or "" for k in range(1, nv + 1)],
                "subtitles": [len(tl.GetItemListInTrack("subtitle", k) or []) for k in range(1, ns + 1)],
                "markers": len(tl.GetMarkers() or {}), "current": tl.GetUniqueId() == cur_id})
done({"project": project.GetName(), "page": resolve.GetCurrentPage() or "", "timelines": tls,
      "templateInPool": any(is_title(c) for _, c in walk(root))})
"""#

    static let stillBody = #"""
tl = None
want = plan.get("timeline")
all_tl = [project.GetTimelineByIndex(i) for i in range(1, project.GetTimelineCount() + 1)]
if want:
    exact = [t for t in all_tl if t.GetName() == want]
    part = [t for t in all_tl if want in t.GetName()]
    hits = exact or part
    if len(hits) != 1:
        print("ERROR " + (f"没有名字里带「{want}」的时间线" if not hits else f"「{want}」对上了 {len(hits)} 条时间线：" + "、".join(t.GetName() for t in hits)), flush=True); os._exit(0)
    tl = hits[0]
    project.SetCurrentTimeline(tl)
else:
    tl = project.GetCurrentTimeline()
if not tl:
    print("ERROR 没有打开的时间线", flush=True); os._exit(0)
tfps = float(tl.GetSetting("timelineFrameRate") or 60)
start = tl.GetStartFrame()
ifps = int(round(tfps))
def tc(f):
    return "%02d:%02d:%02d:%02d" % (f // ifps // 3600, f // ifps // 60 % 60, f // ifps % 60, f % ifps)
if plan.get("at") is not None:
    tl.SetCurrentTimecode(tc(start + int(round(plan["at"] * tfps))))
code = tl.GetCurrentTimecode()
h, m, s, f = [int(x) for x in re.split(r"[:;]", code)]
frame = ((h * 60 + m) * 60 + s) * ifps + f
path = None
if plan.get("out"):
    os.makedirs(os.path.dirname(plan["out"]), exist_ok=True)
    if project.ExportCurrentFrameAsStill(plan["out"]): path = plan["out"]
layers = []
for kind, prefix in (("video", "V"), ("subtitle", "ST")):
    for k in range(1, tl.GetTrackCount(kind) + 1):
        for it in tl.GetItemListInTrack(kind, k) or []:
            if it.GetStart() <= frame < it.GetEnd():
                text = None
                if kind == "subtitle":
                    text = it.GetName()
                elif it.GetFusionCompCount():
                    tool = it.GetFusionCompByIndex(1).FindToolByID("TextPlus")
                    if tool: text = tool.GetInput("StyledText")
                layers.append({"track": f"{prefix}{k}", "trackName": tl.GetTrackName(kind, k) or "", "clip": it.GetName(), "text": text,
                               "start": (it.GetStart() - start) / tfps, "end": (it.GetEnd() - start) / tfps})
done({"timeline": tl.GetName(), "timecode": code, "at": (frame - start) / tfps, "path": path, "layers": layers})
"""#

    static let refreshBody = #"""
import tempfile
tmpdir = tempfile.mkdtemp(prefix="clipkit-style-")
# .setting 里去掉文字和时长，只留样式
STRIP = re.compile(r'\s*(GlobalIn|GlobalOut|StyledText)\s*=\s*Input\s*\{\s*Value\s*=\s*("(?:[^"\\]|\\.)*"|[^,}]*)\s*,?\s*\}\s*,?')

def style_of(it, n):
    tool = text_tool(it)
    if not tool: return None
    path = os.path.join(tmpdir, f"style{n}.setting")
    if not tool.SaveSettings(path): return None
    text = STRIP.sub("", open(path, encoding="utf-8").read())
    open(path, "w", encoding="utf-8").write(text)
    return path

def ours(tl, k):
    """V<k> 上 ClipKit 放的 Text+；老时间线没有记号时，轨道名是 日语 / 中文 的整条都算"""
    items = [it for it in tl.GetItemListInTrack("video", k) or [] if text_tool(it)]
    tagged = [it for it in items if TAG in (it.GetFusionCompNameList() or [])]
    if tagged: return tagged
    return items if (tl.GetTrackName("video", k) or "") in ("日语", "中文") else []

def refresh_text(tl, start, tfps, tt, n):
    cues = srt_frames(tt["srt"], tfps)
    k = tt["track"]
    items = ours(tl, k) if tl.GetTrackCount("video") >= k else []
    idx = {}
    for it in items:
        idx.setdefault((it.GetStart() - start, it.GetEnd() - start), []).append(it)
    kept = updated = 0
    missing = []
    ref = None
    for a, z, text in cues:
        lst = idx.get((a, z))
        if lst:
            it = lst.pop(0)
            tool = text_tool(it)
            if tool.GetInput("StyledText") != text:
                tool.SetInput("StyledText", text); updated += 1
            else:
                kept += 1
            ref = ref or it
        else:
            missing.append((a, z, text))
    leftover = [it for l in idx.values() for it in l]
    ref = ref or (leftover[0] if leftover else None)
    style = style_of(ref, n) if ref else None
    if leftover: tl.DeleteClips(leftover, False)
    added = add_text(tl, start, tt, missing, style)
    return {"kept": kept, "updated": updated, "added": added, "removed": len(leftover), "want": len(cues),
            "ok": kept + updated + added}

def detect(tl):
    for k in range(2, tl.GetTrackCount("video") + 1):
        if ours(tl, k): return "tracks"
    subs = tl.GetItemListInTrack("subtitle", 1) if tl.GetTrackCount("subtitle") else []
    if subs:
        both = sum(1 for it in subs[:20] if "\n" in (it.GetName() or "") or "\u2028" in (it.GetName() or ""))
        return "both" if both * 2 > min(20, len(subs)) else "zh"
    return None

all_tl = [project.GetTimelineByIndex(i) for i in range(1, project.GetTimelineCount() + 1)]
lines = []
for n, t in enumerate(plan["targets"]):
    hits = [x for x in all_tl if x.GetName() == t["timeline"]]
    if not hits:
        print(f"ERROR 当前项目「{project.GetName()}」里没有时间线「{t['timeline']}」", flush=True); os._exit(0)
    tl = hits[0]
    project.SetCurrentTimeline(tl)
    start = tl.GetStartFrame()
    tfps = float(tl.GetSetting("timelineFrameRate") or fps)
    name = tl.GetName()
    v1 = sorted((it.GetStart() - start, it.GetEnd() - start) for it in tl.GetItemListInTrack("video", 1) or [])
    exp = [(int(round(a * tfps)), int(round(b * tfps))) for a, b in t["expect"]]
    diff = len(set(v1) ^ set(exp))
    match = diff == 0
    mode = t.get("mode") or detect(tl)
    line = {"name": name, "mode": mode or "", "v1Match": match, "v1Diff": diff, "skipped": False,
            "kept": 0, "updated": 0, "added": 0, "removed": 0, "subtitles": 0, "subtitlesWanted": 0}
    if not mode:
        print(f"ERROR 看不出「{name}」用的是哪种字幕（没有字幕轨也没有 ClipKit 放的 Text+），加 --subs 指定", flush=True); os._exit(0)
    if not match and not plan["force"]:
        print(f"WARN {name}：V1 和现在的割点对不上（{diff} 处不同），跳过。割点改过就重新送一次；确定只换字幕就加 --force", flush=True)
        line["skipped"] = True; lines.append(line); continue
    if mode == "tracks":
        for tt in t["textTracks"]:
            r = refresh_text(tl, start, tfps, tt, n * 10 + tt["track"])
            for key in ("kept", "updated", "added", "removed"): line[key] += r[key]
            line["subtitles"] += r["ok"]; line["subtitlesWanted"] += r["want"]
            print(f"{name}：{tt['name']} V{tt['track']} 原样 {r['kept']} · 改字 {r['updated']} · 新加 {r['added']} · 删掉 {r['removed']}（共 {r['ok']}/{r['want']} 句）", flush=True)
    else:
        old = tl.GetItemListInTrack("subtitle", 1) if tl.GetTrackCount("subtitle") else []
        if old: tl.DeleteClips(old, False)
        line["removed"] = len(old or [])
        srt = t["bothSRT"] if mode == "both" else t["srt"]
        got, want = put_subtitles(tl, srt, name)
        line["added"] = got; line["subtitles"] = got; line["subtitlesWanted"] = want
    lines.append(line)

pm.SaveProject()
done({"project": project.GetName(), "timelines": lines})
"""#
}

private extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
