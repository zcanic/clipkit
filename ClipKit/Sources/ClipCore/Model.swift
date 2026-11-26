import Foundation

/// 整场时间（秒）。全项目统一用「从直播开头算起的秒数」，片段内时间一律先换算成整场时间。
public typealias Seconds = Double

/// 一条字幕或台词。
public struct Cue: Sendable, Equatable, Codable {
    public var start: Seconds
    public var end: Seconds
    public var text: String

    public init(start: Seconds, end: Seconds, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

/// 一条弹幕（聊天回放）。
public struct ChatMessage: Sendable, Equatable, Codable {
    public var time: Seconds
    public var text: String
    /// SC、付费贴纸、会员加入
    public var paid: Bool
    /// 发言人的频道 ID（统计参与人数、刷屏用；旧数据没有）
    public var author: String?

    public init(time: Seconds, text: String, paid: Bool, author: String? = nil) {
        self.time = time
        self.text = text
        self.paid = paid
        self.author = author
    }
}

/// YouTube「最多重播」曲线的一格。
public struct HeatPoint: Sendable, Equatable, Codable {
    public var start: Seconds
    public var end: Seconds
    public var value: Double
}

/// `src/src.info.json` 里用得到的字段。
public struct StreamInfo: Sendable, Codable {
    public var id: String
    public var title: String
    public var channel: String?
    public var duration: Double?
    public var uploadDate: String?
    public var webpageURL: String?
    public var viewCount: Int?
    public var heatmap: [HeatPoint]?
    public var description: String?
    /// YouTube 章节（主播或观众在简介里写的目录）
    public var chapters: [Chapter]?

    enum CodingKeys: String, CodingKey {
        case id, title, channel, duration, heatmap, description, chapters
        case uploadDate = "upload_date"
        case webpageURL = "webpage_url"
        case viewCount = "view_count"
    }
}

extension HeatPoint {
    enum CodingKeys: String, CodingKey { case start = "start_time", end = "end_time", value }
}

/// 台词来源：自己跑的 ASR 优先，其次 YouTube 自动字幕。
public enum TranscriptSource: String, Sendable, Codable {
    /// asr：全部来自自己的 ASR；mixed：ASR 覆盖的区间用 ASR，其余用 YouTube 字幕
    case asr, mixed, youtube, none
}

/// 视频章节。
public struct Chapter: Sendable, Equatable, Codable {
    public var start: Seconds
    public var title: String
    public init(start: Seconds, title: String) { self.start = start; self.title = title }
    enum CodingKeys: String, CodingKey { case start = "start_time", title }
}

/// 一条视频评论。评论里写的时间戳（「1:23:45 ここ好き」）是观众给的弱标签。
public struct Comment: Sendable, Equatable, Codable {
    public var text: String
    public var likes: Int
    public var author: String?
    /// 回复（不是楼主评论）
    public var isReply: Bool
    /// 文中写到的整场时刻，已去重排序
    public var stamps: [Seconds]

    public init(text: String, likes: Int, author: String? = nil, isReply: Bool = false, stamps: [Seconds]) {
        self.text = text; self.likes = likes; self.author = author; self.isReply = isReply; self.stamps = stamps
    }

    /// 写了 5 个以上时间戳的是「目录」型评论：在列内容，不是在说「这里好笑」
    public var isTOC: Bool { stamps.count >= 5 }
}
