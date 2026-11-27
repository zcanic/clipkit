import AppKit
import ClipCore
import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var importing = false

    var body: some View {
        TabView {
            Form {
                LabeledContent("项目文件夹", value: model.library.root.path)
                Picker("YouTube 登录", selection: $model.cookieBrowser) {
                    Text("Chrome 的登录状态").tag("chrome")
                    Text("Safari 的登录状态").tag("safari")
                    Text("cookies.txt 文件").tag("")
                }
                if model.cookieBrowser.isEmpty {
                    LabeledContent("cookies.txt") {
                        HStack {
                            Text(cookieDate ?? "未导入").foregroundStyle(.secondary)
                            Button("替换…") { importing = true }
                        }
                    }
                } else if Sidecar.canReadBrowserData(model.cookieBrowser) == false {
                    // macOS 不弹窗直接拒绝：先说清楚，给两条路
                    VStack(alignment: .leading, spacing: 6) {
                        Text("macOS 不让 ClipKit 读这个浏览器的数据，而且不会弹窗问你。")
                            .foregroundStyle(.orange)
                        Text("多半是 app 重新构建过，之前给的权限对不上了。在「完全磁盘访问权限」里加上 ClipKit（列表里已有就先删掉再加），然后退出重开 ClipKit；钥匙串再弹窗时点「始终允许」。临时也可以改用 cookies.txt（约半小时失效）。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("打开完全磁盘访问权限") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                            }
                            Button("在 Finder 里显示 ClipKit") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                            Button("改用 cookies.txt") { model.cookieBrowser = "" }
                        }
                    }
                } else {
                    Text("每次现读，不会过期")
                        .font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("") {
                    HStack {
                        Button("测试") { model.testLogin() }
                        if let r = model.loginCheck { Text(r).font(.caption).foregroundStyle(r.hasPrefix("✓") ? .green : .orange).fixedSize(horizontal: false, vertical: true) }
                    }
                }
                LabeledContent("yt-dlp") {
                    Text(Sidecar(library: model.library).isInstalled ? "已安装" : "未找到 .venv/bin/yt-dlp")
                        .foregroundStyle(.secondary)
                }
                if let line = model.jobLine { Text(line).foregroundStyle(.secondary) }
                if let err = model.jobError { Text(err).foregroundStyle(.orange) }
            }
            .formStyle(.grouped)
            .tabItem { Label("来源", systemImage: "globe") }

            Form {
                Picker("字幕", selection: $model.resolveSubs) {
                    ForEach(ResolveBridge.SubtitleMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Text(resolveSubsHelp).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LabeledContent("达芬奇") {
                    Text(ResolveBridge.installed ? "⌘E 时开着就直接送进当前项目（要 Studio，偏好设置 › 系统 › 常规 › 外部脚本 = 本地）" : "没找到达芬奇：⌘E 只导出文件")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("达芬奇", systemImage: "film") }
        }
        .frame(width: 600, height: 360)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .data]) { result in
            if case .success(let url) = result { model.importCookies(from: url) }
        }
    }

    var resolveSubsHelp: String {
        switch model.resolveSubs {
        case .zh: return "一条字幕轨。翻译过的句子显示中文，还没翻译的显示日语。"
        case .both: return "一条字幕轨，每句两行：中文在上、日语在下。全自动，但两行只能用同一种字体字号。"
        case .tracks: return "两条视频轨：V2 日语、V3 中文（只有译文的句子），每句一个 Text+ 片段，能单独挪、裁、改字。第一次用要在达芬奇「特效库 › 标题」里把 Text+ 拖进媒体池当模板，之后 ClipKit 自动带上。"
        }
    }

    var cookieDate: String? {
        let path = Sidecar(library: model.library).cookies.path
        guard let d = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return nil }
        return d.formatted(date: .abbreviated, time: .shortened)
    }
}
