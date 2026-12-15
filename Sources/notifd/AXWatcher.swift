import ApplicationServices
import AppKit
import Foundation

/// 实时触发器：监听 macOS 通知横幅的 AX 事件。
///
/// 关键事实（见 Research.md）：
/// - 横幅由 `com.apple.notificationcenterui`（NotificationCenter.app）承载，
///   **不是** UserNotificationCenter；
/// - 事件是内核推送（`AXObserver`），不是轮询；
/// - 横幅元素：`AXGroup` + subrole `AXNotificationCenterBanner`，
///   `AXIdentifier` 就是通知 ID（与本机 `record.uuid`、镜像 `AppNotificationIdentifier` 相同）；
/// - 内容只读子元素 `#title` / `#body`，不要去切 `AXDescription`。
final class AXWatcher {
    static let notificationCenterBundleId = "com.apple.notificationcenterui"

    struct Banner {
        var identifier: String
        var title: String?
        var body: String?
        var appName: String?
        var looksRemote: Bool
        var receivedAt: Date
        var descriptionText: String
    }

    var onBanner: ((Banner) -> Void)?

    private var observer: AXObserver?
    private var applicationElement: AXUIElement?
    private var registeredElements: [AXUIElement] = []
    private var recentIdentifiers: [String: Date] = [:]
    private var rescanTimer: Timer?

    func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue()
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// 启动监听。返回 false 表示权限缺失或目标进程不可用。
    @discardableResult
    func start() -> Bool {
        guard isTrusted(prompt: true) else {
            Log.error("缺少「辅助功能」权限：系统设置 → 隐私与安全性 → 辅助功能")
            return false
        }
        guard let pid = Self.notificationCenterPID() else {
            Log.error("找不到 \(Self.notificationCenterBundleId) 进程，监听未启动")
            return false
        }

        var created: AXObserver?
        let status = AXObserverCreate(pid, axObserverCallback, &created)
        guard status == .success, let created else {
            Log.error("AXObserverCreate 失败: \(status.rawValue)")
            return false
        }
        observer = created

        let application = AXUIElementCreateApplication(pid)
        applicationElement = application
        register(application, notifications: [
            kAXWindowCreatedNotification,
            "AXCreated",
            "AXLayoutChanged",
            kAXUIElementDestroyedNotification
        ])
        registerWindows()

        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(created), .defaultMode)

        // 新窗口可能没有事件可依，定时兜底补挂。
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            self?.registerWindows()
            self?.pruneRecent()
        }
        RunLoop.current.add(timer, forMode: .common)
        rescanTimer = timer

        Log.info("AX 监听已启动: NotificationCenter pid=\(pid)")
        return true
    }

    func stop() {
        rescanTimer?.invalidate()
        rescanTimer = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        registeredElements.removeAll()
    }

    // MARK: - 注册

    private func register(_ element: AXUIElement, notifications: [String]) {
        guard let observer else { return }
        for name in notifications {
            let result = AXObserverAddNotification(
                observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            if result != .success && result != .notificationAlreadyRegistered {
                Log.debug("AXObserverAddNotification(\(name)) 失败: \(result.rawValue)")
            }
        }
        if !registeredElements.contains(where: { CFEqual($0, element) }) {
            registeredElements.append(element)
        }
    }

    private func registerWindows() {
        guard let applicationElement else { return }
        guard let windows = attribute(applicationElement, kAXWindowsAttribute) as? [AXUIElement] else {
            return
        }
        for window in windows {
            register(window, notifications: [
                "AXCreated",
                "AXLayoutChanged",
                kAXUIElementDestroyedNotification
            ])
        }
    }

    // MARK: - 事件处理

    fileprivate func handle(element: AXUIElement, notification: String) {
        if notification == kAXWindowCreatedNotification as String {
            // 窗口元素本身出现，补挂它
            let role = string(element, kAXRoleAttribute)
            if role == "AXWindow" {
                register(element, notifications: [
                    "AXCreated",
                    "AXLayoutChanged",
                    kAXUIElementDestroyedNotification
                ])
            }
            return
        }

        guard notification == "AXLayoutChanged" || notification == "AXCreated"
                || notification == kAXValueChangedNotification as String else {
            return
        }

        let subrole = string(element, kAXSubroleAttribute)
        guard subrole == "AXNotificationCenterBanner" else { return }
        guard let banner = parseBanner(element) else { return }

        // 同一条通知可能触发多次 layout 变化，去重。
        if let last = recentIdentifiers[banner.identifier],
           Date().timeIntervalSince(last) < 2 {
            return
        }
        recentIdentifiers[banner.identifier] = Date()

        onBanner?(banner)
    }

    private func parseBanner(_ element: AXUIElement) -> Banner? {
        let rawIdentifier = string(element, kAXIdentifierAttribute)
        guard !rawIdentifier.isEmpty else {
            return nil
        }
        let description = string(element, kAXDescriptionAttribute)

        var title: String?
        var body: String?
        if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
            for child in children {
                guard string(child, kAXRoleAttribute) == "AXStaticText" else { continue }
                switch string(child, kAXIdentifierAttribute) {
                case "title": title = string(child, kAXValueAttribute)
                case "body": body = string(child, kAXValueAttribute)
                case "subtitle": _ = string(child, kAXValueAttribute)  // 暂不采集
                default: break
                }
            }
        }

        // 镜像通知的 AXDescription 尾部会带「，来自iPhone」。
        let looksRemote = description.contains("来自iPhone")

        return Banner(
            identifier: Identifiers.normalize(rawIdentifier),
            title: title,
            body: body,
            appName: appName(from: description, title: title),
            looksRemote: looksRemote,
            receivedAt: Date(),
            descriptionText: description
        )
    }

    /// 从 `AXDescription` 前缀推断 App 显示名。
    ///
    /// 本机格式：`<App 显示名> <title>, <subtitle?>, <body>`
    /// 镜像格式：`<App 显示名>，<title>, <body>，来自iPhone`
    /// 因此用 title 做锚点，取它前面那段并去掉分隔符（空格 / 全角逗号）。
    private func appName(from description: String, title: String?) -> String? {
        guard !description.isEmpty else { return nil }
        guard let title, !title.isEmpty, let range = description.range(of: title) else {
            return nil
        }
        var prefix = String(description[description.startIndex..<range.lowerBound])
        while let last = prefix.last, last == " " || last == "，" || last == "," || last == "\n" {
            prefix.removeLast()
        }
        return prefix.isEmpty ? nil : prefix
    }

    private func pruneRecent() {
        let cutoff = Date().addingTimeInterval(-60)
        recentIdentifiers = recentIdentifiers.filter { $0.value > cutoff }
    }

    // MARK: - AX 取值

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    private func string(_ element: AXUIElement, _ name: String) -> String {
        (attribute(element, name) as? String) ?? ""
    }

    private static func notificationCenterPID() -> pid_t? {
        if let app = NSRunningApplication
            .runningApplications(withBundleIdentifier: notificationCenterBundleId).first {
            return app.processIdentifier
        }
        // 兜底：按可执行文件路径找（进程名会被本地化成「通知中心」）
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-f", "NotificationCenter.app/Contents/MacOS/NotificationCenter"]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""
        let pid = output.split(separator: "\n").first.flatMap { pid_t($0) }
        return pid
    }
}

/// 注意：C 回调不能捕获上下文，`refcon` 里存的是 `AXWatcher` 的裸指针。
private let axObserverCallback: AXObserverCallback = { _, element, notification, refcon in
    guard let refcon else { return }
    let watcher = Unmanaged<AXWatcher>.fromOpaque(refcon).takeUnretainedValue()
    watcher.handle(element: element, notification: notification as String)
}
