import Foundation
import NaturalLanguage

/// 逐分钟的台词嵌入，以及在它上面算的漂移、话题分段和语义搜索。
///
/// 模型：Apple `NLContextualEmbedding`（系统自带、离线、日语，512 维，单次 ≤256 token）。
/// 每分钟的台词切成 ≤`chunkChars` 字的块，块向量平均成这一分钟的向量。
/// 算相似度前减去整场平均向量（平均池化的 token 向量方向高度集中，不减的话所有分钟都很像）。
public struct EmbeddingIndex: Sendable {
    public static let chunkChars = 120

    public let modelID: String
    public let dim: Int
    /// 每分钟一个向量（已减去整场均值并归一化）；没有台词的分钟为 nil
    public let minutes: [[Float]?]
    /// 整场均值（搜索时给查询向量用）
    public let center: [Float]
    /// 生成时台词的指纹，台词变了（补了 ASR）就需要重算
    public let fingerprint: String

    // MARK: 计算

    /// 台词指纹：条数 + 首尾时间 + 总字数
    public static func fingerprint(of s: StreamData) -> String {
        let chars = s.transcript.reduce(0) { $0 + $1.text.count }
        return "\(s.transcript.count)-\(Int(s.transcript.first?.start ?? 0))-\(Int(s.transcript.last?.end ?? 0))-\(chars)"
    }

    public static func compute(_ s: StreamData, progress: ((Double) -> Void)? = nil) throws -> EmbeddingIndex {
        guard let model = NLContextualEmbedding(language: .japanese) else { throw ClipError.missing("系统没有日语嵌入模型") }
        try model.load()
        let n = max(1, Int((s.duration / 60).rounded(.up)))
        var text = [String](repeating: "", count: n)
        for c in s.transcript { text[min(n - 1, max(0, Int(c.start / 60)))] += c.text }

        var raw = [[Float]?](repeating: nil, count: n)
        for i in 0..<n {
            raw[i] = embed(model, text[i])
            if i % 10 == 0 { progress?(Double(i) / Double(n)) }
        }
        let present = raw.compactMap { $0 }
        guard !present.isEmpty else { throw ClipError.missing("这场没有台词，先转写") }
        let dim = model.dimension
        var center = [Float](repeating: 0, count: dim)
        for v in present { for k in 0..<dim { center[k] += v[k] } }
        for k in 0..<dim { center[k] /= Float(present.count) }
        let minutes = raw.map { $0.map { normalize(zip($0, center).map { $0 - $1 }) } }
        progress?(1)
        return EmbeddingIndex(modelID: model.modelIdentifier, dim: dim, minutes: minutes, center: center, fingerprint: fingerprint(of: s))
    }

    /// 一段文字 → 平均池化向量（未中心化）。长文本按块切开再平均。
    static func embed(_ model: NLContextualEmbedding, _ s: String) -> [Float]? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 4 else { return nil }
        var sum = [Double](repeating: 0, count: model.dimension), n = 0
        var chunks: [Substring] = []
        var rest = Substring(t)
        while !rest.isEmpty { chunks.append(rest.prefix(chunkChars)); rest = rest.dropFirst(chunkChars) }
        for chunk in chunks where chunk.count >= 4 {
            let str = String(chunk)
            guard let r = try? model.embeddingResult(for: str, language: .japanese) else { continue }
            r.enumerateTokenVectors(in: str.startIndex..<str.endIndex) { v, _ in
                for k in 0..<min(v.count, sum.count) { sum[k] += v[k] }
                n += 1
                return true
            }
        }
        return n == 0 ? nil : sum.map { Float($0 / Double(n)) }
    }

    /// 查询句 → 与分钟向量同一空间的向量
    public func query(_ s: String) -> [Float]? {
        guard let model = NLContextualEmbedding(language: .japanese), (try? model.load()) != nil,
              let v = Self.embed(model, s) else { return nil }
        return Self.normalize(zip(v, center).map { $0 - $1 })
    }

    // MARK: 漂移与分段

    /// 区间 [a, b) 的平均方向（跳过没台词的分钟）
    func window(_ a: Int, _ b: Int) -> [Float]? {
        let lo = max(0, a), hi = min(minutes.count, b)
        guard lo < hi else { return nil }
        let vs = (lo..<hi).compactMap { minutes[$0] }
        guard !vs.isEmpty else { return nil }
        var m = [Float](repeating: 0, count: dim)
        for v in vs { for k in 0..<dim { m[k] += v[k] } }
        return Self.normalize(m)
    }

    /// 话题漂移：最近 `w` 分钟 vs 再往前 `w` 分钟的余弦距离，0–1（1 = 话题完全换了）
    public func drift(window w: Int = 5) -> [Double] {
        (0..<minutes.count).map { i in
            guard let now = window(i - w + 1, i + 1), let before = window(i - 2 * w + 1, i - w + 1) else { return 0 }
            return max(0, min(1, (1 - Self.cos(now, before)) / 2))
        }
    }

    /// 话题分段（TextTiling）：比较每个分钟点左右各 `w` 分钟的相似度，
    /// 取「深度」明显高于平均的局部极大值为断点，相邻断点至少隔 `minGap` 分钟。
    public func boundaries(window w: Int = 5, minGap: Int = 10) -> [Int] {
        let n = minutes.count
        guard n > 2 * w else { return [] }
        var sim = [Double?](repeating: nil, count: n)
        for i in w..<(n - w + 1) {
            if let l = window(i - w, i), let r = window(i, i + w) { sim[i] = Self.cos(l, r) }
        }
        var depth = [Double](repeating: 0, count: n)
        for i in 0..<n {
            guard let s = sim[i] else { continue }
            var lp = s, j = i - 1
            while j >= 0, let v = sim[j], v >= lp { lp = v; j -= 1 }
            var rp = s; j = i + 1
            while j < n, let v = sim[j], v >= rp { rp = v; j += 1 }
            depth[i] = (lp - s) + (rp - s)
        }
        let vals = depth.filter { $0 > 0 }
        guard !vals.isEmpty else { return [] }
        let mean = vals.reduce(0, +) / Double(vals.count)
        let sd = (vals.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(vals.count)).squareRoot()
        let cut = mean + 0.5 * sd
        var picked: [Int] = []
        for i in depth.indices.sorted(by: { depth[$0] > depth[$1] }) where depth[i] >= cut {
            if picked.allSatisfy({ abs($0 - i) >= minGap }) { picked.append(i) }
        }
        return picked.sorted()
    }

    // MARK: 搜索

    public struct Hit: Sendable, Codable, Equatable {
        public let minute: Int
        public let score: Double
    }

    /// 语义搜索：每分钟取前后各 1 分钟平滑后与查询比较；结果做 ±3 分钟的非极大抑制。
    public func search(_ q: String, k: Int = 8) -> [Hit] {
        guard let qv = query(q) else { return [] }
        var scored: [(Int, Double)] = []
        for i in minutes.indices {
            if let w = window(i - 1, i + 2) { scored.append((i, Self.cos(qv, w))) }
        }
        var hits: [Hit] = []
        for (i, s) in scored.sorted(by: { $0.1 > $1.1 }) where hits.count < k {
            if hits.allSatisfy({ abs($0.minute - i) > 3 }) { hits.append(Hit(minute: i, score: s)) }
        }
        return hits
    }

    // MARK: 数学

    static func normalize(_ v: [Float]) -> [Float] {
        let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return n > 0 ? v.map { $0 / n } : v
    }

    static func cos(_ a: [Float], _ b: [Float]) -> Double {
        var d: Float = 0
        for k in 0..<min(a.count, b.count) { d += a[k] * b[k] }
        return Double(d)   // 两边都已归一化
    }
}

// MARK: - 存盘：embeddings.f16（float16 平铺）+ embeddings.json（元数据）

extension EmbeddingIndex {
    struct Meta: Codable {
        let modelID: String, dim: Int, count: Int, present: [Bool], fingerprint: String, center: [Float]
    }

    public func save(to dir: URL) throws {
        var data = Data(capacity: minutes.count * dim * 2)
        for m in minutes {
            let v = m ?? [Float](repeating: 0, count: dim)
            v.map { Float16($0) }.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        try data.write(to: dir.appendingPathComponent("embeddings.f16"))
        let meta = Meta(modelID: modelID, dim: dim, count: minutes.count, present: minutes.map { $0 != nil }, fingerprint: fingerprint, center: center)
        try JSONEncoder().encode(meta).write(to: dir.appendingPathComponent("embeddings.json"))
    }

    public static func load(from dir: URL) -> EmbeddingIndex? {
        guard let metaData = try? Data(contentsOf: dir.appendingPathComponent("embeddings.json")),
              let meta = try? JSONDecoder().decode(Meta.self, from: metaData),
              let data = try? Data(contentsOf: dir.appendingPathComponent("embeddings.f16")),
              data.count == meta.count * meta.dim * 2 else { return nil }
        let all: [Float] = data.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }.map { Float($0) }
        let minutes: [[Float]?] = (0..<meta.count).map { i in
            meta.present[i] ? Array(all[(i * meta.dim)..<((i + 1) * meta.dim)]) : nil
        }
        return EmbeddingIndex(modelID: meta.modelID, dim: meta.dim, minutes: minutes, center: meta.center, fingerprint: meta.fingerprint)
    }

    /// 读缓存；没有或台词变了就重算并存盘
    public static func cached(for s: StreamData, progress: ((Double) -> Void)? = nil) throws -> EmbeddingIndex {
        if let idx = load(from: s.dir), idx.fingerprint == fingerprint(of: s) { return idx }
        let idx = try compute(s, progress: progress)
        try idx.save(to: s.dir)
        return idx
    }
}
