import Foundation
import SQLite3

/// 本机通知来源：`usernoted` 的 SQLite 库（只读）。
///
/// 路径：`~/Library/Group Containers/group.com.apple.usernoted/db2/db`
/// 正文在 `record.data` 这个 binary plist 的 `req` 子字典里。
final class LocalStore {
    static let defaultPath = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent(
            "Library/Group Containers/group.com.apple.usernoted/db2/db").path

    struct Notification {
        var recId: Int64
        var identifier: String
        var bundleId: String
        var title: String?
        var subtitle: String?
        var body: String?
        var createdAt: Date?
        var category: String?
        var interruptionLevel: Int?
        var style: Int?
        var rawJSON: String?
    }

    private var handle: OpaquePointer?
    private let path: String

    init?(path: String = LocalStore.defaultPath) {
        self.path = path
        guard FileManager.default.isReadableFile(atPath: path) else {
            Log.error("读不到本机通知库: \(path)")
            return nil
        }
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              handle != nil else {
            Log.error("打开本机通知库失败: \(path)")
            return nil
        }
        sqlite3_busy_timeout(handle, 3_000)
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    // MARK: - 查询

    /// 按通知 ID 精确查（ID 来自 AX 横幅或镜像存储）。
    func notification(identifier: String) -> Notification? {
        guard let hex = Identifiers.hexString(identifier) else { return nil }
        let sql = """
        SELECT r.rec_id, a.identifier, r.data
        FROM record r JOIN app a ON a.app_id = r.app_id
        WHERE upper(hex(r.uuid)) = ?
        LIMIT 1
        """
        return query(sql, args: [hex]).first
    }

    /// 对账用：按 rec_id 水位取增量。
    func notifications(afterRecId watermark: Int64, limit: Int = 2_000) -> [Notification] {
        let sql = """
        SELECT r.rec_id, a.identifier, r.data
        FROM record r JOIN app a ON a.app_id = r.app_id
        WHERE r.rec_id > ?
        ORDER BY r.rec_id ASC
        LIMIT ?
        """
        return query(sql, args: [String(watermark), String(limit)])
    }

    func maxRecId() -> Int64 {
        let sql = "SELECT COALESCE(MAX(rec_id), 0) FROM record"
        guard let statement = try? prepare(sql) else { return 0 }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(statement, 0)
    }

    // MARK: - 解析 record.data

    private func query(_ sql: String, args: [String]) -> [Notification] {
        guard let statement = try? prepare(sql) else { return [] }
        defer { sqlite3_finalize(statement) }
        for (index, arg) in args.enumerated() {
            if let number = Int64(arg) {
                sqlite3_bind_int64(statement, Int32(index + 1), number)
            } else {
                sqlite3_bind_text(statement, Int32(index + 1), arg, -1, SQLITE_TRANSIENT_LOCAL)
            }
        }

        var out: [Notification] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let recId = sqlite3_column_int64(statement, 0)
            let bundleId = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            guard let blob = sqlite3_column_blob(statement, 2) else { continue }
            let length = Int(sqlite3_column_bytes(statement, 2))
            let data = Data(bytes: blob, count: length)
            if let parsed = parse(recId: recId, bundleId: bundleId, data: data) {
                out.append(parsed)
            }
        }
        return out
    }

    private func parse(recId: Int64, bundleId: String, data: Data) -> Notification? {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: &format),
              let dict = plist as? [String: Any] else {
            Log.debug("record \(recId) 的 data 不是 plist，跳过")
            return nil
        }

        // record.data 里自带 uuid；与 SQL 列一致，但以 plist 为准更稳。
        var identifier: String?
        if let raw = dict["uuid"] as? Data {
            identifier = Identifiers.fromBytes([UInt8](raw))
        }
        if identifier == nil, let raw = dict["uuid"] as? String {
            identifier = Identifiers.normalize(raw)
        }
        guard let identifier else {
            Log.debug("record \(recId) 缺 uuid，跳过")
            return nil
        }

        let request = dict["req"] as? [String: Any] ?? [:]
        let category = (request["scat"] as? [String: Any])?["id"] as? String

        var createdAt: Date?
        if let date = dict["date"] as? Double {
            createdAt = Time.fromAppleEpoch(date)
        }

        let interruption: Int?
        switch dict["intl"] {
        case let b as Bool: interruption = b ? 1 : 0
        case let n as NSNumber: interruption = n.intValue
        default: interruption = nil
        }

        let rawJSON: String?
        if let requestData = try? JSONSerialization.data(
                withJSONObject: sanitize(request), options: [.sortedKeys]) {
            rawJSON = String(data: requestData, encoding: .utf8)
        } else {
            rawJSON = nil
        }

        return Notification(
            recId: recId,
            identifier: identifier,
            bundleId: bundleId,
            title: request["titl"] as? String,
            subtitle: request["subt"] as? String,
            body: request["body"] as? String,
            createdAt: createdAt,
            category: category,
            interruptionLevel: interruption,
            style: dict["styl"] as? Int,
            rawJSON: rawJSON
        )
    }

    /// JSON 序列化前把 plist 里的 Data/Date 等转成可表示的类型。
    private func sanitize(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]:
            return dict.mapValues { sanitize($0) }
        case let array as [Any]:
            return array.map { sanitize($0) }
        case let data as Data:
            return data.map { String(format: "%02x", $0) }.joined()
        case let date as Date:
            return date.timeIntervalSince1970
        default:
            return value
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw Database.Failure.sql(String(cString: sqlite3_errmsg(handle)))
        }
        return statement
    }
}

private let SQLITE_TRANSIENT_LOCAL = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
