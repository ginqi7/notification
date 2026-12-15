import Foundation

/// `NSKeyedArchiver` 归档的最小解引用器。
///
/// 用 `BPlist` 拿到 `$objects`（其中 UID 是 `BPlist.UIDRef`），
/// 再按 UID 索引递归解开成普通 Swift 值。
///
/// 说明：系统里的 `DeliveredNotifications.plist` / `Library.plist` / `AttachmentsList.plist`
/// 都是这类归档，而 `NSKeyedUnarchiver` 需要的私有类在本进程里不存在，
/// 直接反序列化会失败，所以只能自己解。
enum KeyedArchive {
    enum Failure: Error, CustomStringConvertible {
        case malformed(String)

        var description: String {
            switch self {
            case .malformed(let s): return "归档结构异常: \(s)"
            }
        }
    }

    /// 解析归档文件，返回完全解引用后的普通值（字典 / 数组 / 字符串 / 数字 / Date）。
    static func decode(contentsOf url: URL) throws -> Any {
        let plist = try BPlist.parse(contentsOf: url)
        guard let root = plist as? [String: Any],
              let objects = root["$objects"] as? [Any],
              let top = root["$top"] as? [String: Any] else {
            throw Failure.malformed("缺少 $objects / $top: \(url.lastPathComponent)")
        }
        var resolver = Resolver(objects: objects)
        if top.count == 1, let only = top.values.first {
            return try resolver.resolve(only)
        }
        var out: [String: Any] = [:]
        for (key, value) in top {
            out[key] = try resolver.resolve(value)
        }
        return out
    }

    // MARK: - 取值便捷方法

    static func string(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        case is NSNull, nil: return nil
        default: return nil
        }
    }

    static func int(_ value: Any?) -> Int? {
        switch value {
        case let n as Int: return n
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s)
        default: return nil
        }
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let d as Double: return d
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s)
        default: return nil
        }
    }

    // MARK: - 解引用

    private struct Resolver {
        let objects: [Any]
        private var budget = 200_000
        private let maxDepth = 64

        init(objects: [Any]) {
            self.objects = objects
        }

        mutating func resolve(_ value: Any) throws -> Any {
            try resolve(value, depth: 0)
        }

        private mutating func resolve(_ value: Any, depth: Int) throws -> Any {
            budget -= 1
            guard depth < maxDepth, budget > 0 else {
                throw Failure.malformed("嵌套过深或对象过多")
            }

            switch value {
            case let uid as BPlist.UIDRef:
                guard uid.index >= 0, uid.index < objects.count else {
                    throw Failure.malformed("UID 越界: \(uid.index)")
                }
                if uid.index == 0 { return NSNull() }  // "$null"
                return try resolve(objects[uid.index], depth: depth + 1)

            case let dict as [String: Any]:
                // 纯 UID 包装：{"CF$UID": n}（XML 转换时可能出现）
                if dict.count == 1, let raw = dict["CF$UID"], let index = KeyedArchive.int(raw) {
                    guard index >= 0, index < objects.count else {
                        throw Failure.malformed("UID 越界: \(index)")
                    }
                    if index == 0 { return NSNull() }
                    return try resolve(objects[index], depth: depth + 1)
                }
                // NSDate / 标量包装
                if dict.count <= 2, let time = dict["NS.time"] {
                    return try resolve(time, depth: depth + 1)
                }
                // 类名标记
                if let classname = dict["$classname"] {
                    return KeyedArchive.string(classname) ?? ""
                }
                // NSDictionary → [key: value]
                if let keys = dict["NS.keys"] as? [Any] {
                    let values = (dict["NS.objects"] as? [Any]) ?? []
                    var out: [String: Any] = [:]
                    for (keyRef, valueRef) in zip(keys, values) {
                        let key = try resolve(keyRef, depth: depth + 1)
                        let resolved = try resolve(valueRef, depth: depth + 1)
                        out[KeyedArchive.string(key) ?? String(describing: key)] = resolved
                    }
                    return out
                }
                // NSArray → [value]
                if let values = dict["NS.objects"] as? [Any] {
                    var out: [Any] = []
                    out.reserveCapacity(values.count)
                    for item in values {
                        out.append(try resolve(item, depth: depth + 1))
                    }
                    return out
                }
                // NSURL
                if let relative = dict["NS.relative"] {
                    return try resolve(relative, depth: depth + 1)
                }
                // 普通记录
                var out: [String: Any] = [:]
                for (key, raw) in dict where key != "$class" {
                    out[key] = try resolve(raw, depth: depth + 1)
                }
                return out

            case let array as [Any]:
                var out: [Any] = []
                out.reserveCapacity(array.count)
                for item in array {
                    out.append(try resolve(item, depth: depth + 1))
                }
                return out

            case let string as String where string == "$null":
                return NSNull()

            default:
                return value
            }
        }
    }
}
