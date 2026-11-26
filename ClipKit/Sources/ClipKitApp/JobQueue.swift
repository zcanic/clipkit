import ClipCore
import Foundation
import Observation

/// 队列里的一个任务。
@MainActor @Observable
final class JobItem: Identifiable {
    enum State: Equatable { case queued, running, done, failed(String), cancelled }

    let id = UUID()
    let kind: JobKind
    var state: State = .queued
    var progress: JobProgress?
    let handle = JobHandle()
    var startedAt: Date?
    var finishedAt: Date?
    /// 失败时 yt-dlp 的完整输出（state 里只放摘要）
    var fullLog: String?

    init(kind: JobKind) { self.kind = kind }

    var isActive: Bool { state == .queued || state == .running }
}

/// 串行任务队列：ASR 会占满 GPU，一次只跑一个。
@MainActor @Observable
final class JobQueue {
    private(set) var items: [JobItem] = []
    var sidecar: Sidecar
    /// 任务结束（成功）时通知：参数是这场直播的 ID
    var onFinished: ((JobItem) -> Void)?

    init(sidecar: Sidecar) { self.sidecar = sidecar }

    var running: JobItem? { items.first { $0.state == .running } }
    var activeCount: Int { items.filter(\.isActive).count }

    /// 同一场同一种任务已在排队或在跑时不重复添加
    @discardableResult
    func enqueue(_ kind: JobKind) -> JobItem {
        if let dup = items.first(where: { $0.kind == kind && $0.isActive }) { return dup }
        let item = JobItem(kind: kind)
        items.append(item)
        pump()
        return item
    }

    func cancel(_ item: JobItem) {
        switch item.state {
        case .queued: item.state = .cancelled
        case .running: item.handle.cancel()
        default: break
        }
    }

    func clearFinished() { items.removeAll { !$0.isActive } }

    private func pump() {
        guard running == nil, let next = items.first(where: { $0.state == .queued }) else { return }
        next.state = .running
        next.startedAt = Date()
        let sidecar = sidecar, kind = next.kind, handle = next.handle
        Task {
            let outcome: Result<Void, Error> = await Task.detached(priority: .utility) {
                do {
                    try sidecar.run(kind, handle: handle) { p in
                        Task { @MainActor in next.progress = p }
                    }
                    return .success(())
                } catch { return .failure(error) }
            }.value
            next.finishedAt = Date()
            switch outcome {
            case .success:
                next.state = .done
                self.onFinished?(next)
            case .failure(let e):
                next.state = e is JobCancelled ? .cancelled : .failed("\(e)")
                next.fullLog = (e as? Sidecar.Failure)?.fullLog
            }
            self.pump()
        }
    }
}
