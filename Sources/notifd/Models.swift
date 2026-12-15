import Foundation

enum NotificationSource: String {
    case local
    case remote
}

enum NotificationOrigin: String {
    case store      // 内容来自系统存储（权威）
    case axOnly = "ax_only"  // 只拿到了 AX 横幅内容（兜底）
}

/// 统一的通知记录（两源合并后的形状）。
struct NotificationRecord {
    var identifier: String
    var source: NotificationSource
    var origin: NotificationOrigin
    var verified: Bool
    var bundleId: String?
    var appName: String?
    var title: String?
    /// 暂不采集：镜像存储无独立副标题字段，AX 子元素也只有 title/body。
    var subtitle: String?
    var body: String?
    var category: String?
    var interruptionLevel: Int?
    var createdAt: Date?
    var receivedAt: Date
    /// 只存路径，不复制实体。
    var attachments: [String]?
    var raw: String?
}

enum Identifiers {
    /// 规范化通知 ID：UUID 形态统一为大写，其余原样返回。
    ///
    /// 本机 `record.uuid`、镜像 `AppNotificationIdentifier`、AX `AXIdentifier`
    /// 三者在系统里是同一个值（实测完全一致），统一大小写后才能当唯一键。
    static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return isUUID(trimmed) ? trimmed.uppercased() : trimmed
    }

    /// 更宽松的规范化：接受 32 位十六进制（无连字符）输入。
    static func canonical(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 32, trimmed.allSatisfy(\.isHexDigit) else {
            return normalize(trimmed)
        }
        let hex = String(trimmed).uppercased()
        func slice(_ start: Int, _ end: Int) -> String {
            let from = hex.index(hex.startIndex, offsetBy: start)
            let to = hex.index(hex.startIndex, offsetBy: end)
            return String(hex[from..<to])
        }
        return "\(slice(0, 8))-\(slice(8, 12))-\(slice(12, 16))-\(slice(16, 20))-\(slice(20, 32))"
    }

    static func isUUID(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 5 else { return false }
        let expected = [8, 4, 4, 4, 12]
        for (p, n) in zip(parts, expected) where p.count != n { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    /// 16 字节 UUID → 大写的 8-4-4-4-12 字符串。
    static func fromBytes(_ bytes: [UInt8]) -> String? {
        guard bytes.count == 16 else { return nil }
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        let i = hex.index(hex.startIndex, offsetBy: 8)
        let j = hex.index(i, offsetBy: 4)
        let k = hex.index(j, offsetBy: 4)
        let l = hex.index(k, offsetBy: 4)
        return "\(hex[..<i])-\(hex[i..<j])-\(hex[j..<k])-\(hex[k..<l])-\(hex[l...])"
    }

    /// UUID 字符串 → 32 位十六进制（用于匹配 SQL 里的 hex(uuid)）。
    static func hexString(_ identifier: String) -> String? {
        guard isUUID(identifier) else { return nil }
        return identifier.replacingOccurrences(of: "-", with: "").uppercased()
    }
}

/// Apple/Core Foundation 纪元（2001-01-01）与 Unix 纪元之间的差。
enum Time {
    static let appleEpochOffset: TimeInterval = 978_307_200

    static func fromAppleEpoch(_ value: TimeInterval) -> Date {
        Date(timeIntervalSince1970: value + appleEpochOffset)
    }
}
