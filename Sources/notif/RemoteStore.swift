import Foundation

/// iPhone 镜像通知来源：UserNotifications 的「remote」存储。
///
/// 根目录：
/// `~/Library/Group Containers/group.com.apple.UserNotifications/Library/UserNotifications/Remote/default`
///
/// - `Library.plist`：iOS bundle id → SectionUUID 的索引（NSKeyedArchiver）
/// - `<SectionUUID>/DeliveredNotifications.plist`：已送达未清除的通知（累积列表）
/// - `<SectionUUID>/AttachmentsList.plist` + `Attachments/`：附件（只存路径）
/// - `RemoteDeviceInfo.plist`：配对设备 UUID
final class RemoteStore {
    static let defaultRoot = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent(
            "Library/Group Containers/group.com.apple.UserNotifications/Library/UserNotifications/Remote/default",
            isDirectory: true)

    struct Notification {
        var identifier: String
        var bundleId: String
        var title: String?
        var body: String?
        var createdAt: Date?
        var category: String?
        var interruptionLevel: Int?
        var trigger: String?
        var sound: String?
        var attachments: [String]
        var rawJSON: String?
    }

    let root: URL
    /// 收集器（AX 补全）与对账线程都会访问；缓存需加锁。
    private let lock = NSRecursiveLock()
    private var libraryCache: (stamp: String, map: [String: String])?
    /// bundleId → 该 section 的解析缓存
    private var sectionCache: [String: (stamp: String, items: [Notification])]

    init(root: URL = RemoteStore.defaultRoot) {
        self.root = root
        self.sectionCache = [:]
    }

    var isAvailable: Bool {
        FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Library.plist").path)
    }

    // MARK: - 索引

    /// 配对设备 UUID（= iPhone 镜像的配对设备），用于自检。
    func deviceIdentifier() -> String? {
        let url = root.appendingPathComponent("RemoteDeviceInfo.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any] else { return nil }
        return dict["RemoteDeviceIdentifier"] as? String
    }

    /// `Library.plist`：bundle id → SectionUUID。按 mtime+size 缓存。
    func library() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        let url = root.appendingPathComponent("Library.plist")
        let stamp = FileStamp.of(url)
        if let cache = libraryCache, cache.stamp == stamp { return cache.map }
        guard let decoded = try? KeyedArchive.decode(contentsOf: url),
              let dict = decoded as? [String: Any] else {
            Log.warn("Library.plist 解析失败: \(url.path)")
            libraryCache = (stamp, [:])
            return [:]
        }
        var map: [String: String] = [:]
        for (bundleId, value) in dict {
            if let uuid = KeyedArchive.string(value) { map[bundleId] = uuid }
        }
        libraryCache = (stamp, map)
        return map
    }

    func deliveredURL(bundleId: String) -> URL? {
        guard let uuid = library()[bundleId] else { return nil }
        let url = root.appendingPathComponent(uuid)
            .appendingPathComponent("DeliveredNotifications.plist")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - 读取

    /// 某个 section 的通知列表（累积，未清除的都在）。
    func notifications(bundleId: String) -> [Notification] {
        lock.lock()
        defer { lock.unlock() }
        guard let url = deliveredURL(bundleId: bundleId) else { return [] }
        let stamp = FileStamp.of(url)
        if let cache = sectionCache[bundleId], cache.stamp == stamp { return cache.items }
        let items = parseDelivered(url: url, bundleId: bundleId)
        sectionCache[bundleId] = (stamp, items)
        return items
    }

    /// 按通知 ID 在所有 section 里查找（AX 事件之后用它补全）。
    func lookup(identifier: String) -> Notification? {
        lock.lock()
        defer { lock.unlock() }
        let normalized = Identifiers.normalize(identifier)
        for bundleId in library().keys {
            for item in notifications(bundleId: bundleId)
            where Identifiers.normalize(item.identifier) == normalized {
                return item
            }
        }
        return nil
    }

    /// 对账用：返回「文件发生变化」的 bundleId 列表。
    func changedSections() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        var changed: [String] = []
        for (bundleId, _) in library() {
            guard let url = deliveredURL(bundleId: bundleId) else { continue }
            let stamp = FileStamp.of(url)
            if sectionCache[bundleId]?.stamp != stamp { changed.append(bundleId) }
        }
        return changed
    }

    /// 所有当前存在 DeliveredNotifications.plist 的 bundleId。
    func existingSections() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return library().keys.filter { deliveredURL(bundleId: $0) != nil }
    }

    // MARK: - 解析

    private func parseDelivered(url: URL, bundleId: String) -> [Notification] {
        guard let decoded = try? KeyedArchive.decode(contentsOf: url) else {
            Log.warn("DeliveredNotifications 解析失败: \(url.path)")
            return []
        }
        // 无内容时是只有 $null 的空归档 → 解出 NSNull 或空数组
        guard let list = decoded as? [Any] else { return [] }
        let attachments = attachments(bundleId: bundleId)

        var out: [Notification] = []
        for element in list {
            guard let item = element as? [String: Any] else { continue }
            guard let identifier = KeyedArchive.string(item["AppNotificationIdentifier"]) else {
                continue
            }
            var createdAt: Date?
            if let dateWrapper = item["AppNotificationCreationDate"],
               let time = KeyedArchive.double(dateWrapper) {
                createdAt = Time.fromAppleEpoch(time)
            }
            let rawJSON: String?
            if let data = try? JSONSerialization.data(
                    withJSONObject: sanitize(item), options: [.sortedKeys]) {
                rawJSON = String(data: data, encoding: .utf8)
            } else {
                rawJSON = nil
            }
            out.append(Notification(
                identifier: Identifiers.normalize(identifier),
                bundleId: bundleId,
                title: KeyedArchive.string(item["AppNotificationTitle"]),
                body: KeyedArchive.string(item["AppNotificationMessage"]),
                createdAt: createdAt,
                category: KeyedArchive.string(item["SBSPushStoreNotificationCategoryKey"]),
                interruptionLevel: KeyedArchive.int(item["InterruptionLevel"]),
                trigger: KeyedArchive.string(item["UNNotificationTriggerType"]),
                sound: KeyedArchive.string(item["ToneFileName"]),
                attachments: attachments,
                rawJSON: rawJSON
            ))
        }
        return out
    }

    /// 附件路径。
    ///
    /// 已知限制：系统在 `AttachmentsList.plist` 里是按 URL 记录的，
    /// 没有「这条通知有哪些附件」的直接归属关系，因此这里按 **section 级** 取路径。
    /// 按 Design.md 的约定，只存路径，不复制实体。
    private func attachments(bundleId: String) -> [String] {
        guard let uuid = library()[bundleId] else { return [] }
        let sectionDir = root.appendingPathComponent(uuid)
        let listURL = sectionDir.appendingPathComponent("AttachmentsList.plist")
        var paths: [String] = []

        if let decoded = try? KeyedArchive.decode(contentsOf: listURL),
           let dict = decoded as? [String: Any] {
            for value in dict.values where (value as? String)?.hasPrefix("file://") == true {
                if let path = URL(string: value as! String)?.path,
                   FileManager.default.fileExists(atPath: path) {
                    paths.append(path)
                }
            }
            for key in dict.keys where key.hasPrefix("file://") {
                if let path = URL(string: key)?.path,
                   FileManager.default.fileExists(atPath: path) {
                    paths.append(path)
                }
            }
        }

        if paths.isEmpty {
            let dir = sectionDir.appendingPathComponent("Attachments")
            if let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                paths = files.map { dir.appendingPathComponent($0).path }
            }
        }
        return Array(Set(paths)).sorted()
    }

    /// 把归档里解出来的任意对象转成 JSON 可序列化的值。
    ///
    /// 归档里除了字符串/数字/数组/字典，还可能混入 Data、Date、URL、UUID 等
    /// 类型；直接交给 JSONSerialization 会抛 NSInvalidArgumentException 崩溃。
    private func sanitize(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]:
            return dict.mapValues { sanitize($0) }
        case let array as [Any]:
            return array.map { sanitize($0) }
        case let date as Date:
            return date.timeIntervalSince1970
        case let data as Data:
            return data.base64EncodedString()
        case let url as URL:
            return url.absoluteString
        case let uuid as UUID:
            return uuid.uuidString
        case is NSNull:
            return NSNull()
        case let string as String:
            return string
        case let number as NSNumber:
            return number
        case is Bool:
            return value
        default:
            // 其余类型一律降级为描述字符串，保证一定能写 JSON。
            return String(describing: value)
        }
    }
}

/// 文件指纹（mtime + size），用于「只在变化时重解析」。
struct FileStamp {
    let value: String

    static func of(_ url: URL) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber else {
            return "missing"
        }
        return "\(Int(modified.timeIntervalSince1970 * 1000))-\(size.intValue)"
    }
}
