import ClipCore
import SwiftUI
import UniformTypeIdentifiers

struct Sidebar: View {
    @Bindable var model: AppModel
    @State private var link = ""
    @State private var importing = false

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $model.selectedID) {
                Section("直播") {
                    ForEach(model.streams) { s in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            // 侧栏列表默认只给一行，这里明确放开
                            Text(s.shortTitle).font(.callout)
                                .lineLimit(4)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Text(Self.date(s.uploadDate))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                        .padding(.vertical, 2)
                        .tag(s.id)
                        .help(s.title)
                    }
                }
            }
            .listStyle(.sidebar)

            VStack(alignment: .leading, spacing: 6) {
                SoftField(placeholder: "粘贴直播链接，回车侦察", text: $link, font: .callout) {
                    model.scout(link.trimmingCharacters(in: .whitespaces))
                    link = ""
                }
                if let line = model.jobLine {
                    Text(line).font(.caption).foregroundStyle(.secondary)
                }
                if let err = model.jobError ?? lastScoutFailure {
                    // 摘要通常一两行；万一很长，限高滚动，不能把侧栏撑出窗口
                    ScrollView {
                        Text(err).font(.caption).foregroundStyle(.orange)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 120)
                    .fixedSize(horizontal: false, vertical: true)
                    if err.contains("cookie") || err.contains("登录") {
                        Button("导入 cookies.txt…") { importing = true }.buttonStyle(.quietCompact)
                    }
                }
            }
            .padding(10)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .data]) { result in
            if case .success(let url) = result { model.importCookies(from: url) }
        }
    }

    /// 最近一次侦察失败的原因（成功侦察过之后就不再显示）
    var lastScoutFailure: String? {
        for item in model.jobs.items.reversed() {
            guard case .scout = item.kind else { continue }
            if case .failed(let msg) = item.state { return msg }
            return nil
        }
        return nil
    }

    /// 20261116 → 11/16
    static func date(_ s: String) -> String {
        guard s.count == 8 else { return s }
        let m = Int(s.dropFirst(4).prefix(2)) ?? 0, d = Int(s.suffix(2)) ?? 0
        return "\(m)/\(d)"
    }
}
