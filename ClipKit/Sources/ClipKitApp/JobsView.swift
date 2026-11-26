import ClipCore
import SwiftUI

/// 工具栏里的任务按钮：有任务在跑时显示环形进度，点开是任务列表。
struct JobsToolbarButton: View {
    @Bindable var queue: JobQueue
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            if let r = queue.running {
                ProgressRing(fraction: r.progress?.fraction)
            } else {
                Image(systemName: "list.bullet")
            }
        }
        .help(queue.running.map { "\($0.kind.title) · \($0.progress?.stage ?? "")" } ?? "任务")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            JobsList(queue: queue).frame(width: 360)
        }
    }
}

struct ProgressRing: View {
    let fraction: Double?
    var body: some View {
        ZStack {
            Circle().stroke(.secondary.opacity(0.3), lineWidth: 2)
            if let f = fraction {
                Circle().trim(from: 0, to: f).stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
            } else {
                ProgressView().controlSize(.mini)
            }
        }
        .frame(width: 15, height: 15)
    }
}

struct JobsList: View {
    @Bindable var queue: JobQueue

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if queue.items.isEmpty {
                Text("没有任务").foregroundStyle(.secondary).padding(16)
            }
            ForEach(queue.items.reversed()) { item in
                JobRow(item: item) { queue.cancel(item) }
                Divider()
            }
            if queue.items.contains(where: { !$0.isActive }) {
                HStack {
                    Spacer()
                    Button("清除已结束") { queue.clearFinished() }.buttonStyle(.quietCompact)
                }
                .padding(10)
            }
        }
    }
}

struct JobRow: View {
    let item: JobItem
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.kind.title).font(.callout)
                Text(item.kind.streamID ?? "").font(.caption.monospaced()).foregroundStyle(.tertiary)
                Spacer()
                status
                if item.isActive {
                    Button(action: cancel) { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("取消")
                }
            }
            if item.state == .running {
                if let f = item.progress?.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                Text([item.progress?.stage, item.progress?.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if case .failed(let msg) = item.state {
                Text(msg).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let log = item.fullLog {
                    DisclosureGroup("完整输出") {
                        ScrollView {
                            Text(log).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 180)
                    }
                    .font(.caption)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    @ViewBuilder var status: some View {
        switch item.state {
        case .queued: Text("排队").font(.caption).foregroundStyle(.secondary)
        case .running: Text(item.progress?.fraction.map { "\(Int($0 * 100))%" } ?? "").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        case .done:
            Text(elapsed).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Image(systemName: "checkmark").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        case .cancelled: Text("已取消").font(.caption).foregroundStyle(.secondary)
        }
    }

    var elapsed: String {
        guard let a = item.startedAt, let b = item.finishedAt else { return "" }
        let s = Int(b.timeIntervalSince(a))
        return s >= 60 ? "\(s / 60) 分 \(s % 60) 秒" : "\(s) 秒"
    }
}
