import CryptoKit
import Foundation

/// 本机剪贴板。读取可能弹出系统的粘贴询问并阻塞，不要在主线程调用。
public protocol Clipboard: Sendable {
    /// 每次复制后都会变化，读取它不会触发询问。
    var changeCount: Int { get }
    /// 不是文字、不应同步或用户拒绝读取时返回 nil。
    func read() -> String?
    /// `read` 返回 nil 的原因，不能触发询问。
    func reasonForEmptyRead() -> ClipboardSync.Unsupported
    func write(_ text: String)
}

extension Clipboard {
    public func reasonForEmptyRead() -> ClipboardSync.Unsupported { .notText }
}

/// 通过同步目录中的一个文件与其他设备共用剪贴板，只保留最新一条文字。
///
/// 系统不提供复制的时间，两边都有新内容时以本机为准，不覆盖用户刚复制的文字。
/// 规则与 rhyme-webdav 的 `mirror/clipboard.go` 一致。
public struct ClipboardSync: Sendable {
    public enum Outcome: Equatable, Sendable {
        case unchanged
        case uploaded
        case downloaded
    }

    /// 本机剪贴板有变化，但没有可以上传的文字。
    public enum Unsupported: Equatable, Sendable {
        case empty
        /// 有文字但没有读到，可能是用户或系统不允许。
        case unreadable
        case notText
        case concealed
        case tooLong

        /// 没有需要保留的内容，或无法确认有，这时照常接收其他设备的。
        var isReplaceable: Bool { self == .empty || self == .unreadable }
    }

    /// 供同步记录使用，不携带内容。
    public enum Event: Equatable, Sendable {
        case uploaded
        case downloaded
        /// 取回后写入剪贴板，但 `changeCount` 没有变化。
        case writeFailed
        /// 本机刚复制了不能上传的内容，没有用服务器上的覆盖它。
        case keptLocal
        /// 本机新复制的内容不能上传。
        case unsupported(Unsupported)
        case failed(String)
        case recovered
    }

    /// 快捷指令交来的剪贴板。
    public enum Handed: Equatable, Sendable {
        case text(String)
        /// 图片等不能同步的内容。
        case other
        case empty
    }

    struct State: Codable, Equatable {
        /// 已经处理过的本机剪贴板。
        var changeCount: Int
        /// 上次同步的文字的 SHA-256，不保存原文。
        var digest: String?
        /// 远端文件上次的 ETag。
        var version: String?
        /// 没有用快捷指令同步过时为 nil。
        var shortcut: Shortcut?
    }

    /// 快捷指令的同步状态。后台读不到 `changeCount`，只能比较内容的摘要。
    struct Shortcut: Codable, Equatable {
        /// 上次交来的内容。
        var received: String?
        /// 快捷指令同步过、键盘还没有看到的内容。键盘遇到它时不当成新复制的。
        var synced: String?
        /// 每秒都会运行，相同的错误只记一次。
        var failure: String?
    }

    public static let fileName = "clipboard.txt"
    /// 按 UTF-8 字节计算，更长的文字不同步。
    public static let maxSize = 256 << 10

    private let client: WebDAVClient
    private let remotePath: [String]
    private let clipboard: any Clipboard
    private let stateURL: URL
    private let log: @Sendable (Event) -> Void

    /// - Parameter stateURL: 状态文件位置。更换服务器或关闭同步时应删除。
    public init(client: WebDAVClient, remotePath: [String], clipboard: any Clipboard, stateURL: URL, log: @escaping @Sendable (Event) -> Void = { _ in }) {
        self.client = client
        self.remotePath = remotePath
        self.clipboard = clipboard
        self.stateURL = stateURL
        self.log = log
    }

    /// 把当前剪贴板记为已处理，开启同步之前复制的内容不会上传。
    public func begin() throws {
        try save(State(changeCount: clipboard.changeCount))
    }

    /// 同步一次。
    @discardableResult
    public func run() async throws -> Outcome {
        var copied: Copied?
        return try await step(wait: nil, copied: &copied).outcome
    }

    /// 直接上传一段文字，不读取本机剪贴板，也不改变同步状态。
    ///
    /// 手机刚被短信唤醒时网络可能还没有恢复，连接失败会重试。系统只给快捷指令的动作约 30 秒，所以不能一直重试。
    public func send(_ text: String) async throws {
        guard let data = Self.encode(text) else { return }
        let began = ContinuousClock.now
        while true {
            do {
                return try await upload(data)
            } catch let error as URLError where error.code != .cancelled && began.duration(to: .now) < .seconds(12) {
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// 供循环运行的快捷指令调用：剪贴板由快捷指令读写，这里只联网和判断方向，不等待更新。
    ///
    /// 与键盘共用状态文件，两者可能同时运行，所以每次联网后都重新读取状态。
    /// - Returns: 需要写入剪贴板的文字，没有时为 nil。
    public func exchange(_ content: Handed) async throws -> String? {
        do {
            let text = try await exchangeOnce(content)
            if var state = load(), state.shortcut?.failure != nil {
                state.shortcut?.failure = nil
                try save(state)
                log(.recovered)
            }
            return text
        } catch {
            var state = load() ?? State(changeCount: 0)
            if state.shortcut?.failure != error.localizedDescription {
                // 保留 received 为空，下次仍按首次运行处理。
                var shortcut = state.shortcut ?? Shortcut()
                shortcut.failure = error.localizedDescription
                state.shortcut = shortcut
                try? save(state)
                log(.failed(error.localizedDescription))
            }
            throw error
        }
    }

    private func exchangeOnce(_ content: Handed) async throws -> String? {
        let initial = load() ?? State(changeCount: 0)
        let received: String
        var data: Data?
        switch content {
        case .text(let text):
            received = Self.mark(text)
            data = Self.encode(text)
        case .other: received = "other"
        case .empty: received = "empty"
        }
        // 首次运行时无法判断内容是什么时候复制的，不上传。
        // 读取剪贴板之后键盘可能刚同步过，此时交来的是旧内容，与上次交来的相同，不能上传。
        let isNew = content != .empty && initial.shortcut?.received != nil
            && received != initial.shortcut?.received && received != initial.shortcut?.synced
            && (data == nil || data.map(Self.digest) != initial.digest)

        if isNew, let data {
            try await upload(data)
            var state = load() ?? initial
            state.digest = Self.digest(data)
            state.version = nil
            state.shortcut = Shortcut(received: received, synced: received, failure: state.shortcut?.failure)
            try save(state)
            log(.uploaded)
            return nil
        }
        if isNew { log(.unsupported(content == .other ? .notText : .tooLong)) }

        let remote = try await client.download(file, ifChangedFrom: initial.version, wait: nil)
        let current = load() ?? initial
        var state = current
        var shortcut = state.shortcut ?? Shortcut()
        shortcut.received = received
        state.version = remote.version
        var result: String?
        if let content = remote.data, let text = String(data: content, encoding: .utf8),
           let data = Self.encode(text), Self.digest(data) != state.digest {
            state.digest = Self.digest(data)
            if isNew {
                log(.keptLocal)
            } else {
                shortcut.synced = Self.mark(text)
                if shortcut.synced != received {
                    result = text
                    log(.downloaded)
                }
            }
        }
        state.shortcut = shortcut
        if state != current { try save(state) }
        return result
    }

    /// 持续同步，直到任务取消。
    ///
    /// 服务器支持等待时，其他设备一上传就能收到；不支持时每隔 `retry` 检查一次。
    /// - Parameter report: 每次尝试后收到结果，成功时为 nil。
    public func watch(retry: Duration = .seconds(5), report: (Error?) -> Void) async {
        var copied: Copied?
        // 断网时会不断重试，相同的错误只记一次。
        var failure: String?
        while !Task.isCancelled {
            var pause: Duration?
            do {
                pause = try await step(wait: Self.wait, copied: &copied).isLive ? nil : retry
                // 收起键盘会取消请求，这时返回的“没有变化”不代表连接成功。
                if Task.isCancelled { return }
                if failure != nil { log(.recovered) }
                failure = nil
                report(nil)
            } catch {
                if Task.isCancelled { return }
                if failure != error.localizedDescription { log(.failed(error.localizedDescription)) }
                failure = error.localizedDescription
                report(error)
                // 密码错误时重试没有意义，还会在服务端留下大量登录失败的记录。
                pause = error as? WebDAVError == .unauthorized ? retry * 6 : retry
            }
            if let pause { await waitForCopy(after: clipboard.changeCount, limit: pause) }
        }
    }

    /// 已经读出、还没有上传的内容。上传失败后重试时不再读取，避免系统反复询问。
    private struct Copied {
        var changeCount: Int
        var text: String?
    }

    /// 请求服务器等待更新的秒数，要短于反向代理常见的 60 秒超时。
    private static let wait = 45
    /// 扩展收不到其他 App 复制的通知，只能定时比较 `changeCount`。
    private static let copyCheckInterval = Duration.milliseconds(500)

    /// - Returns: `isLive` 为 false 时，服务器没有等待，要过一段时间再检查。
    private func step(wait: Int?, copied: inout Copied?) async throws -> (outcome: Outcome, isLive: Bool) {
        let count = clipboard.changeCount
        var state = load() ?? State(changeCount: count)
        var hasLocalChange = count != state.changeCount
        if hasLocalChange {
            if copied?.changeCount != count {
                copied = Copied(changeCount: count, text: clipboard.read())
                if let reason = unsupported(copied?.text) { log(.unsupported(reason)) }
            }
            if let text = copied?.text, let data = Self.encode(text) {
                // 重启后计数从头开始，内容没变就不是新复制的。快捷指令写入或上传过的也不是。
                if count < state.changeCount && Self.digest(data) == state.digest || Self.mark(text) == state.shortcut?.synced {
                    hasLocalChange = false
                    state.changeCount = count
                    state.digest = Self.digest(data)
                    state.shortcut?.synced = nil
                    try save(state)
                } else {
                    try await upload(data)
                    var shortcut = load()?.shortcut
                    shortcut?.synced = nil
                    try save(State(changeCount: count, digest: Self.digest(data), shortcut: shortcut))
                    copied = nil
                    log(.uploaded)
                    return (.uploaded, true)
                }
            } else if unsupported(copied?.text)?.isReplaceable == true {
                hasLocalChange = false
                // 等待更新期间收起键盘会中断，先记下已经处理过，下次弹出时不再读取和询问。
                state.changeCount = count
                try save(state)
            }
        }
        state.changeCount = count

        let previous = state.version
        let began = ContinuousClock.now
        // 本机刚复制了不能上传的内容时，先记下服务器上现有的内容，下一次再等待更新。
        guard let remote = try await download(since: previous, wait: hasLocalChange ? nil : wait, unlessCopiedAfter: count) else {
            return (.unchanged, true)
        }
        // 等待期间快捷指令可能已经同步过。
        state = load() ?? state
        state.changeCount = count
        state.version = remote.version
        var outcome = Outcome.unchanged
        if let content = remote.data, let text = String(data: content, encoding: .utf8),
           let data = Self.encode(text), Self.digest(data) != state.digest {
            // 下载期间又复制了新内容，以本机为准，留给下一次上传。
            if !hasLocalChange, clipboard.changeCount != count { return (.unchanged, true) }
            state.digest = Self.digest(data)
            // 本机刚复制的图片等内容虽然不上传，也不能覆盖。
            if !hasLocalChange {
                clipboard.write(text)
                state.shortcut?.synced = nil
                state.changeCount = clipboard.changeCount
                outcome = .downloaded
                log(state.changeCount == count ? .writeFailed : .downloaded)
            } else {
                log(.keptLocal)
            }
        }
        try save(state)
        copied = nil
        // 没有变化却很快返回，说明服务器正在停止，或代理改动了请求。立即再查会陷入死循环。
        let waited = remote.version != previous || began.duration(to: .now) >= .seconds(1)
        return (outcome, hasLocalChange || remote.waits && waited)
    }

    /// 下载期间本机复制了新内容时放弃下载，返回 nil。
    private func download(since version: String?, wait: Int?, unlessCopiedAfter count: Int) async throws -> WebDAVClient.Change? {
        try await withThrowingTaskGroup(of: WebDAVClient.Change?.self) { group in
            group.addTask { try await client.download(file, ifChangedFrom: version, wait: wait) }
            group.addTask {
                await waitForCopy(after: count)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private func waitForCopy(after count: Int, limit: Duration? = nil) async {
        let began = ContinuousClock.now
        while !Task.isCancelled, clipboard.changeCount == count {
            if let limit, began.duration(to: .now) >= limit { return }
            try? await Task.sleep(for: limit.map { min($0, Self.copyCheckInterval) } ?? Self.copyCheckInterval)
        }
    }

    private var file: [String] { remotePath + [Self.fileName] }

    private func upload(_ data: Data) async throws {
        do {
            try await client.upload(data, to: file)
        } catch WebDAVError.status(409, _), WebDAVError.notFound {
            // 还没有设备同步过词库，同步目录不存在。
            for count in 1...remotePath.count { try await client.makeDirectory(Array(remotePath.prefix(count))) }
            try await client.upload(data, to: file)
        }
    }

    private func unsupported(_ text: String?) -> Unsupported? {
        guard let text else { return clipboard.reasonForEmptyRead() }
        if text.isEmpty { return .empty }
        return Self.encode(text) == nil ? .tooLong : nil
    }

    private static func encode(_ text: String) -> Data? {
        let data = Data(text.utf8)
        return data.isEmpty || data.count > maxSize ? nil : data
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 快捷指令读写剪贴板时可能改动换行和首尾空白，比较时忽略这些差别。
    private static func mark(_ text: String) -> String {
        digest(Data(text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines).utf8))
    }

    private func load() -> State? {
        (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
    }

    private func save(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }
}
