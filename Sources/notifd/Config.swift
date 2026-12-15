import Foundation

/// 运行配置。默认值即 Design.md 里的约定。
///
/// 配置文件默认位于 `~/Library/Application Support/notifd/config.json`，
/// 每次对账周期都会重新读取，因此改配置不需要重启进程。
struct Config {
    /// 对账轮询间隔（秒）。默认 60s，可配置。
    var reconcileInterval: TimeInterval = 60
    /// 本项目自己的 SQLite 数据库路径。
    var dbPath: String = Config.defaultSupportDir
        .appendingPathComponent("notifications.sqlite3").path
    /// 附件策略：只存路径（当前唯一实现）。
    var attachments: String = "paths_only"
    /// 日志级别：debug / info / warn / error
    var logLevel: String = "info"
    /// AX 事件后，为补全内容而重试的次数与间隔。
    var completionRetries: Int = 6
    var completionRetryDelay: TimeInterval = 1.5

    static var defaultSupportDir: URL {
        FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/notifd", isDirectory: true)
    }

    static var defaultConfigURL: URL {
        defaultSupportDir.appendingPathComponent("config.json")
    }

    static func load() -> Config {
        var config = Config()
        let url = defaultConfigURL
        guard let data = try? Data(contentsOf: url) else { return config }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            Log.warn("config.json 解析失败，使用默认配置: \(url.path)")
            return config
        }
        if let v = json["reconcile_interval"] as? Double { config.reconcileInterval = max(1, v) }
        if let v = json["reconcile_interval"] as? Int { config.reconcileInterval = TimeInterval(max(1, v)) }
        if let v = json["db_path"] as? String {
            config.dbPath = (v as NSString).expandingTildeInPath
        }
        if let v = json["attachments"] as? String { config.attachments = v }
        if let v = json["log_level"] as? String { config.logLevel = v }
        if let v = json["completion_retries"] as? Int { config.completionRetries = max(0, v) }
        if let v = json["completion_retry_delay"] as? Double {
            config.completionRetryDelay = max(0.2, v)
        }
        Log.level = logLevel(from: config.logLevel)
        return config
    }

    static func logLevel(from s: String) -> Log.Level {
        switch s.lowercased() {
        case "debug": return .debug
        case "warn": return .warn
        case "error": return .error
        default: return .info
        }
    }

    /// 写一份默认配置（仅在文件不存在时）。
    static func writeDefaultIfMissing() {
        let url = defaultConfigURL
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.createDirectory(
            at: defaultSupportDir, withIntermediateDirectories: true)
        let body: [String: Any] = [
            "reconcile_interval": 60,
            "db_path": Config().dbPath,
            "attachments": "paths_only",
            "log_level": "info",
            "completion_retries": 6,
            "completion_retry_delay": 1.5
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: body, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url)
            Log.info("已写入默认配置: \(url.path)")
        }
    }
}
