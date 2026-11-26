import ClipCore
import SwiftUI

/// 粗筛页：粗筛池 + 已侦察的每场一行，按「反应峰谷比」等排序；右边是选中那场的候选段和高光。
/// 和侦察分开：池里的只抓了文字，看中了再「转成侦察」。
struct TriagePage: View {
    @Bindable var model: AppModel
    @State private var sort = [KeyPathComparator(\PoolModel.Row.stats.spikiness, order: .reverse)]
    @State private var confirmClear = false

    var pool: PoolModel { model.pool }

    var body: some View {
        VStack(spacing: 0) {
            scanBar
            Divider()
            HStack(spacing: 0) {
                table
                Divider()
                ScrollView {
                    if let r = pool.selectedRow { TriageDetail(model: model, row: r) } else {
                        ContentUnavailableView("选一场", systemImage: "list.bullet.rectangle")
                    }
                }
                .frame(width: 400)
                .background(.background.secondary)
            }
        }
        .onAppear { pool.refresh(model.library) }
    }

    private var scanBar: some View {
        @Bindable var pool = pool
        return HStack(spacing: 10) {
            TextField("粘贴频道或直播链接（多个用空格分开），回车开始粗筛", text: $pool.input)
                .textFieldStyle(.roundedBorder)
                .onSubmit(startScan)
            Picker("频道取最近", selection: $pool.latest) {
                ForEach([10, 20, 50, 100], id: \.self) { Text("\($0) 场").tag($0) }
            }
            .fixedSize()
            Button("粗筛", action: startScan)
                .disabled(pool.input.trimmingCharacters(in: .whitespaces).isEmpty)
                .help("只抓文字（元数据、自动字幕、聊天、热门评论），不碰音视频；抓完精简放进粗筛池 triage/")
            Divider().frame(height: 18)
            Text("\(pool.rows.count) 场 · 池 " + (pool.bytes == 0 ? "空" : ByteCountFormatter.string(fromByteCount: pool.bytes, countStyle: .file)))
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            if pool.computing { ProgressView().controlSize(.small) }
            Button("清空池") { confirmClear = true }
                .disabled(pool.rows.allSatisfy(\.scouted))
                .confirmationDialog("删掉粗筛池里只抓了文字的 \(pool.rows.filter { !$0.scouted }.count) 场？", isPresented: $confirmClear) {
                    Button("删除 triage/", role: .destructive) {
                        try? FileManager.default.removeItem(at: model.library.poolDir)
                        pool.refresh(model.library)
                    }
                } message: { Text("已侦察的场次不受影响；之后要看可以重新粗筛。") }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func startScan() {
        let inputs = pool.input.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "," }).map(String.init)
        guard !inputs.isEmpty else { return }
        model.jobs.enqueue(.scan(inputs: inputs, latest: pool.latest))
        pool.input = ""
    }

    private var table: some View {
        @Bindable var pool = pool
        let rows = pool.rows.sorted(using: sort)
        let maxSpike = max(1, rows.map(\.stats.spikiness).max() ?? 1)
        return Table(rows, selection: $pool.selected, sortOrder: $sort) {
            TableColumn("日期", value: \.date) { Text($0.date).monospacedDigit() }
                .width(min: 84, ideal: 88)
            TableColumn("标题", value: \.title) { r in
                Text(r.title).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    .help(r.title)
            }
            .width(min: 180, ideal: 320)
            TableColumn("时长", value: \.duration) { Text(TimeFormat.hms($0.duration)).monospacedDigit() }
                .width(min: 60, ideal: 64)
            TableColumn("弹幕/分", value: \.chatRate) { r in
                Text("\(Int(r.stats.chatPerMinuteMedian)) / \(Int(r.stats.chatPerMinuteP95))").monospacedDigit()
                    .help("每分钟弹幕：中位数 / p95")
            }
            .width(min: 64, ideal: 72)
            TableColumn("峰谷比", value: \.stats.spikiness) { r in
                HStack(spacing: 6) {
                    Text(String(format: "%.1f", r.stats.spikiness)).monospacedDigit().frame(width: 32, alignment: .trailing)
                    Capsule().fill(Palette.triage.opacity(0.8))
                        .frame(width: max(2, 44 * r.stats.spikiness / maxSpike), height: 4)
                }
                .help("反应词每分钟 p95 / 中位数：越高越有爆点，可以跨场比")
            }
            .width(min: 90, ideal: 96)
            TableColumn("评论", value: \.stats.comments) { r in
                Text(r.stats.commentStamps > 0 ? "\(r.stats.comments)（\(r.stats.commentStamps)）" : "\(r.stats.comments)").monospacedDigit()
            }
            .width(min: 52, ideal: 64)
            TableColumn("") { r in
                Text(r.scouted ? "已侦察" : "池").font(.caption)
                    .foregroundStyle(r.scouted ? Palette.cutBlock : Color.secondary)
            }
            .width(min: 44, ideal: 48)
        }
    }
}

/// 右栏：一场的概况、候选段、高光。
struct TriageDetail: View {
    @Bindable var model: AppModel
    let row: PoolModel.Row

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                Text("\(row.date) · \(TimeFormat.hms(row.duration)) · 字幕 \(row.stats.transcript) · 弹幕 \(row.stats.chat) 条 / \(row.stats.authors) 人 · 延迟 \(Int(row.lag)) 秒")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if row.scouted {
                Button { model.openInScout(row.id) } label: { Label("去侦察", systemImage: "arrow.right") }
                    .buttonStyle(.quietProminent)
            } else {
                Button { model.scout(row.id) } label: { Label("转成侦察", systemImage: "plus") }
                    .buttonStyle(.quietProminent)
                    .help("字幕、聊天、评论从粗筛池复制，只重抓元数据；之后能看缩略图、预览、加剪辑块")
            }

            if !row.clips.isEmpty {
                section("候选段（11–24 分钟）")
                ForEach(Array(row.clips.enumerated()), id: \.offset) { i, c in
                    Button {
                        if row.scouted { model.openInScout(row.id, range: c.start...c.end) }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("段\(i + 1)").font(.callout.weight(.semibold)).foregroundStyle(Palette.triage)
                            Text("\(TimeFormat.hms(c.start))–\(TimeFormat.hms(c.end))").font(.callout.monospacedDigit())
                            Text("\(Int(((c.end - c.start) / 60).rounded())) 分 · 峰 \(c.peaks)").font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!row.scouted)
                    .help(row.scouted ? "在侦察里选中这一段" : "先「转成侦察」才能打开")
                }
            }

            if !row.peaks.isEmpty {
                section("高光")
                ForEach(Array(row.peaks.enumerated()), id: \.offset) { i, p in
                    Button {
                        if row.scouted { model.openInScout(row.id, range: p.start...p.end) }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(i + 1)").font(.caption2.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 14, alignment: .trailing)
                            Text(TimeFormat.hms(p.time)).font(.callout.monospacedDigit()).frame(width: 58, alignment: .leading)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(p.why.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                if let l = p.line { Text(l).font(.custom(Palette.mincho, size: 13)) }
                                if let c = p.chat, p.chatCount >= 2 {
                                    Text("弹幕「\(c)」×\(p.chatCount)").font(.caption).foregroundStyle(Palette.chat)
                                }
                                ForEach(p.comments.prefix(1), id: \.self) { Text("评论 " + $0).font(.caption).foregroundStyle(.tertiary) }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!row.scouted)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ t: String) -> some View {
        Text(t).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
    }
}
