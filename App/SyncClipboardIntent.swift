import AppIntents
import Foundation
import RimeSync

/// 供循环运行的快捷指令调用，不弹出键盘也能同步剪贴板。
///
/// 后台 App 不能读写剪贴板，所以由快捷指令读出后交进来，再把返回的文字写回去。
struct SyncClipboardIntent: AppIntent {
    static let shortcut = URL(string: "https://raw.githubusercontent.com/Rhyme-IME/rhyme-ios/main/Shortcuts/sync-clipboard.shortcut")!

    static let title: LocalizedStringResource = "同步剪贴板"
    static let description = IntentDescription("上传新复制的文字；其他设备有新内容时返回该内容，由快捷指令写入剪贴板。")
    static let openAppWhenRun = false
    static let authenticationPolicy = IntentAuthenticationPolicy.alwaysAllowed

    @Parameter(title: "文字", description: "剪贴板中的文字。剪贴板为空或不是文字时留空。")
    var text: String?

    @Parameter(title: "其他内容", description: "剪贴板中不是文字时填写类型，避免图片等内容被覆盖。")
    var other: String?

    static var parameterSummary: some ParameterSummary { Summary("同步剪贴板中的\(\.$text)或\(\.$other)") }

    func perform() async throws -> some IntentResult & ReturnsValue<String?> {
        let storage = Storage.current()
        // 报错会让循环停止。只有重试也没有用的情况才报错，断网时等下一次。
        guard let group = storage.group, let access = ClipboardAccess.load(group: group) else { throw SyncCodeIntent.Failure.disabled }
        let content: ClipboardSync.Handed = if let other, !other.isEmpty { .other } else if let text, !text.isEmpty { .text(text) } else { .empty }
        let log = EventLog(url: storage.clipboardLog)
        do {
            let result = try await access.sync(clipboard: SystemClipboard(), stateURL: storage.clipboardState, log: { log.add($0) }).exchange(content)
            report(nil, to: storage)
            return .result(value: result)
        } catch {
            report(error, to: storage)
            if error as? WebDAVError == .unauthorized { throw error }
            return .result(value: nil)
        }
    }

    /// 每秒都会运行，结果没有变化时每分钟只写一次。
    private func report(_ error: Error?, to storage: Storage) {
        let report = ClipboardReport(date: .now, failure: error?.localizedDescription)
        if let last = ClipboardReport.load(from: storage), last.failure == report.failure, report.date.timeIntervalSince(last.date) < 60 { return }
        report.save(to: storage)
    }
}
