import AppKit
import os

struct AppEntry: Identifiable, Equatable, Sendable {
    let url: URL
    let name: String
    var id: String { url.path }
    let searchNames: [String]
    let resolvedPath: String
    let installedAt: Date?
    let isUserInstalled: Bool
    var path: String { url.path }
}

enum AppCatalog {
    // Cache ICU Pinyin/folding keys per display name so automatic refreshes on open take ~1 ms.
    private static let keyCache = OSAllocatedUnfairLock<[String: [String]]>(initialState: [:])

    // The app directory name is sufficient for discovery. These aliases also
    // work on an English desktop, without reading individual app bundles.
    private static let aliases: [String: [String]] = [
        "wechat": ["微信", "WeChat"], "微信": ["WeChat"], "tencentmeeting": ["腾讯会议"],
        "wecom": ["企业微信"], "finder": ["访达"], "system settings": ["系统设置", "系统偏好设置"],
        "safari": ["浏览器"], "google chrome": ["谷歌浏览器", "谷歌"], "visual studio code": ["VS Code", "VSCode"],
        "terminal": ["终端"], "notes": ["备忘录"], "calculator": ["计算器"], "textedit": ["文本编辑"],
        "calendar": ["日历"], "clock": ["时钟"], "activity monitor": ["活动监视器"], "disk utility": ["磁盘工具"],
        "messages": ["信息"], "preview": ["预览"], "reminders": ["提醒事项"], "music": ["音乐"],
        "photos": ["照片"], "mail": ["邮件"], "maps": ["地图"], "books": ["图书"], "contacts": ["通讯录"],
        "facetime": ["通话"], "home": ["家庭"], "shortcuts": ["快捷指令"], "voice memos": ["语音备忘录"],
        "passwords": ["密码"], "findmy": ["查找"], "app store": ["应用商店"], "weather": ["天气"],
        "screenshot": ["截屏"], "quicktime player": ["播放器"], "lark": ["飞书"], "dingtalk": ["钉钉"],
        "keychain access": ["钥匙串访问"], "font book": ["字体册"], "stocks": ["股市"], "dictionary": ["词典"],
        "pages": ["文稿"], "numbers": ["表格"], "keynote": ["演示文稿"], "stickies": ["便笺"]
    ]

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: .current)
    }

    static func searchKeys(_ names: [String]) -> [String] {
        var result = Set<String>()
        for name in Set(names.map(fold)) where !name.isEmpty {
            result.insert(name)
            let hasHan = name.unicodeScalars.contains {
                (0x3400...0x9fff).contains($0.value) || (0x20000...0x323af).contains($0.value)
            }
            let latin = hasHan ? fold(name.applyingTransform(.mandarinToLatin, reverse: false) ?? name) : name
            let words = latin.split { !$0.isLetter && !$0.isNumber }
            guard !words.isEmpty else { continue }
            result.insert(words.joined())
            if hasHan { result.insert(words.joined(separator: " ")) }
            if words.count > 1 { result.insert(String(words.compactMap(\.first))) }
        }
        return result.sorted()
    }

    private static func cachedSearchKeys(forAppName name: String) -> [String] {
        if let hit = keyCache.withLock({ $0[name] }) { return hit }
        let keys = searchKeys([name] + (aliases[name.lowercased()] ?? []))
        keyCache.withLock { $0[name] = keys }
        return keys
    }

    static func scan() -> [AppEntry] {
        let mounts = LocalPaths.MountSnapshot()
        var paths = Set([LocalPaths.finder, LocalPaths.safari])
        for dir in LocalPaths.applications where LocalPaths.appRoot(dir, mounts: mounts) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where !name.hasPrefix(".") && name.lowercased().hasSuffix(".app") {
                paths.insert(dir + "/" + name)
            }
        }
        let dateKeys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey]
        return paths.compactMap { path -> AppEntry? in
            let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            guard !["launchdock", "apps"].contains(name.lowercased()),
                  let resolved = LocalPaths.application(path, mounts: mounts) else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let userInstalled = LocalPaths.isUserInstalledApp(path)
            var installedAt: Date?
            if userInstalled, let values = try? url.resourceValues(forKeys: dateKeys) {
                installedAt = values.addedToDirectoryDate ?? values.creationDate ?? values.contentModificationDate
            }
            let keys = cachedSearchKeys(forAppName: name)
            return AppEntry(
                url: url,
                name: name,
                searchNames: keys,
                resolvedPath: resolved,
                installedAt: installedAt,
                isUserInstalled: userInstalled
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Returns the most recently installed user applications (by directory-added timestamp)
    /// so newly installed apps can be found immediately without scrolling the full grid.
    static func recentlyInstalled(_ apps: [AppEntry], limit: Int = 5) -> [AppEntry] {
        guard limit > 0 else { return [] }
        let candidates = apps.filter { $0.isUserInstalled && $0.installedAt != nil }
        let sorted = candidates.sorted { lhs, rhs in
            let lDate = lhs.installedAt ?? .distantPast
            let rDate = rhs.installedAt ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return Array(sorted.prefix(limit))
    }

    static func matches(_ apps: [AppEntry], _ text: String, pins: [String]) -> [AppEntry] {
        let q = fold(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if q.isEmpty { return apps }
        let pinSet = Set(pins)
        let allowFuzzy = q.count >= 2 && !q.contains(" ")
        var scored: [(AppEntry, Int)] = []
        scored.reserveCapacity(min(apps.count, 16))
        for app in apps {
            var rank = 0
            for name in app.searchNames {
                let score: Int
                if name == q {
                    score = 500
                } else if name.hasPrefix(q) {
                    score = 400 - min(60, name.count - q.count)
                } else if name.contains(q) {
                    score = 260
                } else if allowFuzzy {
                    var part = name[...]
                    var skipped = 0
                    var ok = true
                    for letter in q {
                        guard let i = part.firstIndex(of: letter) else { ok = false; break }
                        skipped += part.distance(from: part.startIndex, to: i)
                        if skipped > 7 { ok = false; break }
                        part = part[part.index(after: i)...]
                    }
                    score = ok ? (100 - skipped) : 0
                } else {
                    score = 0
                }
                if score > rank {
                    rank = score
                    if rank == 500 { break }
                }
            }
            if rank > 0 {
                let weChat = q == "wx" && app.name.lowercased() == "wechat"
                scored.append((app, rank + (pinSet.contains(app.path) ? 20 : 0) + (weChat ? 25 : 0)))
            }
        }
        return scored.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
