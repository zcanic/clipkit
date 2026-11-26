import Foundation

/// 通过达芬奇的脚本接口（Studio，偏好设置 › 系统 › 常规 › 外部脚本 = 本地）把导出的时间线直接送进当前项目：
/// 导入 FCPXML → 加标记（FCPXML 里的标记达芬奇导入时会丢）→ 加字幕轨导入 SRT。
/// 达芬奇只提供 Python 接口，这里写一个小脚本交给系统的 python3 跑。
public enum ResolveBridge {
    public struct Item: Codable, Sendable {
        public let name: String
        public let fcpxml: String
        public let srt: String?
        public let markers: String
        public init(name: String, fcpxml: URL, srt: URL?, markers: URL) {
            self.name = name; self.fcpxml = fcpxml.path; self.srt = srt?.path; self.markers = markers.path
        }
    }
    struct Plan: Codable { let fps: Int; let folder: String; let timelines: [Item] }

    public struct Report: Codable, Sendable {
        public struct Line: Codable, Sendable {
            public let name: String
            public let clips: Int
            public let minutes: Double
            public let markers: Int
            public let markersWanted: Int
            public let subtitles: Int
        }
        public let project: String
        public let timelines: [Line]
    }

    public enum Failure: Error, CustomStringConvertible {
        case notReachable(String)
        case failed(String)
        public var description: String {
            switch self {
            case .notReachable(let s): return "连不上达芬奇：\(s)。要先打开达芬奇（Studio），并在「偏好设置 › 系统 › 常规 › 外部脚本」选「本地」"
            case .failed(let s): return "送进达芬奇失败：\(s)"
            }
        }
    }

    /// 导出结果 → 要送的时间线（完整 / 紧缩）；字幕用中文 SRT（没翻译的句子是日语）
    public static func items(_ r: ResolveExport.Result, title: String, full: Bool = true, tight: Bool = true) -> [Item] {
        func item(_ x: URL, _ label: String) -> Item {
            let base = x.deletingPathExtension()
            return Item(name: "\(title) · \(label)", fcpxml: x, srt: base.appendingPathExtension("srt"),
                        markers: base.appendingPathExtension("markers.json"))
        }
        return (full ? [item(r.fcpxml, "完整")] : []) + (tight ? [item(r.tightFCPXML, "紧缩")] : [])
    }

    static let modules = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting/Modules"
    static let lib = "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fusionscript.so"

    public static var installed: Bool { FileManager.default.fileExists(atPath: lib) }

    /// 把 `items` 送进达芬奇当前打开的项目；媒体池里放进 `folder` 文件夹。
    public static func send(_ items: [Item], fps: Int, folder: String, onLine: (@Sendable (String) -> Void)? = nil) throws -> Report {
        guard installed else { throw Failure.notReachable("没找到达芬奇") }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("clipkit-resolve-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let script = tmp.appendingPathComponent("send.py"), plan = tmp.appendingPathComponent("plan.json")
        try Self.script.write(to: script, atomically: true, encoding: .utf8)
        try JSONEncoder().encode(Plan(fps: fps, folder: folder, timelines: items)).write(to: plan)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", script.path, plan.path]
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
        var report: Report?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("REPORT ") { report = try? JSONDecoder().decode(Report.self, from: Data(line.dropFirst(7).utf8)) }
            else if line.hasPrefix("UNREACHABLE ") { throw Failure.notReachable(String(line.dropFirst(12))) }
            else if line.hasPrefix("ERROR ") { throw Failure.failed(String(line.dropFirst(6))) }
            else { onLine?(String(line)) }
        }
        // 有 REPORT 就算成功（退出码可能是脚本库退出时的段错误，和结果无关）
        guard let report else {
            throw Failure.failed(errText.split(separator: "\n").suffix(3).joined(separator: " ").nilIfBlank ?? "python3 退出码 \(p.terminationStatus)")
        }
        return report
    }

    static let script = #"""
import sys, os, json, time, re, shutil
sys.path.append("/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting/Modules")
try:
    import DaVinciResolveScript as dvr
except Exception as e:
    print("UNREACHABLE 载入达芬奇脚本模块失败 " + str(e)); sys.stdout.flush(); os._exit(0)

plan = json.load(open(sys.argv[1], encoding="utf-8"))
fps = plan["fps"]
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
folder = next((f for f in (root.GetSubFolderList() or []) if f.GetName() == plan["folder"]), None) or mp.AddSubFolder(root, plan["folder"]) or root
mp.SetCurrentFolder(folder)

COLORS = {"block": "Blue", "note": "Yellow", "gap": "Sand", "cut": "Red"}
existing = {project.GetTimelineByIndex(i).GetName() for i in range(1, project.GetTimelineCount() + 1)}

stamp = time.strftime("%m%d-%H%M%S")

def import_timeline(path):
    tl = mp.ImportTimelineFromFile(path)
    if tl: return tl
    # FCPXML 里的项目名和已有时间线重名时达芬奇会拒绝导入：换个名字的副本再试
    text = open(path, encoding="utf-8").read()
    text = re.sub(r'(<project name=")([^"]*)', lambda m: m.group(1) + m.group(2) + " " + stamp, text, count=1)
    alt = os.path.join(os.path.dirname(path), "resolve", os.path.basename(path).replace(".fcpxml", f" {stamp}.fcpxml"))
    os.makedirs(os.path.dirname(alt), exist_ok=True)
    open(alt, "w", encoding="utf-8").write(text)
    return mp.ImportTimelineFromFile(alt)

def set_name(tl, name):
    # 时间线名里不能有冒号；重名就加 2、3…
    name = name.replace(":", "：")
    for n in range(1, 100):
        cand = name if n == 1 else f"{name} {n}"
        if cand in existing: continue
        if tl.SetName(cand): existing.add(cand); return cand
    return tl.GetName()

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
    if item.get("srt"):
        # 每次导入一份新的副本：媒体池里已有的字幕再往时间线上加，达芬奇会把它接在视频末尾而不是从头开始
        # （也别给 AppendToTimeline 传 recordFrame 之类的字典：字幕这样加会让达芬奇崩溃）
        copy = os.path.join(os.path.dirname(item["srt"]), "resolve", os.path.basename(item["srt"]).replace(".srt", f" {stamp}.srt"))
        os.makedirs(os.path.dirname(copy), exist_ok=True)
        shutil.copyfile(item["srt"], copy)
        got = mp.ImportMedia([copy]) or []
        if got:
            if tl.GetTrackCount("subtitle") == 0: tl.AddTrack("subtitle")
            if not (tl.GetItemListInTrack("subtitle", 1) or []):
                mp.AppendToTimeline(got[:1])
            items = tl.GetItemListInTrack("subtitle", 1) or []
            subs = len(items)
            video = tl.GetItemListInTrack("video", 1) or []
            if items and video and items[0].GetStart() >= video[-1].GetEnd():
                print(f"WARN {name}：字幕被接到了视频后面", flush=True)
        print(f"{name}：字幕 {subs} 条", flush=True)

    v = tl.GetItemListInTrack("video", 1) or []
    lines.append({"name": name, "clips": len(v), "minutes": (tl.GetEndFrame() - start) / tfps / 60,
                  "markers": len(tl.GetMarkers() or {}), "markersWanted": len(marks), "subtitles": subs})

pm.SaveProject()
print("REPORT " + json.dumps({"project": project.GetName(), "timelines": lines}, ensure_ascii=False), flush=True)
# 达芬奇的脚本库在解释器退出清理时偶尔段错误（退出码 139）：直接结束，不走清理
os._exit(0)
"""#
}

private extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
