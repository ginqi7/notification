import AppKit
import Foundation

/// 从 bundle id 反查 App 显示名（给「从存储补全、没有 AX 横幅」的记录用）。
///
/// 优先级：
/// 1. `InfoPlist.strings`（按 `Locale.preferredLanguages` 依次找 `zh-Hans` / `zh_CN` …）
///    —— 这样微信能拿到「微信」；
/// 2. `CFBundleDisplayName` / `CFBundleName`；
/// 3. `.app` 文件名；
/// 4. `com.apple.ncprefs.plist` 里记录的 `path`（应用已卸载时也能给出名字）。
///
/// 注意：AX 横幅上的名字才是「用户真正看到的」（系统已本地化），
/// 调用方应优先使用 AX 名，本解析器只作兜底。
enum AppNameResolver {
    private static var cache: [String: String] = [:]
    private static var missing: Set<String> = []
    private static let lock = NSLock()

    static func name(forBundleId bundleId: String) -> String? {
        guard !bundleId.isEmpty else { return nil }
        lock.lock()
        if let cached = cache[bundleId] { lock.unlock(); return cached }
        if missing.contains(bundleId) { lock.unlock(); return nil }
        lock.unlock()

        let resolved = resolve(bundleId)

        lock.lock()
        if let resolved {
            cache[bundleId] = resolved
        } else {
            missing.insert(bundleId)
        }
        lock.unlock()
        return resolved
    }

    private static func resolve(_ bundleId: String) -> String? {
        if let name = resolveFromBundle(bundleId) { return name }
        // 应用已卸载时，退回通知中心偏好里记录的 path
        return nameFromNotificationCenterPrefs(bundleId)
    }

    private static func resolveFromBundle(_ bundleId: String) -> String? {
        // iOS 侧的 bundle id 在本机不存在，这里会直接 nil。
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else {
            return nil
        }
        let resources = appURL.appendingPathComponent("Contents/Resources")

        for language in preferredLanguages() {
            let strings = resources
                .appendingPathComponent("\(language).lproj")
                .appendingPathComponent("InfoPlist.strings").path
            guard FileManager.default.fileExists(atPath: strings),
                  let dict = NSDictionary(contentsOfFile: strings) as? [String: Any] else {
                continue
            }
            if let name = dict["CFBundleDisplayName"] as? String, !name.isEmpty { return name }
            if let name = dict["CFBundleName"] as? String, !name.isEmpty { return name }
        }

        if let bundle = Bundle(url: appURL) {
            if let name = bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String {
                return name
            }
            if let name = bundle.localizedInfoDictionary?["CFBundleName"] as? String {
                return name
            }
            if let name = bundle.infoDictionary?["CFBundleDisplayName"] as? String {
                return name
            }
            if let name = bundle.infoDictionary?["CFBundleName"] as? String {
                return name
            }
        }

        let filename = appURL.deletingPathExtension().lastPathComponent
        return filename.isEmpty ? nil : filename
    }

    // MARK: - ncprefs 兜底

    private static var ncPrefsCache: (stamp: String, map: [String: String])?

    /// `~/Library/Preferences/com.apple.ncprefs.plist` 记录每个通知 App 的路径，
    /// 即使 App 已卸载也能从路径名推出显示名。
    private static func nameFromNotificationCenterPrefs(_ bundleId: String) -> String? {
        let map = ncPrefsMap()
        guard let path = map[bundleId.lowercased()] else { return nil }
        let name = (path as NSString).lastPathComponent
        guard name.hasSuffix(".app") else { return name.isEmpty ? nil : name }
        let stripped = String(name.dropLast(4))
        return stripped.isEmpty ? nil : stripped
    }

    private static func ncPrefsMap() -> [String: String] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.ncprefs.plist")
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let stamp = "\((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)-\((attributes?[.size] as? NSNumber)?.intValue ?? 0)"
        lock.lock()
        if let cache = ncPrefsCache, cache.stamp == stamp { lock.unlock(); return cache.map }
        lock.unlock()

        var map: [String: String] = [:]
        if let data = try? Data(contentsOf: url),
           let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil),
           let root = plist as? [String: Any],
           let apps = root["apps"] as? [[String: Any]] {
            for app in apps {
                guard let id = app["bundle-id"] as? String,
                      let path = app["path"] as? String, !path.isEmpty else { continue }
                map[id.lowercased()] = path
            }
        }
        lock.lock()
        ncPrefsCache = (stamp, map)
        lock.unlock()
        return map
    }

    /// 由系统偏好生成候选本地化目录名，如 `zh-Hans-CN` → [zh-Hans-CN, zh-Hans, zh_CN]。
    private static func preferredLanguages() -> [String] {
        var out: [String] = []
        for language in Locale.preferredLanguages.prefix(3) {
            out.append(language)
            let base = language.split(separator: "-").first.map(String.init) ?? language
            if base != language { out.append(base) }
            // macOS 里不少 App 用旧式目录名（zh_CN / zh_TW）
            let legacy = language.replacingOccurrences(of: "-", with: "_")
            if legacy != language { out.append(legacy) }
            let baseLegacy = base.replacingOccurrences(of: "-", with: "_")
            if baseLegacy != base { out.append(baseLegacy) }
            if base == "zh" { out.append(contentsOf: ["zh_CN", "zh-Hans"]) }
        }
        out.append("Base")
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }
}
