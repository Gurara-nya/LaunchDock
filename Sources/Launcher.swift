import AppKit
import Combine

struct PinnedFolder: Identifiable, Codable, Equatable {
    let name: String
    let path: String
    var id: String {path}
    var url: URL {URL(fileURLWithPath:path,isDirectory:true)}
    var shortPath: String {(path as NSString).abbreviatingWithTildeInPath}

    func matches(_ query:String) -> Bool {
        let needle=query.trimmingCharacters(in:.whitespacesAndNewlines)
        if needle.isEmpty || path.localizedCaseInsensitiveContains(needle) {return true}
        return AppCatalog.searchKeys([name,(path as NSString).lastPathComponent]).contains {
            $0.localizedCaseInsensitiveContains(needle)
        }
    }

    static func load(_ prefs:UserDefaults) -> [PinnedFolder] {
        if let data=prefs.data(forKey:"v3.folders") {
            return ((try? JSONDecoder().decode([PinnedFolder].self,from:data)) ?? []).filter {LocalPaths.allowedFolderName($0.path)}
        }
        // New profiles start empty. No legacy activity files are consulted.
        return []
    }
}

enum ActionTarget {
    case app(AppEntry), folder(PinnedFolder), clip(Clip)
    var path:String? {
        switch self {
        case .app(let a):return a.path
        case .folder(let f):return f.path
        case .clip:return nil
        }
    }
}

@MainActor final class Launcher: ObservableObject {
    @Published private(set) var apps:[AppEntry]=[]
    @Published private(set) var pins:[String]=[]
    @Published private(set) var folders:[PinnedFolder]=[]
    @Published var query="" {didSet {if query != oldValue {resetSelection();updateMatches()}}}
    @Published private(set) var matches:[AppEntry]=[]
    @Published private(set) var foundFolders:[PinnedFolder]=[]
    @Published private(set) var foundClips:[Clip]=[]
    @Published private(set) var historyOnly=false
    @Published var selection=0
    @Published var listFocused=false
    @Published var notice=""
    @Published var pinchEnabled=false
    @Published var pinchSensitivity:PinchTracker.Sensitivity {
        didSet { prefs.set(pinchSensitivity.rawValue,forKey:"v3.pinchSensitivity") }
    }
    @Published var launchAtLogin=false
    var togglePinch:(()->Void)?
    var toggleLogin:(()->Void)?
    var dismiss:(()->Void)?
    var focus:(()->Void)?
    var addFolders:(()->Void)?
    var clearHistory:(()->Void)?
    var insideModal=false
    var hotKeyReady=false
    var clipboardKeyReady=false

    let history:ClipHistory
    private let prefs:UserDefaults
    private var clearNotice:Task<Void,Never>?
    private var appScan:Task<Void,Never>?

    init(prefs:UserDefaults,history:ClipHistory) {
        self.prefs=prefs
        self.pinchSensitivity=PinchTracker.Sensitivity(rawValue:prefs.integer(forKey:"v3.pinchSensitivity")) ?? .sensitive
        self.history=history
        pins=prefs.stringArray(forKey:"v2.pins") ?? []
        folders=PinnedFolder.load(prefs)
        history.onChange={ [weak self] in self?.clipboardChanged() }
    }
    var isHome:Bool {!historyOnly && query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}
    var favorites:[AppEntry] {pins.compactMap { p in apps.first{$0.path==p} }}
    var actions:[ActionTarget] {
        if isHome {
            return favorites.map(ActionTarget.app) + folders.map(ActionTarget.folder) + apps.map(ActionTarget.app)
        }
        return matches.map(ActionTarget.app) + foundFolders.map(ActionTarget.folder) + foundClips.map(ActionTarget.clip)
    }
    var current:ActionTarget? {
        let items=actions
        return items.indices.contains(selection) ? items[selection] : nil
    }
    var currentPath:String? {current?.path}
    // A result can move between sections when the app catalog arrives or
    // clipboard mode opens. Row offsets are not durable identities.
    var scrollID:String? {
        switch current {
        case .app(let app):
            let prefix=isHome && selection<favorites.count ? "pin:" : "app:"
            return prefix+app.path
        case .folder(let folder):return "folder:"+folder.path
        case .clip(let clip):return "clip:"+clip.id.uuidString
        case nil:return nil
        }
    }

    func start() {
        scanApps()
        history.start()
    }
    func stop() {
        history.stop()
        clearNotice?.cancel()
        appScan?.cancel()
    }
    func scanApps() {
        guard appScan==nil else {return}
        appScan=Task { [weak self] in
            let items=await Task.detached(priority:.utility) { AppCatalog.scan() }.value
            guard let self,!Task.isCancelled else {return}
            apps=items
            if prefs.array(forKey:"v2.pins")==nil {
                let initial=["Finder","Safari","Notes","Music","TextEdit"]
                pins=initial.compactMap { id in items.first{$0.name==id}?.path }
                prefs.set(pins,forKey:"v2.pins")
            }
            updateMatches()
            appScan=nil
        }
    }
    func togglePin(_ path:String) {
        if pins.contains(path) {pins.removeAll{$0==path}} else {pins.append(path)}
        prefs.set(pins,forKey:"v2.pins")
        resetSelection()
        updateMatches()
    }
    func movePin(_ path:String,by delta:Int) {
        guard let i=pins.firstIndex(of:path),pins.indices.contains(i+delta) else {return}
        pins.swapAt(i,i+delta)
        prefs.set(pins,forKey:"v2.pins")
    }
    func pinFolders(_ urls:[URL]) {
        for url in urls where url.isFileURL {
            let path=url.path
            guard LocalPaths.folder(path) else {showNotice("只能固定本机主目录下的真实文件夹");continue}
            if folders.contains(where:{$0.path==path}) {continue}
            folders.append(PinnedFolder(name:url.lastPathComponent,path:path))
        }
        saveFolders()
    }
    func removeFolder(_ path:String) {
        folders.removeAll{$0.path==path}
        saveFolders()
    }
    func moveFolder(_ path:String,by delta:Int) {
        guard let i=folders.firstIndex(where:{$0.path==path}),folders.indices.contains(i+delta) else {return}
        folders.swapAt(i,i+delta)
        saveFolders()
    }
    private func saveFolders() {
        prefs.set(try? JSONEncoder().encode(folders),forKey:"v3.folders")
        resetSelection()
        updateMatches()
    }
    private func clipboardChanged() {
        objectWillChange.send()
        guard !isHome else {return}
        let previous = current
        updateClips()
        if listFocused, case .clip(let old)=previous,let i=foundClips.firstIndex(where:{$0.id==old.id}) {
            selection=matches.count+foundFolders.count+i
        } else {selection=min(selection,max(0,actions.count-1))}
    }
    private func updateClips() {
        if isHome {foundClips=[];return}
        let filtered=history.search(query)
        foundClips=historyOnly ? filtered : Array(filtered.prefix(5))
    }
    private func updateMatches() {
        if isHome || historyOnly {matches=[];foundFolders=[]}
        else {
            matches=Array(AppCatalog.matches(apps,query,pins:pins).prefix(5))
            foundFolders=folders.filter{$0.matches(query)}
        }
        updateClips()
    }
    func showHistory() {
        history.prune()
        historyOnly=true
        resetSelection()
        updateMatches()
        focus?()
    }
    func back() {
        historyOnly=false
        resetSelection()
        updateMatches()
        focus?()
    }
    func escape() {
        if historyOnly {back()}
        else if !query.isEmpty {query="";focus?()}
        else {dismiss?()}
    }
    func reset() {
        historyOnly=false
        query=""
        resetSelection()
        updateMatches()
        notice=""
    }
    private func resetSelection() {selection=0;listFocused=false}
    func move(_ delta:Int) {
        listFocused=true
        selection=max(0,min(actions.count-1,selection+delta))
    }
    func stepRow(_ direction:Int) {
        guard isHome else {move(direction);return}
        guard listFocused else {move(0);return}
        var rows=[Range<Int>]()
        var start=0
        for (n,columns) in [(favorites.count,5),(folders.count,3),(apps.count,5)] {
            for i in stride(from:0,to:n,by:columns) {
                rows.append((start+i)..<(start+min(n,i+columns)))
            }
            start+=n
        }
        guard let i=rows.firstIndex(where:{$0.contains(selection)}),rows.indices.contains(i+direction) else {return}
        let next=rows[i+direction]
        selection=min(next.upperBound-1,next.lowerBound+selection-rows[i].lowerBound)
    }
    func quickOpen(_ row:Int) {
        guard actions.indices.contains(row) else {return}
        selection=row
        perform()
    }
    func perform(reveal:Bool=false) {
        switch current {
        case .app(let app):open(app.url,app:true,reveal:reveal)
        case .folder(let folder):open(folder.url,reveal:reveal)
        case .clip(let entry):copyEntry(entry)
        case nil:break
        }
    }
    func copyEntry(_ entry:Clip) {
        if history.copy(entry) {dismiss?()}
        else {showNotice("复制失败，请重试")}
    }
    func showNotice(_ text:String) {
        notice=text
        clearNotice?.cancel()
        clearNotice=Task { [weak self] in
            try? await Task.sleep(for:.seconds(4))
            if !Task.isCancelled {self?.notice=""}
        }
    }
    func open(_ requested:URL, app:Bool=false, reveal:Bool=false) {
        let path = app ? LocalPaths.application(requested.path) : (LocalPaths.folder(requested.path) ? requested.path : nil)
        guard let path else {
            showNotice("仅允许本机应用和主目录内的文件夹，链接或不可用的位置已阻止")
            return
        }
        let url=URL(fileURLWithPath:path,isDirectory:true)
        let workspace=NSWorkspace.shared
        if reveal {
            workspace.activateFileViewerSelecting([url])
            dismiss?()
        } else if app {
            workspace.openApplication(at:url,configuration:.init()) { [weak self] _,error in
                DispatchQueue.main.async {
                    if let error {self?.showNotice(error.localizedDescription)}
                    else {self?.dismiss?()}
                }
            }
        } else if workspace.open(url) {dismiss?()}
        else {showNotice("无法打开这个文件夹")}
    }
}
