import Foundation
import SQLite3

/// 本项目自己的 SQLite 库。
final class Database {
    enum Failure: Error, CustomStringConvertible {
        case open(String)
        case sql(String)

        var description: String {
            switch self {
            case .open(let s): return "打开数据库失败: \(s)"
            case .sql(let s): return "SQL 失败: \(s)"
            }
        }
    }

    private var handle: OpaquePointer?

    init(path: String) throws {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, handle != nil else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            throw Failure.open(message)
        }
        sqlite3_busy_timeout(handle, 5_000)
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA synchronous=NORMAL;")
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    // MARK: - Schema

    /// 见 Design.md 第 5 节。
    func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS notifications (
            id                 INTEGER PRIMARY KEY AUTOINCREMENT,
            identifier         TEXT NOT NULL UNIQUE,
            source             TEXT NOT NULL,
            origin             TEXT NOT NULL,
            verified           INTEGER NOT NULL DEFAULT 0,
            bundle_id          TEXT,
            app_name           TEXT,
            title              TEXT,
            subtitle           TEXT,
            body               TEXT,
            category           TEXT,
            interruption_level INTEGER,
            created_at         REAL,
            received_at        REAL,
            attachments        TEXT,
            raw                TEXT,
            inserted_at        REAL NOT NULL,
            updated_at         REAL NOT NULL
        );
        """)
        try exec("CREATE INDEX IF NOT EXISTS idx_notifications_created ON notifications(created_at DESC);")
        try exec("CREATE INDEX IF NOT EXISTS idx_notifications_pending ON notifications(verified, source);")
        try exec("CREATE INDEX IF NOT EXISTS idx_notifications_bundle ON notifications(bundle_id);")
        try exec("""
        CREATE TABLE IF NOT EXISTS state (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """)
        // 从 AX 横幅学到的 bundle_id → App 显示名（iOS 侧 bundle id 在本机查不到名字）
        try exec("""
        CREATE TABLE IF NOT EXISTS app_names (
            bundle_id  TEXT PRIMARY KEY,
            name       TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
    }

    // MARK: - 写入

    /// 幂等写入：`provisional`（ax_only）之后被存储补全时，同一行升级为 `verified`。
    func upsert(_ record: NotificationRecord) throws {
        let now = Date().timeIntervalSince1970
        let attachments = record.attachments.flatMap { list -> String? in
            guard !list.isEmpty else { return nil }
            guard let data = try? JSONSerialization.data(withJSONObject: list) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        let sql = """
        INSERT INTO notifications
            (identifier, source, origin, verified, bundle_id, app_name, title, subtitle, body,
             category, interruption_level, created_at, received_at, attachments, raw,
             inserted_at, updated_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(identifier) DO UPDATE SET
            source             = excluded.source,
            origin             = excluded.origin,
            verified           = excluded.verified,
            bundle_id          = COALESCE(excluded.bundle_id, notifications.bundle_id),
            app_name           = COALESCE(excluded.app_name, notifications.app_name),
            title              = COALESCE(excluded.title, notifications.title),
            subtitle           = COALESCE(excluded.subtitle, notifications.subtitle),
            body               = COALESCE(excluded.body, notifications.body),
            category           = COALESCE(excluded.category, notifications.category),
            interruption_level = COALESCE(excluded.interruption_level, notifications.interruption_level),
            created_at         = COALESCE(excluded.created_at, notifications.created_at),
            attachments        = COALESCE(excluded.attachments, notifications.attachments),
            raw                = COALESCE(excluded.raw, notifications.raw),
            updated_at         = excluded.updated_at
        WHERE excluded.verified >= notifications.verified
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }

        bind(statement, 1, record.identifier)
        bind(statement, 2, record.source.rawValue)
        bind(statement, 3, record.origin.rawValue)
        sqlite3_bind_int(statement, 4, record.verified ? 1 : 0)
        bind(statement, 5, record.bundleId)
        bind(statement, 6, record.appName)
        bind(statement, 7, record.title)
        bind(statement, 8, record.subtitle)
        bind(statement, 9, record.body)
        bind(statement, 10, record.category)
        if let level = record.interruptionLevel {
            sqlite3_bind_int(statement, 11, Int32(level))
        } else {
            sqlite3_bind_null(statement, 11)
        }
        if let createdAt = record.createdAt {
            sqlite3_bind_double(statement, 12, createdAt.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(statement, 12)
        }
        sqlite3_bind_double(statement, 13, record.receivedAt.timeIntervalSince1970)
        bind(statement, 14, attachments)
        bind(statement, 15, record.raw)
        sqlite3_bind_double(statement, 16, now)
        sqlite3_bind_double(statement, 17, now)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw Failure.sql(String(cString: sqlite3_errmsg(handle)))
        }
    }

    // MARK: - 查询

    func state(_ key: String) -> String? {
        guard let statement = try? prepare("SELECT value FROM state WHERE key = ?") else { return nil }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, key)
        guard sqlite3_step(statement) == SQLITE_ROW, let cString = sqlite3_column_text(statement, 0) else {
            return nil
        }
        return String(cString: cString)
    }

    func setState(_ key: String, _ value: String) throws {
        let statement = try prepare("""
        INSERT INTO state(key, value) VALUES(?,?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value
        """)
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, key)
        bind(statement, 2, value)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw Failure.sql(String(cString: sqlite3_errmsg(handle)))
        }
    }

    // MARK: - App 显示名

    func learnedAppName(bundleId: String) -> String? {
        guard let statement = try? prepare("SELECT name FROM app_names WHERE bundle_id = ?") else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, bundleId)
        guard sqlite3_step(statement) == SQLITE_ROW, let cString = sqlite3_column_text(statement, 0) else {
            return nil
        }
        return String(cString: cString)
    }

    func rememberAppName(_ name: String, bundleId: String) {
        guard !name.isEmpty, !bundleId.isEmpty else { return }
        guard let statement = try? prepare("""
        INSERT INTO app_names(bundle_id, name, updated_at) VALUES(?,?,?)
        ON CONFLICT(bundle_id) DO UPDATE SET name = excluded.name, updated_at = excluded.updated_at
        WHERE app_names.name <> excluded.name
        """) else { return }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, bundleId)
        bind(statement, 2, name)
        sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
        _ = sqlite3_step(statement)
    }

    /// 把库里已有的 app_name 沉淀进 app_names（历史数据也能被后续导入复用）。
    func seedAppNamesFromRows() {
        try? exec("""
        INSERT INTO app_names(bundle_id, name, updated_at)
        SELECT bundle_id, MAX(app_name), strftime('%s','now')
        FROM notifications
        WHERE app_name IS NOT NULL AND app_name <> '' AND bundle_id IS NOT NULL
        GROUP BY bundle_id
        ON CONFLICT(bundle_id) DO NOTHING
        """)
    }

    /// 还没有显示名的 bundle id（用于历史回填）。
    func bundleIdsWithoutAppName() -> [String] {
        guard let statement = try? prepare("""
        SELECT DISTINCT bundle_id FROM notifications
        WHERE (app_name IS NULL OR app_name = '') AND bundle_id IS NOT NULL AND bundle_id <> ''
        """) else { return [] }
        defer { sqlite3_finalize(statement) }
        var out: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let cString = sqlite3_column_text(statement, 0) {
                out.append(String(cString: cString))
            }
        }
        return out
    }

    /// 学到新名字后，把该 bundle 下旧名字一并统一（AX 名是用户真正看到的）。
    @discardableResult
    func renameBundle(bundleId: String, name: String) -> Int {
        guard !name.isEmpty, !bundleId.isEmpty else { return 0 }
        guard let statement = try? prepare("""
        UPDATE notifications SET app_name = ?, updated_at = ?
        WHERE bundle_id = ? AND (app_name IS NULL OR app_name <> ?)
        """) else { return 0 }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, name)
        sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
        bind(statement, 3, bundleId)
        bind(statement, 4, name)
        guard sqlite3_step(statement) == SQLITE_DONE else { return 0 }
        return Int(sqlite3_changes(handle))
    }

    @discardableResult
    func fillAppName(_ name: String, bundleId: String) -> Int {
        guard !name.isEmpty, !bundleId.isEmpty else { return 0 }
        guard let statement = try? prepare("""
        UPDATE notifications SET app_name = ?, updated_at = ?
        WHERE bundle_id = ? AND (app_name IS NULL OR app_name = '')
        """) else { return 0 }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, name)
        sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
        bind(statement, 3, bundleId)
        guard sqlite3_step(statement) == SQLITE_DONE else { return 0 }
        return Int(sqlite3_changes(handle))
    }

    func isVerified(identifier: String) -> Bool {
        guard let statement = try? prepare("SELECT verified FROM notifications WHERE identifier = ?") else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, identifier)
        return sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 1
    }

    /// 还没有被存储补全的记录（用于对账时重试补全）。
    func pendingIdentifiers(limit: Int = 200) -> [(identifier: String, source: NotificationSource)] {
        guard let statement = try? prepare("""
        SELECT identifier, source FROM notifications
        WHERE verified = 0 ORDER BY id DESC LIMIT ?
        """) else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(limit))
        var out: [(String, NotificationSource)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let cIdentifier = sqlite3_column_text(statement, 0) else { continue }
            let sourceString = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            out.append((String(cString: cIdentifier),
                        NotificationSource(rawValue: sourceString) ?? .local))
        }
        return out
    }

    private static let selectColumns = """
    identifier, source, origin, verified, app_name, bundle_id, title, subtitle, body,
    category, interruption_level, created_at, received_at, attachments, raw
    """

    /// 最近 N 条（倒序），保留原始类型（时间戳为 Unix 秒）。
    func recent(limit: Int) -> [StoredNotification] {
        let sql = """
        SELECT \(Self.selectColumns)
        FROM notifications ORDER BY COALESCE(created_at, received_at) DESC LIMIT ?
        """
        guard let statement = try? prepare(sql) else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(limit))

        var rows: [StoredNotification] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(readRow(statement))
        }
        return rows
    }

    /// 按通知 ID 取一条（大小写不敏感）。
    func find(identifier: String) -> StoredNotification? {
        let sql = """
        SELECT \(Self.selectColumns)
        FROM notifications WHERE identifier = ?1 COLLATE NOCASE LIMIT 1
        """
        guard let statement = try? prepare(sql) else { return nil }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, identifier)
        return sqlite3_step(statement) == SQLITE_ROW ? readRow(statement) : nil
    }

    /// 按 App 搜索：bundle_id 或显示名做子串匹配（大小写不敏感）。
    func search(app keyword: String, limit: Int) -> [StoredNotification] {
        let sql = """
        SELECT \(Self.selectColumns)
        FROM notifications
        WHERE bundle_id LIKE ? COLLATE NOCASE
           OR app_name LIKE ? COLLATE NOCASE
        ORDER BY COALESCE(created_at, received_at) DESC
        LIMIT ?
        """
        guard let statement = try? prepare(sql) else { return [] }
        defer { sqlite3_finalize(statement) }
        let pattern = "%\(keyword)%"
        bind(statement, 1, pattern)
        bind(statement, 2, pattern)
        sqlite3_bind_int(statement, 3, Int32(limit))

        var rows: [StoredNotification] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(readRow(statement))
        }
        return rows
    }

    /// 库里出现过的 App 及通知条数（`search` 不带参数时用来发现有哪些 App）。
    func appSummary(limit: Int = 100) -> [AppSummary] {
        let sql = """
        SELECT COALESCE(bundle_id, ''), COALESCE(app_name, ''), COUNT(*)
        FROM notifications
        GROUP BY COALESCE(bundle_id, ''), COALESCE(app_name, '')
        ORDER BY COUNT(*) DESC
        LIMIT ?
        """
        guard let statement = try? prepare(sql) else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(limit))

        var out: [AppSummary] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let bundleId = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
            let appName = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            out.append(AppSummary(
                bundleId: bundleId.isEmpty ? nil : bundleId,
                appName: appName.isEmpty ? nil : appName,
                count: Int(sqlite3_column_int(statement, 2))
            ))
        }
        return out
    }

    private func readRow(_ statement: OpaquePointer) -> StoredNotification {
        func text(_ index: Int32) -> String? {
            sqlite3_column_text(statement, index).map { String(cString: $0) }
        }

        var row = StoredNotification(
            identifier: text(0) ?? "",
            source: text(1) ?? "",
            origin: text(2) ?? "",
            verified: sqlite3_column_int(statement, 3) == 1,
            appName: text(4),
            bundleId: text(5),
            title: text(6),
            subtitle: text(7),
            body: text(8),
            category: text(9)
        )
        if sqlite3_column_type(statement, 10) != SQLITE_NULL {
            row.interruptionLevel = Int(sqlite3_column_int(statement, 10))
        }
        if sqlite3_column_type(statement, 11) != SQLITE_NULL {
            row.createdAt = sqlite3_column_double(statement, 11)
        }
        if sqlite3_column_type(statement, 12) != SQLITE_NULL {
            row.receivedAt = sqlite3_column_double(statement, 12)
        }
        if let attachmentsJSON = text(13),
           let data = attachmentsJSON.data(using: .utf8),
           let list = try? JSONSerialization.jsonObject(with: data) as? [String] {
            row.attachments = list
        }
        row.raw = text(14)
        return row
    }

    func count() -> Int {
        guard let statement = try? prepare("SELECT COUNT(*) FROM notifications") else { return 0 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int(statement, 0)) : 0
    }

    // MARK: - 底层

    private func exec(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? "unknown"
            if let errorPointer { sqlite3_free(errorPointer) }
            throw Failure.sql(message)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw Failure.sql(String(cString: sqlite3_errmsg(handle)))
        }
        return statement
    }

    private func bind(_ statement: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 库里的 App 汇总（`search` 无参时输出）。
struct AppSummary {
    var bundleId: String?
    var appName: String?
    var count: Int
}

/// 从库里读出来的一条通知（用于 `list` / `get` / `search` 输出）。
struct StoredNotification {
    var identifier: String
    var source: String
    var origin: String
    var verified: Bool
    var appName: String?
    var bundleId: String?
    var title: String?
    var subtitle: String?
    var body: String?
    var category: String?
    var interruptionLevel: Int?
    var createdAt: Double?
    var receivedAt: Double?
    var attachments: [String] = []
    var raw: String?
}
