import Foundation

/// 精简的聊天表：一行一条「秒<TAB>付费(0/1)<TAB>发言人<TAB>文字」。比 yt-dlp 的 live_chat.json 小一个数量级。
public enum ChatTable {
    public static func render(_ msgs: [ChatMessage]) -> String {
        msgs.map { m in
            let text = m.text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
            return String(format: "%.2f", m.time) + "\t\(m.paid ? 1 : 0)\t\(m.author ?? "")\t\(text)"
        }.joined(separator: "\n") + "\n"
    }

    public static func parse(_ s: String) -> [ChatMessage] {
        s.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            let f = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard f.count == 4, let t = Double(f[0]) else { return nil }
            return ChatMessage(time: t, text: String(f[3]), paid: f[1] == "1", author: f[2].isEmpty ? nil : String(f[2]))
        }
    }
}

/// 批量粗筛：只抓文字（元数据、日语自动字幕、聊天回放、热门评论），不碰音视频，抓完就地精简。
public struct Pool: Sendable {
    public let sidecar: Sidecar
    public init(sidecar: Sidecar) { self.sidecar = sidecar }

    var dir: URL { sidecar.library.poolDir }

    /// 频道 / 播放列表 → 最近 `latest` 场的视频 ID（频道主页自动换成 /streams）；单个链接或 ID 原样返回
    public func expand(_ inputs: [String], latest: Int) throws -> [String] {
        var ids: [String] = []
        for raw in inputs {
            if let id = Sidecar.videoID(from: raw) { ids.append(id); continue }
            var url = raw
            if url.range(of: #"/@[^/]+/?$|/channel/[^/]+/?$"#, options: .regularExpression) != nil {
                url = url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/streams"
            }
            let out = LineTail(keep: 10_000)
            let status = try Sidecar.run(sidecar.ytdlp, sidecar.ytdlpBase() + [
                "--flat-playlist", "--playlist-end", "\(latest + 10)", "--print", "%(id)s %(live_status)s", url,
            ]) { out.push($0) }
            // 还没开播的待机室 / 常驻杂谈框（is_upcoming）和正在直播的跳过：没有回放，
            // 聊天是几周的待机室留言，yt-dlp 会一片片爬上几个小时（实测 16 秒一片、230 片只有 5 条）
            let got = out.lines.compactMap { line -> String? in
                let parts = line.split(separator: " ")
                guard let id = parts.first, id.range(of: #"^[\w-]{11}$"#, options: .regularExpression) != nil else { return nil }
                let status = parts.count > 1 ? String(parts[1]) : ""
                return status == "is_upcoming" || status == "is_live" ? nil : String(id)
            }.prefix(latest).map { $0 }
            if status != 0 && got.isEmpty {
                if let f = Sidecar.classify(out.joined, browser: sidecar.browser) { throw f }
                throw Sidecar.Failure.failed(out.joined)
            }
            ids += got
        }
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// 已经在池里或已经侦察过的跳过
    public func pending(_ ids: [String]) -> [String] {
        let lib = sidecar.library, fm = FileManager.default
        return ids.filter { id in
            !fm.fileExists(atPath: dir.appendingPathComponent("\(id)/src/src.info.json").path)
                && !fm.fileExists(atPath: lib.streamsDir.appendingPathComponent("\(id)/src/src.info.json").path)
        }
    }

    /// 一个 yt-dlp 进程抓完全部（逐场：元数据 + 评论 + 日语字幕 + 聊天），每场抓完立刻精简。返回成功的 ID。
    @discardableResult
    public func fetch(_ ids: [String], comments: Int = 1000, handle: JobHandle? = nil,
                      onLine: (@Sendable (String) -> Void)? = nil) throws -> [String] {
        guard sidecar.isInstalled else { throw Sidecar.Failure.notInstalled(sidecar.ytdlp.path) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var done: [String] = []
        for (k, id) in ids.enumerated() {
            if handle?.isCancelled == true { throw JobCancelled() }
            onLine?("[\(k + 1)/\(ids.count)] \(id)")
            let src = dir.appendingPathComponent("\(id)/src")
            try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
            let tail = LineTail()
            var args = sidecar.ytdlpBase() + [
                "--skip-download", "--ignore-no-formats-error", "--write-info-json",
                "--write-auto-subs", "--write-subs", "--sub-langs", "ja,ja-orig,live_chat", "--sub-format", "vtt/json/best",
                "-o", src.appendingPathComponent("src.%(ext)s").path,
            ]
            if comments > 0 {
                args += ["--write-comments", "--extractor-args", "youtube:comment_sort=top;max_comments=\(comments),all,0"]
            }
            let status = try Sidecar.run(sidecar.ytdlp, args + ["https://www.youtube.com/watch?v=\(id)"], handle: handle) { line in
                tail.push(line)
                if line.hasPrefix("ERROR") || line.contains("Extracted") { onLine?("  " + line) }
            }
            if status != 0 && !FileManager.default.fileExists(atPath: src.appendingPathComponent("src.info.json").path) {
                if let f = Sidecar.classify(tail.joined, browser: sidecar.browser) { throw f }   // 登录问题：后面的也会一样失败
                onLine?("  跳过 \(id)：\(tail.joined.split(separator: "\n").last ?? "")")
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(id))
                continue
            }
            // 登录过期时 yt-dlp 不报错：聊天和评论照样抓得到，但播放页拿不到（没有时长、没有字幕）。
            // 这样的数据粗筛不了，后面的也会一样：删掉这场，按登录问题报错
            let info = (try? Data(contentsOf: src.appendingPathComponent("src.info.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if let info, info["duration"] == nil, info["live_status"] == nil {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(id))
                throw Sidecar.classify(tail.joined, browser: sidecar.browser) ?? Sidecar.Failure.botCheck
            }
            let saved = try Self.slim(src)
            onLine?("  精简后 \(ByteCountFormatter.string(fromByteCount: saved.after, countStyle: .file))（原 \(ByteCountFormatter.string(fromByteCount: saved.before, countStyle: .file))）")
            done.append(id)
        }
        return done
    }

    /// 只留粗筛要用的：info 去掉格式表 / 缩略图 / 字幕直链，评论只留文字、赞、楼层、作者；
    /// 聊天转成 chat.tsv；ja-orig 和 ja 一样就删掉。返回前后字节数。
    public static func slim(_ src: URL) throws -> (before: Int64, after: Int64) {
        let fm = FileManager.default
        func size() -> Int64 {
            ((try? fm.contentsOfDirectory(atPath: src.path)) ?? []).reduce(0) {
                $0 + (((try? fm.attributesOfItem(atPath: src.appendingPathComponent($1).path))?[.size] as? Int64) ?? 0)
            }
        }
        let before = size()
        let infoURL = src.appendingPathComponent("src.info.json")
        if let data = try? Data(contentsOf: infoURL), var obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let keep: Set<String> = ["id", "title", "channel", "channel_id", "duration", "upload_date", "webpage_url", "view_count",
                                     "like_count", "comment_count", "heatmap", "description", "chapters", "live_status", "release_timestamp", "comments"]
            obj = obj.filter { keep.contains($0.key) }
            if let cs = obj["comments"] as? [[String: Any]] {
                obj["comments"] = cs.map { c in c.filter { ["text", "like_count", "parent", "author_id", "timestamp"].contains($0.key) } }
            }
            try JSONSerialization.data(withJSONObject: obj).write(to: infoURL, options: .atomic)
        }
        let chatURL = src.appendingPathComponent("src.live_chat.json")
        if let data = try? Data(contentsOf: chatURL) {
            try ChatTable.render(LiveChat.parse(data).sorted { $0.time < $1.time })
                .write(to: src.appendingPathComponent("chat.tsv"), atomically: true, encoding: .utf8)
            try fm.removeItem(at: chatURL)
        }
        let ja = src.appendingPathComponent("src.ja.vtt"), orig = src.appendingPathComponent("src.ja-orig.vtt")
        if fm.fileExists(atPath: ja.path), fm.contentsEqual(atPath: ja.path, andPath: orig.path) { try? fm.removeItem(at: orig) }
        // YouTube 的滚动字幕每行都重复一遍、带逐字时间标签：去重后重写成最简 VTT（读的时候再去重一次也不变）
        for name in (try? fm.contentsOfDirectory(atPath: src.path)) ?? [] where name.hasSuffix(".vtt") {
            let u = src.appendingPathComponent(name)
            guard let text = try? String(contentsOf: u, encoding: .utf8) else { continue }
            let cues = VTT.dedupeRolling(VTT.parse(text))
            try VTT.render(cues).write(to: u, atomically: true, encoding: .utf8)
        }
        return (before, size())
    }
}
