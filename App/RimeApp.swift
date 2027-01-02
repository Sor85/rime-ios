import RimeSync
import SwiftUI
import UniformTypeIdentifiers

@main
struct RimeApp: App {
    @State private var sync: SyncService
    @State private var model: ModelStore
    private let storage: Storage

    init() {
        let storage = Storage.current()
        self.storage = storage
        _sync = State(initialValue: SyncService(storage: storage))
        _model = State(initialValue: ModelStore(storage: storage))
    }

    var body: some Scene {
        WindowGroup {
            RootView(storage: storage)
                .dismissesKeyboardOnTap()
                .environment(sync)
                .environment(model)
        }
        .backgroundTask(.appRefresh(SyncService.refreshTask)) { await sync.refreshInBackground() }
    }
}

/// 底部标签栏。“基础设置”和“万象设置”改的是同一个文件，所以设置由这里统一持有和保存。
struct RootView: View {
    let storage: Storage
    @Environment(SyncService.self) private var sync
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings: KeyboardSettings

    init(storage: Storage) {
        self.storage = storage
        _settings = State(initialValue: KeyboardSettings.load(from: storage))
    }

    var body: some View {
        TabView {
            Tab("基础设置", systemImage: "keyboard") {
                NavigationStack { BasicView(settings: $settings, storage: storage) }
            }
            Tab("同步设置", systemImage: "arrow.trianglehead.2.clockwise.rotate.90.icloud") {
                NavigationStack { SyncView() }
            }
            Tab("万象设置", systemImage: "book") {
                NavigationStack { WanxiangView(settings: $settings, storage: storage) }
            }
            Tab("关于", systemImage: "info.circle") {
                NavigationStack { AboutView(storage: storage) }
            }
        }
        .tint(Theme.accent)
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active: Task { await sync.syncOnActivation() }
            case .background: sync.scheduleRefresh()
            default: break
            }
        }
        .onChange(of: settings) { _, new in try? new.save(to: storage) }
        .onChange(of: sync.settingsRevision) { settings = KeyboardSettings.load(from: storage) }
    }
}

struct BasicView: View {
    @Binding var settings: KeyboardSettings
    let storage: Storage
    @Environment(\.openURL) private var openURL
    @State private var trial = ""
    @FocusState private var isTrying: Bool
    /// 试震时要持有到震动结束。
    @State private var haptics: KeyHaptics?

    var body: some View {
        Page(startsWithTitle: storage.isShared) {
            if !storage.isShared {
                VStack(alignment: .leading, spacing: 4) {
                    Label("缺少 App Group 权限", systemImage: "exclamationmark.triangle.fill").font(.headline)
                    Text("签名中没有 App Group，键盘无法读取同步后的词库。重新签名时需要保留 App Group 权限。").font(.subheadline)
                }
                .foregroundStyle(Theme.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Metrics.margin)
                .background(Theme.soft, in: .rect(cornerRadius: Metrics.cornerRadius, style: .continuous))
                .accessibilityElement(children: .combine)
                .cardSpacing()
            }

            Card("启用键盘") {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: {
                    JumpLabel(title: "打开系统设置", isExternal: true)
                }
                .accessibilityLabel("打开系统设置")
            } note: {
                Text("设置 → 通用 → 键盘 → 键盘 → 添加新键盘 → 韵。添加后点按“韵”，打开“允许完全访问”，否则键盘读不到同步的词库。")
            }

            Card("中文键盘") {
                HStack(spacing: 10) {
                    LayoutButton(title: "拼音 26 键", rows: [10, 9, 7], keyWidth: 5, layout: .full, selection: $settings.layout)
                    LayoutButton(title: "拼音 9 键", rows: [3, 3, 3], keyWidth: 20, layout: .nine, selection: $settings.layout)
                }
                .padding(.vertical, 6)
                TextField("试输入", text: $trial, axis: .vertical)
                    .focused($isTrying)
                    .frame(minHeight: Metrics.controlHeight)
                    .accessibilityIdentifier("trial")
            }

            Card("反馈") {
                Toggle(isOn: $settings.haptics) { RowLabel(title: "按键震动") }
                if settings.haptics {
                    SettingRow("震动强度") {
                        HStack(spacing: 10) {
                            Slider(value: hapticLevel, in: Double(KeyboardSettings.hapticLevels.lowerBound)...Double(KeyboardSettings.hapticLevels.upperBound), step: 1) {
                                Text("震动强度")
                            }
                            .frame(maxWidth: 212)
                            .accessibilityValue("第 \(settings.hapticLevel) 档")
                            Text("\(settings.hapticLevel)").monospacedDigit().foregroundStyle(Theme.muted).accessibilityHidden(true)
                        }
                        .padding(.vertical, 5)
                    }
                }
            } note: {
                Text("需要打开“允许完全访问”。")
            }

            Card("实验功能") {
                Toggle(isOn: $settings.dismissOnAppSwitch) { RowLabel(title: "切换 App 时自动收起键盘") }
            } note: {
                Text("减少切换 App 后键盘顶部多出的留白，不保证完全消除。取消切换或打开控制中心时，键盘也可能收起。")
            }
        }
        .tabTitle("基础设置")
        // 键盘只在弹出时读取布局，切换后要先收起。
        .onChange(of: settings.layout) { isTrying = false }
    }

    private var hapticLevel: Binding<Double> {
        Binding {
            Double(settings.hapticLevel)
        } set: { value in
            let level = Int(value.rounded())
            // 拖动时会反复收到同一档的数值，只在换档时震动。
            guard level != settings.hapticLevel else { return }
            settings.hapticLevel = level
            let haptics = KeyHaptics(level: level)
            haptics.play()
            self.haptics = haptics
        }
    }
}

/// 键盘布局的选项，配有按键排列的缩略图。
private struct LayoutButton: View {
    let title: String
    let rows: [Int]
    let keyWidth: CGFloat
    let layout: KeyboardSettings.Layout
    @Binding var selection: KeyboardSettings.Layout

    var body: some View {
        let isSelected = selection == layout
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        Button { selection = layout } label: {
            VStack(spacing: 11) {
                VStack(spacing: 6) {
                    ForEach(rows.indices, id: \.self) { row in
                        HStack(spacing: 3) {
                            ForEach(0..<rows[row], id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 1.7).frame(width: keyWidth, height: 7)
                            }
                        }
                    }
                }
                .opacity(0.72)
                Text(title).font(.footnote)
            }
            .foregroundStyle(isSelected ? Theme.accent : Theme.ink)
            .frame(maxWidth: .infinity)
            .padding(.top, 15)
            .padding(.bottom, 10)
            .background(isSelected ? Theme.soft : .clear, in: shape)
            .overlay { shape.strokeBorder(isSelected ? Theme.accent : Theme.line, lineWidth: 1.5) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct SyncView: View {
    @Environment(SyncService.self) private var sync
    @Environment(\.scenePhase) private var scenePhase
    @State private var isRenaming = false
    @State private var newName = ""

    var body: some View {
        @Bindable var sync = sync
        Page {
            Card("词库同步") {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        status.layoutPriority(1)
                        Spacer(minLength: 8)
                        syncButton
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        status
                        syncButton
                    }
                }
            }

            Card("WebDAV 服务器") {
                FieldRow(title: "地址", prompt: "https://example.com/dav", text: $sync.configuration.server)
                    .keyboardType(.URL)
                FieldRow(title: "用户名", prompt: "", text: $sync.configuration.username)
                    .textContentType(.username)
                FieldRow(title: "密码", prompt: "", text: $sync.password, isSecure: true)
                    .textContentType(.password)
                FieldRow(title: "同步目录", prompt: "Rime/sync", text: $sync.configuration.directory)
                SettingRow("本机名称") {
                    let name = sync.deviceName.isEmpty ? sync.configuration.deviceID : sync.deviceName
                    Button(name) {
                        newName = sync.deviceName
                        isRenaming = true
                    }
                    .buttonStyle(.action)
                    .disabled(!sync.isConfigured)
                    .accessibilityLabel("修改本机名称")
                    .accessibilityValue(name)
                }
                if sync.isRenaming { ProgressRow(title: "正在保存名称") }
                if let message = sync.renameError {
                    Text(message).foregroundStyle(Theme.danger)
                        .accessibilityIdentifier("rename-error")
                }
                FieldRow(title: "设备 ID", prompt: "iphone", text: $sync.configuration.deviceID)
            } note: {
                if sync.configuration.isPlainHTTP {
                    Text("HTTP 连接不加密，账号和词库以明文传输，只适合可信的局域网。").foregroundStyle(Theme.danger)
                }
            }

            Card("同步偏好") {
                Toggle(isOn: $sync.syncsAutomatically) { RowLabel(title: "自动同步") }
                Toggle(isOn: $sync.syncsSettings) {
                    RowLabel(title: "同步万象设置", detail: "与电脑共用模糊音、上下文调频等设置，以最后修改的为准。电脑上的韵输入法也需要打开同名开关。")
                }
                .disabled(!sync.isConfigured)
                let count = SyncItems.all.count { $0.isIncluded(excluding: sync.excludedSettings) }
                NavigationLink { SyncItemsView() } label: {
                    JumpLabel(title: "同步项", value: count == SyncItems.all.count ? "全部" : "\(count) / \(SyncItems.all.count) 项")
                }
                .disabled(!sync.isConfigured || !sync.syncsSettings)
                if let message = sync.settingsError {
                    Text(message).foregroundStyle(Theme.danger)
                }
            } note: {
                Text(!sync.syncsAutomatically || UIApplication.shared.backgroundRefreshStatus == .available
                    ? "自动同步在打开 App 时进行，并约每小时在后台进行一次，具体时间由 iOS 决定。"
                    : "系统的“后台 App 刷新”已关闭，目前只在打开 App 时同步。")
            }

            Card("剪贴板") {
                Toggle(isOn: $sync.syncsClipboard) { RowLabel(title: "同步剪贴板") }
                    .disabled(!sync.isConfigured)
                if let message = sync.clipboardError {
                    Text(message).foregroundStyle(Theme.danger)
                } else if let report = sync.clipboardReport {
                    if let failure = report.failure {
                        Text("上次同步失败：\(failure)").foregroundStyle(Theme.danger)
                    } else {
                        ValueRow(title: "上次同步", value: report.date.formatted(date: .abbreviated, time: .shortened))
                    }
                }
            } note: {
                Text("“韵”键盘弹出期间与其他设备互传文字，需要“允许完全访问”。\(Text("内容以明文保存在服务器上，包括复制的密码。").foregroundStyle(Theme.danger))")
            }

            if sync.syncsClipboard {
                Card("快捷指令") {
                    Link(destination: SyncClipboardIntent.shortcut) {
                        JumpLabel(title: "同步剪贴板", detail: "运行后不弹出键盘也能互传文字。锁屏或运行其他快捷指令时会停止，需要重新运行。", isExternal: true)
                    }
                    Link(destination: SyncCodeIntent.shortcut) {
                        JumpLabel(title: "同步短信验证码", detail: "收到短信后自动上传验证码。需要 iOS 27，并在快捷指令中关闭“运行前确认”。", isExternal: true)
                    }
                    if let bundle = Bundle.main.bundleIdentifier, bundle != SyncCodeIntent.declaredBundle {
                        ValueRow(title: "当前包名", value: bundle)
                            .textSelection(.enabled)
                        Text("重新签名时包名已改变，下载的快捷指令可能找不到“韵”。需要在快捷指令中删除原动作，重新添加“韵”的同名动作：“同步短信验证码”的“短信”设为“快捷指令输入”，“同步剪贴板”的“文字”和“其他内容”设为同名变量。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.danger)
                    }
                } note: {
                    Text("“同步剪贴板”无法识别密码管理器的保密标记，复制的密码也会上传。").foregroundStyle(Theme.danger)
                }
            }
        }
        .onAppear { sync.refreshClipboardReport() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: sync.refreshClipboardReport()
            // 填完后直接回到桌面时不会触发 onDisappear。
            case .background: try? sync.saveConfiguration()
            default: break
            }
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .disabled(sync.isRunning || sync.isRenaming)
        .tabTitle("同步设置")
        .alert("修改本机名称", isPresented: $isRenaming) {
            TextField(sync.configuration.deviceID, text: $newName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                Task { await sync.rename(newName) }
            }
        } message: {
            Text("最多 40 个字符。")
        }
        .onDisappear { try? sync.saveConfiguration() }
    }

    private var syncButton: some View {
        Button("立即同步") {
            Task { await sync.sync() }
        }
        .buttonStyle(.action(.primary))
        .disabled(!sync.isConfigured)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 3) {
            switch sync.status {
            case .idle:
                if let date = sync.lastSync {
                    Text("上次同步")
                    detail(date.formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text("尚未同步")
                }
            case .running(let step):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(step)
                }
            case .finished(let date, let downloaded, let uploaded):
                Text("同步完成")
                detail("\(date.formatted(date: .omitted, time: .shortened)) · 下载 \(downloaded) 个，上传 \(uploaded) 个")
            case .failed(let message):
                Text("同步失败").foregroundStyle(Theme.danger)
                Text(message).font(.subheadline).foregroundStyle(Theme.danger)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(Theme.muted)
    }
}

struct ModelView: View {
    @Environment(ModelStore.self) private var model
    @State private var isImporting = false
    @State private var isConfirmingDelete = false

    var body: some View {
        Page {
            Card("万象语法模型") {
                switch model.status {
                case .missing:
                    SettingRow("下载模型", detail: "约 384 MB") {
                        Button("下载") { model.download() }
                            .buttonStyle(.action(.primary))
                            .accessibilityLabel("下载模型")
                    }
                    SettingRow("从文件导入") {
                        Button("导入") { isImporting = true }
                            .buttonStyle(.action)
                            .accessibilityLabel("从文件导入")
                    }
                case .downloading(let fraction):
                    HStack(spacing: 14) {
                        ProgressView(value: fraction) {
                            Text("正在下载 \(fraction.formatted(.percent.precision(.fractionLength(0))))")
                        }
                        Button("取消下载") { model.cancel() }.buttonStyle(.action)
                    }
                case .verifying:
                    ProgressRow(title: "正在校验")
                case .ready:
                    Toggle(isOn: Binding { model.isEnabled } set: { model.setEnabled($0) }) { RowLabel(title: "启用语法模型") }
                    SettingRow("删除模型") {
                        Button("删除", role: .destructive) { isConfirmingDelete = true }
                            .buttonStyle(.action(.danger))
                            .accessibilityLabel("删除模型")
                            .confirmationDialog("删除语法模型", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                                Button("删除模型", role: .destructive) { model.delete() }
                            } message: {
                                Text("再次使用时需要重新下载，约 384 MB。")
                            }
                    }
                }
                if let message = model.errorMessage {
                    Text(message).foregroundStyle(Theme.danger)
                }
            } note: {
                Text("改善长句的候选排序，不影响个人词库。")
            }
        }
        .pageTitle("语法模型")
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { model.importFile(url) }
        }
    }
}
