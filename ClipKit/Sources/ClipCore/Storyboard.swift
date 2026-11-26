import Foundation

/// YouTube 故事板（进度条悬停时的那种缩略图）：几秒一帧，若干帧拼成一张大图。
/// 不需要 cookie、流量很小（6 小时的 sb1 约 5 MB），用来给各个页面提供画面预览。
///
/// 等级：sb1 = 160×90、5×5 一张（胶片条）；sb0 = 320×180、3×3 一张（大预览，按需拉）。
public struct Storyboard: Sendable, Equatable {
    public struct Sheet: Sendable, Equatable { public let url: String; public let duration: Seconds }

    public let level: String          // "sb0" / "sb1" / "sb2"
    public let frameWidth: Int
    public let frameHeight: Int
    public let rows: Int
    public let columns: Int
    /// 每帧间隔（秒）
    public let interval: Seconds
    public let sheets: [Sheet]

    public var framesPerSheet: Int { rows * columns }

    /// 从 src.info.json 读出可用的故事板等级
    public static func available(in streamDir: URL) -> [Storyboard] {
        guard let data = try? Data(contentsOf: streamDir.appendingPathComponent("src/src.info.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let formats = obj["formats"] as? [[String: Any]] else { return [] }
        return formats.compactMap { f in
            guard let id = f["format_id"] as? String, id.hasPrefix("sb"),
                  let w = f["width"] as? Int, let h = f["height"] as? Int,
                  let rows = f["rows"] as? Int, let cols = f["columns"] as? Int,
                  let fps = f["fps"] as? Double, fps > 0,
                  let frags = f["fragments"] as? [[String: Any]], frags.count > 1 else { return nil }
            let sheets = frags.compactMap { fr -> Sheet? in
                guard let u = fr["url"] as? String else { return nil }
                return Sheet(url: u, duration: (fr["duration"] as? Double) ?? Double(rows * cols) / fps)
            }
            return Storyboard(level: id, frameWidth: w, frameHeight: h, rows: rows, columns: cols, interval: 1 / fps, sheets: sheets)
        }.sorted { $0.frameWidth < $1.frameWidth }
    }

    public static func level(_ name: String, in streamDir: URL) -> Storyboard? {
        available(in: streamDir).first { $0.level == name }
    }

    /// 某时刻所在的帧：第几张图、图里的第几格（行、列）
    public func locate(_ t: Seconds) -> (sheet: Int, row: Int, column: Int)? {
        guard !sheets.isEmpty else { return nil }
        let index = max(0, Int(t / interval))
        let sheet = min(sheets.count - 1, index / framesPerSheet)
        let cell = index - sheet * framesPerSheet
        guard cell < framesPerSheet else { return (sheets.count - 1, rows - 1, columns - 1) }
        return (sheet, cell / columns, cell % columns)
    }

    /// 某张图在本地缓存里的位置
    public func cacheURL(streamDir: URL, sheet: Int) -> URL {
        streamDir.appendingPathComponent("storyboard/\(level)/M\(sheet).jpg")
    }

    /// 覆盖 [a, b] 的图的序号
    public func sheets(covering a: Seconds, _ b: Seconds) -> ClosedRange<Int>? {
        guard let s = locate(a)?.sheet, let e = locate(b)?.sheet else { return nil }
        return s...max(s, e)
    }

    /// 下载（已缓存的跳过）。返回新下载的张数。
    @discardableResult
    public func fetch(streamDir: URL, sheets which: ClosedRange<Int>? = nil,
                      progress: ((Double) -> Void)? = nil) throws -> Int {
        let range = which ?? 0...(sheets.count - 1)
        let dir = streamDir.appendingPathComponent("storyboard/\(level)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var fetched = 0
        for (k, i) in range.enumerated() where i >= 0 && i < sheets.count {
            let dest = cacheURL(streamDir: streamDir, sheet: i)
            if FileManager.default.fileExists(atPath: dest.path) { continue }
            guard let url = URL(string: sheets[i].url) else { continue }
            let data = try Self.get(url)
            try data.write(to: dest)
            fetched += 1
            progress?(Double(k + 1) / Double(range.count))
        }
        return fetched
    }

    /// 同步 GET（在后台任务里用）
    static func get(_ url: URL) throws -> Data {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<Data, Error> = .failure(ClipError.missing(url.absoluteString))
        URLSession.shared.dataTask(with: url) { data, resp, err in
            if let data, (resp as? HTTPURLResponse)?.statusCode == 200 { result = .success(data) }
            else if let err { result = .failure(err) }
            else { result = .failure(ClipError.missing("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)：\(url.lastPathComponent)")) }
            sem.signal()
        }.resume()
        sem.wait()
        return try result.get()
    }
}
