import ClipCore
import Foundation
import Observation

/// 粗筛页的数据：粗筛池（triage/）+ 已侦察（streams/）每场一行，后台算 Triage。
@MainActor @Observable
final class PoolModel {
    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        let date: String          // yyyy-mm-dd
        let duration: Seconds
        let scouted: Bool         // 已经在侦察里
        let stats: TriageStats
        let clips: [TriageClip]
        let peaks: [TriagePeak]
        let lag: Seconds
        /// 最佳候选段密度（场内相对值）
        var best: Double { clips.map(\.density).max() ?? 0 }
        var chatRate: Double { stats.chatPerMinuteMedian }
    }

    var rows: [Row] = []
    var computing = false
    var selected: String?
    /// 池子占的磁盘
    var bytes: Int64 = 0
    /// 粘贴框
    var input = ""
    var latest = 20

    private var cache: [String: (stamp: Date, row: Row)] = [:]

    var selectedRow: Row? { rows.first { $0.id == selected } }

    func refresh(_ lib: Library) {
        guard !computing else { return }
        computing = true
        let cached = cache
        Task {
            let (fresh, bytes) = await Task.detached(priority: .userInitiated) { () -> ([String: (Date, Row)], Int64) in
                let fm = FileManager.default
                let scouted = Set(lib.streamIDs())
                let ids = Array(Set(lib.poolIDs()).union(scouted)).sorted()
                var out: [String: (Date, Row)] = [:]
                var size: Int64 = 0
                if let e = fm.enumerator(at: lib.poolDir, includingPropertiesForKeys: [.fileSizeKey]) {
                    while let u = e.nextObject() as? URL { size += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
                }
                // 每场 0.3–1 秒，并发算
                let lock = NSLock()
                DispatchQueue.concurrentPerform(iterations: ids.count) { i in
                    let id = ids[i]
                    let dir = (scouted.contains(id) ? lib.streamsDir : lib.poolDir).appendingPathComponent("\(id)/src")
                    let stamp = ((try? fm.attributesOfItem(atPath: dir.path))?[.modificationDate] as? Date) ?? .distantPast
                    if let c = cached[id], c.stamp == stamp, c.row.scouted == scouted.contains(id) {
                        lock.lock(); out[id] = (c.stamp, c.row); lock.unlock(); return
                    }
                    guard let s = try? lib.loadAny(id) else { return }
                    var o = TriageOptions(); o.topPeaks = 8
                    let t = Triage.compute(s, loudness: Loudness.load(from: s.dir), options: o)
                    let d = s.info.uploadDate ?? ""
                    let date = d.count == 8 ? "\(d.prefix(4))-\(d.dropFirst(4).prefix(2))-\(d.suffix(2))" : d
                    let row = Row(id: id, title: AppModel.shortTitle(s.info.title), date: date, duration: s.duration,
                                  scouted: scouted.contains(id), stats: t.stats, clips: t.clips, peaks: t.peaks, lag: t.lag)
                    lock.lock(); out[id] = (stamp, row); lock.unlock()
                }
                return (out, size)
            }.value
            self.cache = fresh.mapValues { (stamp: $0.0, row: $0.1) }
            self.rows = fresh.values.map(\.1).sorted { $0.date > $1.date }
            self.bytes = bytes
            if self.selected == nil || !self.rows.contains(where: { $0.id == self.selected }) { self.selected = self.rows.first?.id }
            self.computing = false
        }
    }
}
