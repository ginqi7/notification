import Foundation

/// 统一的日志输出。写 stderr，方便 launchd / shell 重定向。
enum Log {
    enum Level: Int {
        case debug = 0, info = 1, warn = 2, error = 3
    }

    static var level: Level = .info

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static let lock = NSLock()

    static func write(_ lv: Level, _ tag: String, _ message: String) {
        guard lv.rawValue >= level.rawValue else { return }
        let line = "[\(fmt.string(from: Date()))] \(tag) \(message)\n"
        lock.lock()
        FileHandle.standardError.write(Data(line.utf8))
        lock.unlock()
    }

    static func debug(_ m: String) { write(.debug, "DEBUG", m) }
    static func info(_ m: String) { write(.info, "INFO ", m) }
    static func warn(_ m: String) { write(.warn, "WARN ", m) }
    static func error(_ m: String) { write(.error, "ERROR", m) }
}
