import AppKit
import Combine

struct PinnedFolder: Identifiable, Codable, Equatable {
    let name: String
    let path: String
    let shortPath: String
    private let searchKeys: [String]

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    enum CodingKeys: String, CodingKey {
        case name, path
    }

    init(name: String, path: String) {
        self.name = name
        self.path = path
        self.shortPath = (path as NSString).abbreviatingWithTildeInPath
        self.searchKeys = AppCatalog.searchKeys([name, (path as NSString).lastPathComponent])
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .name)
        let path = try container.decode(String.self, forKey: .path)
        self.init(name: name, path: path)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(path, forKey: .path)
    }

    static func == (lhs: PinnedFolder, rhs: PinnedFolder) -> Bool {
        lhs.name == rhs.name && lhs.path == rhs.path
    }

    func matches(_ query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty || path.localizedCaseInsensitiveContains(needle) { return true }
        return searchKeys.contains { $0.localizedCaseInsensitiveContains(needle) }
    }

    static func load(_ prefs: UserDefaults) -> [PinnedFolder] {
        if let data = prefs.data(forKey: "v3.folders") {
            return ((try? JSONDecoder().decode([PinnedFolder].self, from: data)) ?? []).filter { LocalPaths.allowedFolderName($0.path) }
        }
        // New profiles start empty. No legacy activity files are consulted.
        return []
    }
}

enum ActionTarget {
    case app(AppEntry), folder(PinnedFolder), clip(Clip)
    var path: String? {
        switch self {
        case .app(let a): return a.path
        case .folder(let f): return f.path
        case .clip: return nil
        }
    }
}

@MainActor final class Launcher: ObservableObject {
    enum RenderPreference: Int, CaseIterable {
        case auto = 0, lightweight = 1, glass = 2
        var title: String {
            switch self {
            case .auto: return "自动"
            case .lightweight: return "流畅优先"
            case .glass: return "液态玻璃"
            }
        }
    }

    @Published private(set) var apps: [AppEntry] = []
    @Published private(set) var pins: [String] = []
    @Published private(set) var favorites: [AppEntry] = []
    @Published private(set) var recentApps: [AppEntry] = []
    @Published private(set) var folders: [PinnedFolder] = []
    @Published var query = "" { didSet { if query != oldValue { resetSelection(); updateMatches() } } }
    @Published private(set) var matches: [AppEntry] = []
    @Published private(set) var foundFolders: [PinnedFolder] = []
    @Published private(set) var foundClips: [Clip] = []
    @Published private(set) var historyOnly = false
    @Published var selection = 0
    @Published var listFocused = false
    @Published var notice = ""
    @Published var pinchEnabled = false
    @Published var hasTrackpad = false
    @Published var hasTouchscreen = false
    @Published var showRecentApps: Bool {
        didSet {
            guard showRecentApps != oldValue else { return }
            prefs.set(showRecentApps, forKey: "v3.showRecentApps")
            rebuildRecentApps()
            resetSelection()
        }
    }
    @Published var suppressSystemGestures: Bool {
        didSet {
            guard suppressSystemGestures != oldValue else { return }
            prefs.set(suppressSystemGestures, forKey: "v3.suppressSystemGestures")
            onSuppressSystemGesturesChanged?(suppressSystemGestures)
        }
    }
    @Published var pinchSensitivity: PinchTracker.Sensitivity {
        didSet { prefs.set(pinchSensitivity.rawValue, forKey: "v3.pinchSensitivity") }
    }
    @Published var renderPreference: RenderPreference {
        didSet {
            prefs.set(renderPreference.rawValue, forKey: "v3.renderMode")
            onRenderPreferenceChanged?(renderPreference)
        }
    }
    @Published var effectiveLightweight = false
    @Published var launchAtLogin = false
    var togglePinch: (() -> Void)?
    var toggleLogin: (() -> Void)?
    var dismiss: (() -> Void)?
    var focus: (() -> Void)?
    var addFolders: (() -> Void)?
    var clearHistory: (() -> Void)?
    /// Called after scanning apps; second parameter lists paths whose bundle changed and should refresh icons.
    var onAppsScanned: (([AppEntry], [String]) -> Void)?
    var onRenderPreferenceChanged: ((RenderPreference) -> Void)?
    var onSuppressSystemGesturesChanged: ((Bool) -> Void)?
    var openSystemGestureSettings: (() -> Void)?
    var insideModal = false
    var hotKeyReady = false
    var clipboardKeyReady = false

    let history: ClipHistory
    private let prefs: UserDefaults
    private var clearNotice: Task<Void, Never>?
    private var appScan: Task<Void, Never>?
    private var lastScanUptime: TimeInterval = 0
    private var lastHistoryEnabled: Bool
    private var lastHistoryMessage: String

    init(prefs: UserDefaults, history: ClipHistory) {
        self.prefs = prefs
        self.pinchSensitivity = PinchTracker.Sensitivity(rawValue: prefs.integer(forKey: "v3.pinchSensitivity")) ?? .sensitive
        self.renderPreference = RenderPreference(rawValue: prefs.integer(forKey: "v3.renderMode")) ?? .auto
        self.suppressSystemGestures = prefs.object(forKey: "v3.suppressSystemGestures") as? Bool ?? true
        self.showRecentApps = prefs.object(forKey: "v3.showRecentApps") as? Bool ?? true
        self.history = history
        self.lastHistoryEnabled = history.enabled
        self.lastHistoryMessage = history.message
        pins = prefs.stringArray(forKey: "v2.pins") ?? []
        folders = PinnedFolder.load(prefs)
        history.onChange = { [weak self] in self?.clipboardChanged() }
    }

    var isHome: Bool { !historyOnly && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var hasAnyResults: Bool { !matches.isEmpty || !foundFolders.isEmpty || !foundClips.isEmpty }

    var gestureLabel: String {
        if hasTouchscreen && hasTrackpad { return "触控捏合手势" }
        if hasTouchscreen { return "触屏四/五指捏合" }
        return "四指捏合"
    }

    var actions: [ActionTarget] {
        if isHome {
            return favorites.map(ActionTarget.app)
                + recentApps.map(ActionTarget.app)
                + folders.map(ActionTarget.folder)
                + apps.map(ActionTarget.app)
        }
        return matches.map(ActionTarget.app) + foundFolders.map(ActionTarget.folder) + foundClips.map(ActionTarget.clip)
    }

    private var actionCount: Int {
        if isHome { return favorites.count + recentApps.count + folders.count + apps.count }
        return matches.count + foundFolders.count + foundClips.count
    }

    var current: ActionTarget? {
        if isHome {
            if selection < 0 { return nil }
            var offset = selection
            if offset < favorites.count { return .app(favorites[offset]) }
            offset -= favorites.count
            if offset < recentApps.count { return .app(recentApps[offset]) }
            offset -= recentApps.count
            if offset < folders.count { return .folder(folders[offset]) }
            offset -= folders.count
            if offset < apps.count { return .app(apps[offset]) }
            return nil
        } else {
            if selection < 0 { return nil }
            var offset = selection
            if offset < matches.count { return .app(matches[offset]) }
            offset -= matches.count
            if offset < foundFolders.count { return .folder(foundFolders[offset]) }
            offset -= foundFolders.count
            if offset < foundClips.count { return .clip(foundClips[offset]) }
            return nil
        }
    }

    var currentPath: String? { current?.path }

    // A result can move between sections when the app catalog arrives or
    // clipboard mode opens. Row offsets are not durable identities.
    var scrollID: String? {
        switch current {
        case .app(let app):
            if isHome {
                if selection < favorites.count { return "pin:" + app.path }
                if selection < favorites.count + recentApps.count { return "recent:" + app.path }
            }
            return "app:" + app.path
        case .folder(let folder): return "folder:" + folder.path
        case .clip(let clip): return "clip:" + clip.id.uuidString
        case nil: return nil
        }
    }

    private func rebuildFavorites() {
        guard !pins.isEmpty && !apps.isEmpty else {
            if !favorites.isEmpty { favorites = [] }
            return
        }
        var byPath: [String: AppEntry] = [:]
        byPath.reserveCapacity(apps.count)
        for app in apps { byPath[app.path] = app }
        let updated = pins.compactMap { byPath[$0] }
        if updated != favorites { favorites = updated }
    }

    private func rebuildRecentApps() {
        let updated = showRecentApps ? AppCatalog.recentlyInstalled(apps, limit: 5) : []
        if updated != recentApps { recentApps = updated }
    }

    func start() {
        scanApps(force: true)
        history.start()
    }

    func stop() {
        history.stop()
        clearNotice?.cancel()
        appScan?.cancel()
    }

    /// Lightweight automatic refresh called whenever LaunchDock opens.
    /// Skips redundant scans within a short cooldown and avoids UI updates when nothing changed.
    func refreshAppsIfNeeded(minInterval: TimeInterval = 1.5) {
        let now = ProcessInfo.processInfo.systemUptime
        guard apps.isEmpty || (now - lastScanUptime) >= minInterval else { return }
        scanApps(force: false)
    }

    func scanApps(force: Bool = true) {
        guard appScan == nil else { return }
        lastScanUptime = ProcessInfo.processInfo.systemUptime
        let priorApps = apps
        appScan = Task { [weak self] in
            let items = await Task.detached(priority: .utility) { AppCatalog.scan() }.value
            guard let self, !Task.isCancelled else { return }
            lastScanUptime = ProcessInfo.processInfo.systemUptime
            defer { appScan = nil }

            let changed = (items != priorApps)
            if prefs.array(forKey: "v2.pins") == nil {
                let initial = ["Finder", "Safari", "Notes", "Music", "TextEdit"]
                pins = initial.compactMap { id in items.first { $0.name == id }?.path }
                prefs.set(pins, forKey: "v2.pins")
            }

            guard changed || priorApps.isEmpty else {
                if force { onAppsScanned?(items, []) }
                return
            }

            var priorDates: [String: Date?] = [:]
            priorDates.reserveCapacity(priorApps.count)
            for old in priorApps { priorDates[old.path] = old.installedAt }
            var invalidated: [String] = []
            for item in items {
                if let oldDate = priorDates[item.path], oldDate != item.installedAt {
                    invalidated.append(item.path)
                }
            }

            apps = items
            rebuildFavorites()
            rebuildRecentApps()
            updateMatches()
            onAppsScanned?(items, invalidated)
        }
    }

    func togglePin(_ path: String) {
        if pins.contains(path) { pins.removeAll { $0 == path } } else { pins.append(path) }
        prefs.set(pins, forKey: "v2.pins")
        rebuildFavorites()
        resetSelection()
        updateMatches()
    }

    func movePin(_ path: String, by delta: Int) {
        guard let i = pins.firstIndex(of: path), pins.indices.contains(i + delta) else { return }
        pins.swapAt(i, i + delta)
        prefs.set(pins, forKey: "v2.pins")
        rebuildFavorites()
    }

    func pinFolders(_ urls: [URL]) {
        for url in urls where url.isFileURL {
            let path = url.path
            guard LocalPaths.folder(path) else { showNotice("只能固定本机主目录下的真实文件夹"); continue }
            if folders.contains(where: { $0.path == path }) { continue }
            folders.append(PinnedFolder(name: url.lastPathComponent, path: path))
        }
        saveFolders()
    }

    func removeFolder(_ path: String) {
        folders.removeAll { $0.path == path }
        saveFolders()
    }

    func moveFolder(_ path: String, by delta: Int) {
        guard let i = folders.firstIndex(where: { $0.path == path }), folders.indices.contains(i + delta) else { return }
        folders.swapAt(i, i + delta)
        saveFolders()
    }

    private func saveFolders() {
        prefs.set(try? JSONEncoder().encode(folders), forKey: "v3.folders")
        resetSelection()
        updateMatches()
    }

    private func clipboardChanged() {
        let statusChanged = history.enabled != lastHistoryEnabled || history.message != lastHistoryMessage
        lastHistoryEnabled = history.enabled
        lastHistoryMessage = history.message
        if isHome {
            // Avoid full-grid SwiftUI invalidation when background clipboard updates don't affect Home UI.
            if statusChanged { objectWillChange.send() }
            return
        }
        objectWillChange.send()
        let previous = current
        updateClips()
        if listFocused, case .clip(let old) = previous, let i = foundClips.firstIndex(where: { $0.id == old.id }) {
            selection = matches.count + foundFolders.count + i
        } else {
            let clamped = min(selection, max(0, actionCount - 1))
            if selection != clamped { selection = clamped }
        }
    }

    private func updateClips() {
        if isHome {
            if !foundClips.isEmpty { foundClips = [] }
            return
        }
        let filtered = history.search(query)
        foundClips = historyOnly ? filtered : Array(filtered.prefix(5))
    }

    private func updateMatches() {
        if isHome || historyOnly {
            if !matches.isEmpty { matches = [] }
            if !foundFolders.isEmpty { foundFolders = [] }
        } else {
            matches = Array(AppCatalog.matches(apps, query, pins: pins).prefix(5))
            foundFolders = folders.filter { $0.matches(query) }
        }
        updateClips()
    }

    func showHistory() {
        history.prune()
        if !historyOnly { historyOnly = true }
        resetSelection()
        updateMatches()
        focus?()
    }

    func back() {
        if historyOnly { historyOnly = false }
        resetSelection()
        updateMatches()
        focus?()
    }

    func escape() {
        if historyOnly { back() }
        else if !query.isEmpty { query = ""; focus?() }
        else { dismiss?() }
    }

    /// Only mutates @Published properties that actually differ from default state,
    /// avoiding redundant SwiftUI invalidations on frame 0 of opening LaunchDock.
    func reset() {
        let wasHome = isHome
        if historyOnly { historyOnly = false }
        if !query.isEmpty { query = "" }
        resetSelection()
        if !wasHome || !matches.isEmpty || !foundFolders.isEmpty || !foundClips.isEmpty {
            updateMatches()
        }
        if !notice.isEmpty { notice = "" }
    }

    private func resetSelection() {
        if selection != 0 { selection = 0 }
        if listFocused { listFocused = false }
    }

    func move(_ delta: Int) {
        if !listFocused { listFocused = true }
        let next = max(0, min(actionCount - 1, selection + delta))
        if selection != next { selection = next }
    }

    func stepRow(_ direction: Int) {
        guard isHome else { move(direction); return }
        guard listFocused else { move(0); return }
        var rows = [Range<Int>]()
        var start = 0
        for (n, columns) in [(favorites.count, 5), (recentApps.count, 5), (folders.count, 3), (apps.count, 5)] {
            for i in stride(from: 0, to: n, by: columns) {
                rows.append((start + i)..<(start + min(n, i + columns)))
            }
            start += n
        }
        guard let i = rows.firstIndex(where: { $0.contains(selection) }), rows.indices.contains(i + direction) else { return }
        let next = rows[i + direction]
        let nextSel = min(next.upperBound - 1, next.lowerBound + selection - rows[i].lowerBound)
        if selection != nextSel { selection = nextSel }
    }

    func quickOpen(_ row: Int) {
        guard row >= 0 && row < actionCount else { return }
        selection = row
        perform()
    }

    func perform(reveal: Bool = false) {
        switch current {
        case .app(let app): open(app.url, app: true, reveal: reveal)
        case .folder(let folder): open(folder.url, reveal: reveal)
        case .clip(let entry): copyEntry(entry)
        case nil: break
        }
    }

    func copyEntry(_ entry: Clip) {
        if history.copy(entry) { dismiss?() }
        else { showNotice("复制失败，请重试") }
    }

    func showNotice(_ text: String) {
        if notice != text { notice = text }
        clearNotice?.cancel()
        clearNotice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled, let self, !self.notice.isEmpty { self.notice = "" }
        }
    }

    func open(_ requested: URL, app: Bool = false, reveal: Bool = false) {
        let path = app ? LocalPaths.application(requested.path) : (LocalPaths.folder(requested.path) ? requested.path : nil)
        guard let path else {
            showNotice("仅允许本机应用和主目录内的文件夹，链接或不可用的位置已阻止")
            return
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let workspace = NSWorkspace.shared
        if reveal {
            workspace.activateFileViewerSelecting([url])
            dismiss?()
        } else if app {
            dismiss?()
            workspace.openApplication(at: url, configuration: .init()) { [weak self] _, error in
                guard let error else { return }
                DispatchQueue.main.async {
                    self?.showNotice(error.localizedDescription)
                }
            }
        } else if workspace.open(url) { dismiss?() }
        else { showNotice("无法打开这个文件夹") }
    }
}
