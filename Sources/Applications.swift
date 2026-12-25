import AppKit

struct AppEntry: Identifiable, Equatable, Sendable {
    let url: URL
    let name: String
    var id:String {url.path}
    let searchNames: [String]
    var path: String { url.path }
}

enum AppCatalog {
    // The app directory name is sufficient for discovery. These aliases also
    // work on an English desktop, without reading individual app bundles.
    private static let aliases: [String:[String]] = [
        "wechat":["微信","WeChat"],"微信":["WeChat"],"tencentmeeting":["腾讯会议"],
        "wecom":["企业微信"],"finder":["访达"],"system settings":["系统设置","系统偏好设置"],
        "safari":["浏览器"],"google chrome":["谷歌浏览器","谷歌"],"visual studio code":["VS Code","VSCode"],
        "terminal":["终端"],"notes":["备忘录"],"calculator":["计算器"],"textedit":["文本编辑"],
        "calendar":["日历"],"clock":["时钟"],"activity monitor":["活动监视器"],"disk utility":["磁盘工具"],
        "messages":["信息"],"preview":["预览"],"reminders":["提醒事项"],"music":["音乐"],
        "photos":["照片"],"mail":["邮件"],"maps":["地图"],"books":["图书"],"contacts":["通讯录"],
        "facetime":["通话"],"home":["家庭"],"shortcuts":["快捷指令"],"voice memos":["语音备忘录"],
        "passwords":["密码"],"findmy":["查找"],"app store":["应用商店"],"weather":["天气"],
        "screenshot":["截屏"],"quicktime player":["播放器"],"lark":["飞书"],"dingtalk":["钉钉"],
        "keychain access":["钥匙串访问"],"font book":["字体册"],"stocks":["股市"],"dictionary":["词典"],
        "pages":["文稿"],"numbers":["表格"],"keynote":["演示文稿"],"stickies":["便笺"]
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
            let latin = hasHan ? fold(name.applyingTransform(.mandarinToLatin, reverse:false) ?? name) : name
            let words = latin.split { !$0.isLetter && !$0.isNumber }
            guard !words.isEmpty else {continue}
            result.insert(words.joined())
            if hasHan {result.insert(words.joined(separator:" "))}
            if words.count>1 {result.insert(String(words.compactMap(\.first)))}
        }
        return result.sorted()
    }

    static func scan() -> [AppEntry] {
        var paths=Set([LocalPaths.finder,LocalPaths.safari])
        for dir in LocalPaths.applications where LocalPaths.appRoot(dir) {
            guard let names=try? FileManager.default.contentsOfDirectory(atPath:dir) else {continue}
            for name in names where !name.hasPrefix(".") && name.lowercased().hasSuffix(".app") {
                paths.insert(dir+"/"+name)
            }
        }
        return paths.compactMap { path -> AppEntry? in
            let name=((path as NSString).lastPathComponent as NSString).deletingPathExtension
            guard !["launchdock","apps"].contains(name.lowercased()),LocalPaths.application(path) != nil else {return nil}
            let keys=searchKeys([name]+(aliases[name.lowercased()] ?? []))
            return AppEntry(url:URL(fileURLWithPath:path,isDirectory:true),name:name,searchNames:keys)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func matches(_ apps: [AppEntry], _ text: String, pins: [String]) -> [AppEntry] {
        let q = fold(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if q.isEmpty { return apps }
        var scored: [(AppEntry, Int)] = []
        for app in apps {
            let rank = app.searchNames.map { name -> Int in
                if name == q { return 500 }
                if name.hasPrefix(q) { return 400 - min(60, name.count - q.count) }
                if name.contains(q) { return 260 }
                if q.count >= 2 && !q.contains(" ") {
                    var part = name[...]
                    var skipped = 0
                    for letter in q {
                        guard let i = part.firstIndex(of: letter) else { return 0 }
                        skipped += part.distance(from: part.startIndex, to: i)
                        if skipped > 7 { return 0 }
                        part = part[part.index(after: i)...]
                    }
                    return 100 - skipped
                }
                return 0
            }.max() ?? 0
            let weChat = q == "wx" && app.name.lowercased() == "wechat"
            if rank > 0 { scored.append((app,rank + (pins.contains(app.path) ? 20 : 0) + (weChat ? 25 : 0))) }
        }
        return scored.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
