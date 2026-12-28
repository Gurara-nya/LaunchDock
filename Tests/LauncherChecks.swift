import AppKit
import CryptoKit

@main struct Checks {
    static var n = 0
    static func check(_ ok: Bool,_ title:String) {
        if !ok { print("FAIL",title);exit(1) }
        n += 1
        print("PASS",title)
    }

    @MainActor static func main() async throws {
        let fm=FileManager.default
        let name="LaunchDock-QA-"+UUID().uuidString
        let tmp=fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/").appendingPathComponent(name)
        let prefs=UserDefaults(suiteName:name)!
        let board=NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            prefs.removePersistentDomain(forName:name)
            try? fm.removeItem(at:tmp)
        }
        let folder=tmp.appendingPathComponent("项目 甲")
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let sentinel = folder.appendingPathComponent("ZQ-DO-NOT-INDEX-712.md")
        try Data("raw".utf8).write(to:sentinel)
        let legacy=[PinnedFolder(name:"工作文档",path:folder.path)]
        prefs.set(try JSONEncoder().encode(legacy),forKey:"v3.folders")
        let storage=tmp.appendingPathComponent("History")
        let key=SymmetricKey(size:.bits256)
        let vault=try ClipVault(directory:storage,key:key)
        let clips=ClipHistory(vault:vault,pasteboard:board,prefs:prefs)
        let model=Launcher(prefs:prefs,history:clips)
        func write(_ text:String) {
            board.clearContents()
            board.setString(text,forType:.string)
        }
        write("present before capture")
        model.start()
        for _ in 0..<100 {
            if !model.apps.isEmpty { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        defer {model.stop()}
        check(clips.entries.isEmpty,"pre-existing pasteboard never imported")
        check(model.folders.map(\.name)==["工作文档"],"legacy pinned folder only")
        for raw in ["/Volumes/mock-drive/Secret","/Network/unreachable","/System/Volumes/Data/Volumes/USB",LocalPaths.home+"/../Volumes/USB",LocalPaths.home+"/Library/CloudStorage/Drive"] {
            check(!LocalPaths.allowedFolderName(raw),"reject disallowed paths before filesystem lookup")
        }
        check(LocalPaths.application("/Volumes/mock-drive/Example.app")==nil,"external app root rejected")
        let shortcut=tmp.appendingPathComponent("linked-folder")
        try fm.createSymbolicLink(at:shortcut,withDestinationURL:folder)
        model.pinFolders([shortcut,sentinel,shortcut.appendingPathComponent("sub",isDirectory:true)])
        check(model.folders.count==1,"reject files and symbolic link pins")
        check(!LocalPaths.folder(shortcut.path) && !LocalPaths.canUseStorage(shortcut.appendingPathComponent("vault",isDirectory:true)),"reject a symlink in storage paths")
        check(LocalPaths.folder(folder.path),"allow direct local folder")
        model.query="gzwd"
        check(model.foundFolders.first?.path==folder.path,"folder initials")
        model.query="项目 甲"
        check(model.foundFolders.count==1,"folder path")
        model.query="ZQ-DO-NOT-INDEX-712"
        check(model.actions.isEmpty,"files inside the pin are never searchable")
        model.pinFolders([folder,folder])
        check(model.folders.count==1,"deduplicate folder pins")
        model.removeFolder(folder.path)
        check(fm.fileExists(atPath:sentinel.path),"unpin leaves files untouched")
        check(Launcher(prefs:prefs,history:clips).folders.isEmpty,"no accidental reimport after unpin")
        model.pinFolders([folder])
        check(Launcher(prefs:prefs,history:clips).folders.count==1,"pin persists")
        check(model.apps.contains{$0.name=="Calculator"} && model.apps.contains{$0.name=="Finder"} && model.apps.contains{$0.name=="Safari"},"system application names, including Safari")
        // Verify recently installed ordering and system-app exclusion
        let tBase = Date(timeIntervalSince1970: 1_800_000_000)
        let syntheticApps: [AppEntry] = [
            AppEntry(url: URL(fileURLWithPath: "/System/Applications/Notes.app"), name: "Notes", searchNames: ["notes"], resolvedPath: "/System/Applications/Notes.app", installedAt: tBase.addingTimeInterval(999), isUserInstalled: false),
            AppEntry(url: URL(fileURLWithPath: "/Applications/Alpha.app"), name: "Alpha", searchNames: ["alpha"], resolvedPath: "/Applications/Alpha.app", installedAt: tBase.addingTimeInterval(10), isUserInstalled: true),
            AppEntry(url: URL(fileURLWithPath: "/Applications/Beta.app"), name: "Beta", searchNames: ["beta"], resolvedPath: "/Applications/Beta.app", installedAt: tBase.addingTimeInterval(50), isUserInstalled: true),
            AppEntry(url: URL(fileURLWithPath: "/Applications/Gamma.app"), name: "Gamma", searchNames: ["gamma"], resolvedPath: "/Applications/Gamma.app", installedAt: tBase.addingTimeInterval(30), isUserInstalled: true),
            AppEntry(url: URL(fileURLWithPath: "/Applications/Delta.app"), name: "Delta", searchNames: ["delta"], resolvedPath: "/Applications/Delta.app", installedAt: tBase.addingTimeInterval(60), isUserInstalled: true),
            AppEntry(url: URL(fileURLWithPath: "/Applications/Epsilon.app"), name: "Epsilon", searchNames: ["epsilon"], resolvedPath: "/Applications/Epsilon.app", installedAt: tBase.addingTimeInterval(40), isUserInstalled: true),
            AppEntry(url: URL(fileURLWithPath: "/Applications/Zeta.app"), name: "Zeta", searchNames: ["zeta"], resolvedPath: "/Applications/Zeta.app", installedAt: tBase.addingTimeInterval(20), isUserInstalled: true),
        ]
        let recent = AppCatalog.recentlyInstalled(syntheticApps, limit: 5)
        check(recent.map(\.name) == ["Delta", "Beta", "Epsilon", "Gamma", "Zeta"], "recently installed ranks user apps newest-first and excludes system apps")
        let hadRecent = !model.recentApps.isEmpty
        model.showRecentApps = false
        check(model.recentApps.isEmpty, "toggling showRecentApps hides recently installed section")
        model.showRecentApps = true
        check(model.recentApps.isEmpty == !hadRecent, "re-enabling showRecentApps restores recently installed section")
        for (id,terms) in [("WeChat",["wx","微信","weixin","WX"]),("Calculator",["jsq","Calculator"]),("Notes",["bwl"]),("Finder",["访达"]),("Safari",["Safari"])] {
            guard model.apps.contains(where:{$0.name==id}) else {continue}
            for term in terms {
                model.query=term
                check(model.matches.first?.name==id,"application search \(term)")
            }
        }
        let now=Date()
        let sample="  WX-713 test\n好用的历史 🍃  "
        write(sample)
        clips.poll(source:"Pages",bundleID:"com.apple.iWork.Pages")
        check(clips.entries.first?.text==sample,"capture keeps original whitespace")
        model.query="wx"
        check((!model.apps.contains{$0.name=="WeChat"} || model.matches.first?.name=="WeChat") && model.foundClips.first?.text==sample,"app and clip in one query")
        model.query="历史"
        check(model.foundClips.count==1,"substring on second line")
        write(sample)
        clips.poll(source:"Pages",bundleID:nil)
        check(clips.entries.count==1,"deduplicate")
        let records=try fm.contentsOfDirectory(at:storage,includingPropertiesForKeys:nil).filter{$0.pathExtension=="clip"}
        check(records.count==1,"one incremental record on disk")
        let bytes=try Data(contentsOf:records[0])
        check(bytes.range(of:Data(sample.utf8))==nil,"record is encrypted")
        let dirMode=try fm.attributesOfItem(atPath:storage.path)[.posixPermissions] as? Int
        let fileMode=try fm.attributesOfItem(atPath:records[0].path)[.posixPermissions] as? Int
        check(dirMode==0o700 && fileMode==0o600,"private storage permissions")
        let again=try ClipVault(directory:storage,key:key)
        check(try again.read(now:now.addingTimeInterval(6*86400)).first?.text==sample,"reload at day six")
        clips.copy(clips.entries[0])
        check(board.string(forType:.string)==sample,"copy from history")
        clips.poll(source:"test",bundleID:nil)
        check(clips.entries.count==1,"no self-capture")
        for marker in ["org.nspasteboard.ConcealedType","org.nspasteboard.TransientType","org.nspasteboard.AutoGeneratedType","public.file-url"] {
            write("do not store")
            board.setData(Data(),forType:.init(marker))
            clips.poll(source:"ignored",bundleID:nil)
        }
        write("password manager")
        clips.poll(source:"Passwords",bundleID:"com.apple.Passwords")
        check(clips.entries.count==1,"skip private types and file references")
        clips.setEnabled(false)
        write("do not collect while paused")
        clips.poll(source:"ignored",bundleID:nil)
        clips.setEnabled(true)
        clips.poll(source:"ignored",bundleID:nil)
        check(clips.entries.count==1,"pause and resume skips interim content")
        let png=try Data(contentsOf:URL(fileURLWithPath:".build/LaunchDock.iconset/icon_32x32.png"))
        board.clearContents()
        board.setData(png,forType:.png)
        clips.poll(source:"画图",bundleID:nil)
        check(clips.entries.count==2 && clips.entries.first?.image != nil,"image capture")
        check(clips.search("画图").count==1 && clips.search("图片").count==1,"image by source and type")
        clips.copy(clips.entries[0])
        check(board.data(forType:.png) != nil,"copy image")
        clips.remove(clips.entries[0].id)
        check(try again.read(now:Date()).count==1,"delete individual record")
        clips.prune(now:now.addingTimeInterval(7*86400+10))
        check(clips.entries.isEmpty && !fm.fileExists(atPath:records[0].path),"seven-day expiry removes stored file")
        write("watch automatically")
        try await Task.sleep(for:.milliseconds(1550))
        check(clips.entries.first?.text=="watch automatically","automatic change capture")
        clips.clear()
        check(try again.read(now:Date()).isEmpty && clips.entries.isEmpty,"clear without restoring")
        check(board.string(forType:.string)=="watch automatically","clearing history leaves system pasteboard alone")
        check(!fm.fileExists(atPath:tmp.appendingPathComponent("names-v2.idx").path),"no index file")

        // Verify SystemGestureGuard save / suppress / restore round-trip on isolated domains
        let sgSuite = "LaunchDock-Test-SG-" + UUID().uuidString
        let dockSuite = "LaunchDock-Test-Dock-" + UUID().uuidString
        let tpSuite = "LaunchDock-Test-TP-" + UUID().uuidString
        let btSuite = "LaunchDock-Test-BT-" + UUID().uuidString
        defer {
            for d in [sgSuite, dockSuite, tpSuite, btSuite] {
                UserDefaults(suiteName: d)?.removePersistentDomain(forName: d)
            }
        }
        CFPreferencesSetValue("TrackpadFourFingerPinchGesture" as CFString, NSNumber(value: 2), tpSuite as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(tpSuite as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)

        let guardObj = SystemGestureGuard(
            prefs: prefs,
            systemGesturesDomain: sgSuite,
            dockDomain: dockSuite,
            trackpadDomain: tpSuite,
            btTrackpadDomain: btSuite,
            postSystemNotifications: false
        )
        guardObj.setSuppressSystemAppsPinch(true)
        let sgApps = CFPreferencesCopyAppValue("showApplications" as CFString, sgSuite as CFString) as? Bool
        let dockLaunch = CFPreferencesCopyAppValue("showLaunchpadGestureEnabled" as CFString, dockSuite as CFString) as? Bool
        let tpFour = (CFPreferencesCopyAppValue("TrackpadFourFingerPinchGesture" as CFString, tpSuite as CFString) as? NSNumber)?.intValue
        check(sgApps == false && dockLaunch == false && tpFour == 0, "system Apps pinch suppressed across touch and trackpad domains")

        guardObj.setPanelVisible(true)
        let sgDeskOpen = CFPreferencesCopyAppValue("showDesktop" as CFString, sgSuite as CFString) as? Bool
        check(sgDeskOpen == false, "system Show Desktop suppressed while panel is visible")

        guardObj.restoreAll()
        let sgAppsRestored = CFPreferencesCopyAppValue("showApplications" as CFString, sgSuite as CFString)
        let sgDeskRestored = CFPreferencesCopyAppValue("showDesktop" as CFString, sgSuite as CFString)
        let tpFourRestored = (CFPreferencesCopyAppValue("TrackpadFourFingerPinchGesture" as CFString, tpSuite as CFString) as? NSNumber)?.intValue
        check(sgAppsRestored == nil && sgDeskRestored == nil && tpFourRestored == 2, "system gesture preferences cleanly restored on exit")

        print("PASS \(n) product checks")
    }
}
