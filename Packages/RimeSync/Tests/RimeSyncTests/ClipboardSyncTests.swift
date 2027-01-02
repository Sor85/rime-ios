import Foundation
import Testing
@testable import RimeSync

private let serverURL = ProcessInfo.processInfo.environment["WEBDAV_URL"].flatMap(URL.init(string:))

private final class FakeClipboard: Clipboard, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 7
    private var readCount = 0
    private var content: String?
    private var reason = ClipboardSync.Unsupported.notText

    var changeCount: Int { lock.withLock { count } }
    var reads: Int { lock.withLock { readCount } }
    var text: String? { lock.withLock { content } }

    func copy(_ text: String?, reason: ClipboardSync.Unsupported = .notText) {
        lock.withLock {
            content = text
            self.reason = reason
            count += 1
        }
    }

    /// 系统重启后内容还在，计数从头开始。
    func restart() { lock.withLock { count = 1 } }

    func read() -> String? {
        lock.withLock {
            readCount += 1
            return content
        }
    }

    func reasonForEmptyRead() -> ClipboardSync.Unsupported { lock.withLock { reason } }

    func write(_ text: String) { copy(text) }

    /// 等到内容变成 `expected`，返回用时。
    func wait(for expected: String) async -> Duration? {
        let began = ContinuousClock.now
        while began.duration(to: .now) < .seconds(10) {
            if text == expected { return began.duration(to: .now) }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ClipboardSync.Event] = []
    func add(_ event: ClipboardSync.Event) { lock.withLock { items.append(event) } }
    func take() -> [ClipboardSync.Event] { lock.withLock { defer { items = [] }; return items } }
}

private struct Device {
    let events = Events()
    let clipboard = FakeClipboard()
    let sync: ClipboardSync
    let state = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)

    init(remote: [String], root: URL = serverURL!) throws {
        sync = ClipboardAccess(root: root, username: "test", password: testPassword, remotePath: remote)
            .sync(clipboard: clipboard, stateURL: state, log: { [events] in events.add($0) })
        try sync.begin()
    }
}

@Suite(.enabled(if: serverURL != nil, "未设置 WEBDAV_URL"))
struct ClipboardSyncTests {
    let remote = ["剪贴板 \(UUID().uuidString)", "sync"]

    @Test func 两台设备互传() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        #expect(try await phone.sync.run() == .unchanged)
        phone.clipboard.copy("你好\n第二行 👍🏽")
        #expect(try await phone.sync.run() == .uploaded)
        #expect(try await pc.sync.run() == .downloaded)
        #expect(pc.clipboard.text == "你好\n第二行 👍🏽")
        // 写入其他设备的内容后，不能再当成本机新复制的内容传回去。
        #expect(try await pc.sync.run() == .unchanged)
        #expect(try await phone.sync.run() == .unchanged)
        pc.clipboard.copy("来自电脑")
        #expect(try await pc.sync.run() == .uploaded)
        #expect(try await phone.sync.run() == .downloaded)
        #expect(phone.clipboard.text == "来自电脑")
        let saved = try String(contentsOf: phone.state, encoding: .utf8)
        #expect(!saved.contains("来自电脑"))
    }

    @Test func 开启之前复制的内容不上传() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        phone.clipboard.copy("旧内容")
        try phone.sync.begin()
        #expect(try await phone.sync.run() == .unchanged)
        #expect(phone.clipboard.reads == 0)
        #expect(try await pc.sync.run() == .unchanged)
    }

    @Test func 两边都有新内容时保留本机的() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        pc.clipboard.copy("电脑")
        try await pc.sync.run()
        phone.clipboard.copy("手机")
        #expect(try await phone.sync.run() == .uploaded)
        #expect(phone.clipboard.text == "手机")
        #expect(try await pc.sync.run() == .downloaded)
        #expect(pc.clipboard.text == "手机")
    }

    @Test func 不能上传的内容也不被覆盖() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        for content in [nil, String(repeating: "长", count: ClipboardSync.maxSize / 3 + 1)] {
            pc.clipboard.copy("电脑 \(UUID())")
            #expect(try await pc.sync.run() == .uploaded)
            phone.clipboard.copy(content)
            #expect(try await phone.sync.run() == .unchanged)
            #expect(try await phone.sync.run() == .unchanged)
            #expect(phone.clipboard.text == content)
            #expect(try await pc.sync.run() == .unchanged)
        }
        pc.clipboard.copy("之后的新内容")
        try await pc.sync.run()
        #expect(try await phone.sync.run() == .downloaded)
    }

    @Test(arguments: [(nil, .empty), ("", .empty), (nil, .unreadable)] as [(String?, ClipboardSync.Unsupported)])
    func 剪贴板为空或读不到时照常接收(content: String?, reason: ClipboardSync.Unsupported) async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        pc.clipboard.copy("来自电脑")
        try await pc.sync.run()
        phone.clipboard.copy(content, reason: reason)
        #expect(try await phone.sync.run() == .downloaded)
        #expect(phone.clipboard.text == "来自电脑")
        #expect(phone.events.take() == [.unsupported(reason), .downloaded])
        // 服务器没有新内容时也要记下已经处理过，不重复读取。
        phone.clipboard.copy(content, reason: reason)
        let reads = phone.clipboard.reads
        for _ in 0..<2 {
            let task = Task { await phone.sync.watch(retry: .seconds(5)) { _ in } }
            try await Task.sleep(for: .milliseconds(300))
            task.cancel()
            await task.value
        }
        #expect(phone.clipboard.reads == reads + 1)
    }

    @Test func 重新复制相同内容也会上传() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        phone.clipboard.copy("甲")
        try await phone.sync.run()
        pc.clipboard.copy("乙")
        try await pc.sync.run()
        phone.clipboard.copy("甲")
        #expect(try await phone.sync.run() == .uploaded)
        #expect(try await pc.sync.run() == .downloaded)
        #expect(pc.clipboard.text == "甲")
    }

    @Test func 重启后不把旧内容当成新复制的() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        phone.clipboard.copy("旧")
        try await phone.sync.run()
        pc.clipboard.copy("新")
        try await pc.sync.run()
        phone.clipboard.restart()
        #expect(try await phone.sync.run() == .downloaded)
        #expect(phone.clipboard.text == "新")
    }

    @Test func 记录每一步的结果() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        pc.clipboard.copy("一")
        try await pc.sync.run()
        #expect(pc.events.take() == [.uploaded])
        try await phone.sync.run()
        try await phone.sync.run()
        #expect(phone.events.take() == [.downloaded])
        // Apache 和 WsgiDAV 的 ETag 只精确到秒，同一秒内长度也相同的更新无法分辨，所以换一个长度。
        pc.clipboard.copy("第二条")
        try await pc.sync.run()
        phone.clipboard.copy(nil)
        try await phone.sync.run()
        #expect(phone.events.take() == [.unsupported(.notText), .keptLocal])
        // 收起键盘时正在进行的请求会被取消，不能记成已恢复。时机不固定，所以多试几次。
        for delay in stride(from: 20, through: 120, by: 5) {
            let offline = try Device(remote: remote, root: URL(string: "http://127.0.0.1:1/")!)
            let task = Task { await offline.sync.watch(retry: .milliseconds(20)) { _ in } }
            try await Task.sleep(for: .milliseconds(delay))
            task.cancel()
            await task.value
            let events = offline.events.take()
            #expect(events.count <= 1 && !events.contains(.recovered), "\(events)")
        }
    }

    @Test func 记录文件按时间倒序读取并限制大小() throws {
        let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let log = EventLog(url: url)
        #expect(log.load().isEmpty)
        for index in 0..<2000 { log.add("第 \(index) 条") }
        log.trim()
        let entries = log.load()
        #expect(entries.first?.text == "第 1999 条")
        #expect(entries.count > 200 && entries.count < 1000)
        log.add(.uploaded)
        #expect(log.load().count == entries.count + 1)
        log.remove()
        #expect(log.load().isEmpty)
    }

    @Test func 直接上传不读取本机剪贴板() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        phone.clipboard.copy("手机上的内容")
        try await phone.sync.send("123456")
        #expect(phone.clipboard.reads == 0)
        #expect(try await pc.sync.run() == .downloaded)
        #expect(pc.clipboard.text == "123456")
    }

    @Test func 快捷指令与电脑互传() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        // 首次运行前复制的内容不上传。
        #expect(try await phone.sync.exchange(.text("旧内容")) == nil)
        #expect(try await pc.sync.run() == .unchanged)
        #expect(try await phone.sync.exchange(.text("手机")) == nil)
        #expect(try await pc.sync.run() == .downloaded)
        #expect(pc.clipboard.text == "手机")
        pc.clipboard.copy("来自电脑\r\n第二行\r\n")
        try await pc.sync.run()
        #expect(try await phone.sync.exchange(.text("手机")) == "来自电脑\r\n第二行\r\n")
        // 快捷指令读回时换行可能变化，不能当成新复制的。
        for _ in 0..<2 { #expect(try await phone.sync.exchange(.text("来自电脑\n第二行")) == nil) }
        #expect(phone.events.take() == [.uploaded, .downloaded])
        #expect(try await pc.sync.run() == .unchanged)
        // 两边都有新内容时以手机为准。
        pc.clipboard.copy("电脑的新内容")
        try await pc.sync.run()
        #expect(try await phone.sync.exchange(.text("手机的新内容")) == nil)
        #expect(try await pc.sync.run() == .downloaded)
        #expect(pc.clipboard.text == "手机的新内容")
        #expect(phone.clipboard.reads == 0)
        #expect(!(try String(contentsOf: phone.state, encoding: .utf8)).contains("手机"))
    }

    @Test(arguments: [.other, .text(String(repeating: "长", count: ClipboardSync.maxSize / 3 + 1))] as [ClipboardSync.Handed])
    func 快捷指令不覆盖刚复制的图片(content: ClipboardSync.Handed) async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        #expect(try await phone.sync.exchange(.empty) == nil)
        pc.clipboard.copy("电脑")
        try await pc.sync.run()
        for _ in 0..<2 { #expect(try await phone.sync.exchange(content) == nil) }
        #expect(phone.events.take() == [.unsupported(content == .other ? .notText : .tooLong), .keptLocal])
        pc.clipboard.copy("之后的新内容")
        try await pc.sync.run()
        #expect(try await phone.sync.exchange(content) == "之后的新内容")
    }

    @Test func 键盘不把快捷指令同步过的内容当成新复制的() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        #expect(try await phone.sync.exchange(.empty) == nil)
        // 分别是快捷指令写入和上传过的内容。
        for text in ["来自电脑", "来自手机"] {
            if text == "来自电脑" {
                pc.clipboard.copy(text)
                try await pc.sync.run()
                #expect(try await phone.sync.exchange(.empty) == text)
            } else {
                #expect(try await phone.sync.exchange(.text(text)) == nil)
            }
            phone.clipboard.copy(text)
            pc.clipboard.copy("快捷指令停止后的新内容 \(text)")
            try await pc.sync.run()
            #expect(try await phone.sync.run() == .downloaded)
            #expect(phone.clipboard.text == "快捷指令停止后的新内容 \(text)")
        }
        // 键盘看到之后再复制相同的文字，仍算新复制的。
        #expect(try await phone.sync.exchange(.text("再次复制")) == nil)
        phone.clipboard.copy("再次复制")
        try await phone.sync.run()
        pc.clipboard.copy("电脑")
        try await pc.sync.run()
        phone.clipboard.copy("再次复制")
        #expect(try await phone.sync.run() == .uploaded)
    }

    @Test func 快捷指令不上传键盘同步前读到的旧内容() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        #expect(try await phone.sync.exchange(.text("旧")) == nil)
        pc.clipboard.copy("来自电脑")
        try await pc.sync.run()
        #expect(try await phone.sync.run() == .downloaded)
        #expect(try await phone.sync.exchange(.text("旧")) == nil)
        #expect(try await phone.sync.exchange(.text("来自电脑")) == nil)
        #expect(try await pc.sync.run() == .unchanged)
        #expect(pc.clipboard.text == "来自电脑")
    }

    @Test func 快捷指令断网后会重新上传且只记一次错误() async throws {
        let phone = try Device(remote: remote)
        #expect(try await phone.sync.exchange(.empty) == nil)
        let events = Events()
        func sync(_ root: URL) -> ClipboardSync {
            ClipboardAccess(root: root, username: "test", password: testPassword, remotePath: remote)
                .sync(clipboard: phone.clipboard, stateURL: phone.state, log: { events.add($0) })
        }
        let offline = sync(URL(string: "http://127.0.0.1:1/")!)
        for _ in 0..<3 { await #expect(throws: URLError.self) { try await offline.exchange(.text("没传上去")) } }
        #expect(events.take().count == 1)
        #expect(try await sync(serverURL!).exchange(.text("没传上去")) == nil)
        #expect(events.take() == [.uploaded, .recovered])
    }

    @Test func 快捷指令与键盘同时运行时互传() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        let keyboard = Task { await phone.sync.watch(retry: .milliseconds(100)) { _ in } }
        let desktop = Task { await pc.sync.watch(retry: .milliseconds(100)) { _ in } }
        let shortcut = Task {
            while !Task.isCancelled {
                let content = phone.clipboard.text.map(ClipboardSync.Handed.text) ?? .empty
                if let text = try? await phone.sync.exchange(content) { phone.clipboard.write(text) }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        // Apache 的 ETag 只精确到秒，所以每条的长度都不同。
        for index in 1...6 {
            let text = String(repeating: "字", count: index * 2), reply = text + "复"
            phone.clipboard.copy(text)
            #expect(await pc.clipboard.wait(for: text) != nil, "电脑没有收到第 \(index) 条")
            try await Task.sleep(for: .milliseconds(300))
            pc.clipboard.copy(reply)
            #expect(await phone.clipboard.wait(for: reply) != nil, "手机没有收到第 \(index) 条")
            try await Task.sleep(for: .milliseconds(300))
            #expect(pc.clipboard.text == reply)
            #expect(phone.clipboard.text == reply)
        }
        for task in [keyboard, desktop, shortcut] { task.cancel() }
        for task in [keyboard, desktop, shortcut] { await task.value }
    }

    @Test func 剪贴板文件不影响词库同步() async throws {
        let phone = try Device(remote: remote)
        phone.clipboard.copy("内容")
        try await phone.sync.run()
        let home = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let mirror = try SyncMirror(
            client: WebDAVClient(root: serverURL!, username: "test", password: testPassword), remotePath: remote,
            directory: home, deviceID: "iphone", manifestURL: home.appending(component: "manifest.json")
        )
        #expect(try await mirror.pull().isEmpty)
    }

    @Test func 连接失败后会重新上传() async throws {
        let phone = try Device(remote: remote, root: URL(string: "http://127.0.0.1:1/")!)
        phone.clipboard.copy("没传上去")
        await #expect(throws: URLError.self) { try await phone.sync.run() }
        let online = ClipboardAccess(root: serverURL!, username: "test", password: testPassword, remotePath: remote)
            .sync(clipboard: phone.clipboard, stateURL: phone.state)
        #expect(try await online.run() == .uploaded)
    }

    @Test func 键盘弹出期间持续互传() async throws {
        let phone = try Device(remote: remote), pc = try Device(remote: remote)
        // 服务器支持等待时，把检查间隔设得很长，只有及时通知才能收到。
        let waits = ProcessInfo.processInfo.environment["WEBDAV_WAITS"] != nil
        let retry = waits ? Duration.seconds(3600) : .milliseconds(200)
        // 定时检查的用时取决于服务器忙不忙，只确认能收到。
        let limit = waits ? Duration.seconds(2) : .seconds(10)
        let tasks = [phone, pc].map { device in Task { await device.sync.watch(retry: retry) { _ in } } }
        try await Task.sleep(for: .milliseconds(300))
        for text in ["一", "二", "三"] {
            phone.clipboard.copy(text)
            let elapsed = await pc.clipboard.wait(for: text)
            print("送达用时", elapsed.map { "\($0)" } ?? "超时")
            #expect(try #require(elapsed) < limit)
            pc.clipboard.copy("回复" + text)
            #expect(try #require(await phone.clipboard.wait(for: "回复" + text)) < limit)
        }
        // 收起键盘后要能立即结束，不能等到请求超时。
        let began = ContinuousClock.now
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
        #expect(began.duration(to: .now) < .seconds(1))
        #expect(phone.clipboard.reads == 3)
    }

    @Test func 重试上传时不再读取剪贴板() async throws {
        let phone = try Device(remote: remote, root: URL(string: "http://127.0.0.1:1/")!)
        phone.clipboard.copy("没传上去")
        let task = Task { await phone.sync.watch(retry: .milliseconds(20)) { _ in } }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        await task.value
        #expect(phone.clipboard.reads == 1)
    }
}
