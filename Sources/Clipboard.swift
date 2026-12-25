import AppKit
import CryptoKit
import Security
import ImageIO
import UniformTypeIdentifiers

struct Clip: Identifiable, Codable {
    let id: UUID
    let date: Date
    let source: String
    let text: String?
    let image: Data?
    var bytes: Int { (text?.utf8.count ?? 0) + (image?.count ?? 0) }
    var title: String {
        guard let text else { return "图片" }
        return text.trimmingCharacters(in:.whitespacesAndNewlines)
            .prefix(180).replacingOccurrences(of:"\n",with:"  ")
    }
}

enum ClipKey {
    static func local() throws -> SymmetricKey {
        let query:[String:Any] = [
            kSecClass as String:kSecClassGenericPassword,
            kSecAttrService as String:"local.launchdock.desktop.Clipboard.v1",
            kSecAttrAccount as String:"clipboard-key",
            kSecAttrSynchronizable as String:false
        ]
        var lookup=query
        lookup[kSecReturnData as String]=true
        var value:CFTypeRef?
        let status=SecItemCopyMatching(lookup as CFDictionary,&value)
        if status == errSecSuccess,let data=value as? Data,data.count==32 {
            return SymmetricKey(data:data)
        }
        guard status == errSecItemNotFound else {throw NSError(domain:NSOSStatusErrorDomain,code:Int(status))}
        let key=SymmetricKey(size:.bits256)
        var item=query
        item[kSecAttrLabel as String]="LaunchDock 剪贴板"
        item[kSecAttrAccessible as String]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String]=key.withUnsafeBytes {Data($0)}
        let added=SecItemAdd(item as CFDictionary,nil)
        guard added==errSecSuccess else {throw NSError(domain:NSOSStatusErrorDomain,code:Int(added))}
        return key
    }
}

/// Each new item is a separate sealed record. A change never rewrites the
/// rest of the history. No plaintext file, database journal or search index.
struct ClipVault {
    static let lifetime:TimeInterval = 7*24*3600
    let directory:URL
    let key:SymmetricKey
    private let fm=FileManager.default

    init(directory:URL,key:SymmetricKey) throws {
        self.directory=directory
        self.key=key
        guard LocalPaths.canUseStorage(directory) else {throw CocoaError(.fileWriteNoPermission)}
        try fm.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let properties=try directory.resourceValues(forKeys:[.isSymbolicLinkKey,.isDirectoryKey])
        guard properties.isDirectory==true,properties.isSymbolicLink != true else {throw CocoaError(.fileWriteNoPermission)}
        try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:directory.path)
        var values=URLResourceValues()
        values.isExcludedFromBackup=true
        var folder=directory
        try? folder.setResourceValues(values)
    }
    private func file(_ id:UUID)->URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("clip")
    }
    private func files() throws -> [URL] {
        guard LocalPaths.folder(directory.path) else {throw CocoaError(.fileReadNoPermission)}
        return try fm.contentsOfDirectory(at:directory,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey])
            .filter { $0.pathExtension=="clip" && UUID(uuidString:$0.deletingPathExtension().lastPathComponent) != nil }
    }
    func put(_ entry:Clip)throws {
        guard LocalPaths.folder(directory.path) else {throw CocoaError(.fileWriteNoPermission)}
        let encoder=PropertyListEncoder()
        encoder.outputFormat = .binary
        let sealed=try AES.GCM.seal(encoder.encode(entry),using:key)
        guard let data=sealed.combined else {throw CocoaError(.fileWriteUnknown)}
        let url=file(entry.id)
        try data.write(to:url,options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    func read(now:Date)throws -> [Clip] {
        let cutoff=now.addingTimeInterval(-Self.lifetime)
        var result=[Clip]()
        for f in try files() {
            let prop=try f.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey])
            guard prop.isRegularFile==true,prop.isSymbolicLink != true else {continue}
            if let t=prop.contentModificationDate,t<=cutoff {try fm.removeItem(at:f); continue}
            guard (prop.fileSize ?? 0)<12_000_000 else {continue}
            let box=try AES.GCM.SealedBox(combined:Data(contentsOf:f))
            let bytes=try AES.GCM.open(box,using:key)
            let item=try PropertyListDecoder().decode(Clip.self,from:bytes)
            guard f.lastPathComponent==file(item.id).lastPathComponent else {continue}
            if item.date<=cutoff {try fm.removeItem(at:f)}
            else {result.append(item)}
        }
        return result.sorted{$0.date>$1.date}
    }
    func remove(_ id:UUID)throws {
        guard LocalPaths.folder(directory.path) else {throw CocoaError(.fileWriteNoPermission)}
        let target=file(id)
        do {try fm.removeItem(at:target)} catch CocoaError.fileNoSuchFile {}
    }
    func clear()throws {
        for f in try files() {try fm.removeItem(at:f)}
    }
}

@MainActor final class ClipHistory {
    private let board:NSPasteboard
    private let vault:ClipVault?
    private let prefs:UserDefaults
    private var last:Int
    private var timer:Timer?
    private var expiry:Timer?
    private var running=false
    private var waitingForPermission=false
    private(set) var entries=[Clip]()
    private(set) var enabled:Bool
    private(set) var message=""
    var onChange:(()->Void)?
    private let marker=NSPasteboard.PasteboardType("local.launchdock.copied")
    private static let privateTypes:Set<String>=[
        "org.nspasteboard.concealedtype","org.nspasteboard.transienttype",
        "org.nspasteboard.autogeneratedtype","com.agilebits.onepassword",
        "public.file-url","nsfilenamespboardtype","com.apple.pasteboard.promised-file-url",
        "com.apple.pasteboard.promised-file-content-type","nsfilespromisepboardtype","nsfilecontentspboardtype",
        "com.apple.finder.node","com.apple.finder.pboardtype","com.apple.alias-file","com.apple.bookmark"
    ]
    private static let excluded=["com.apple.finder","com.apple.passwords","com.apple.keychainaccess","com.1password.",
                                 "com.agilebits.","com.bitwarden.","org.keepassxc.","com.dashlane.",
                                 "com.lastpass.","com.keepassium.","com.apple.passwordmanager"]
    private static let maxBytes=64*1024*1024
    init(vault:ClipVault?,pasteboard:NSPasteboard,prefs:UserDefaults) {
        self.board=pasteboard
        self.vault=vault
        self.prefs=prefs
        last=pasteboard.changeCount
        enabled=prefs.object(forKey:"v3.recording") as? Bool ?? true
        if let vault {
            do {entries=try vault.read(now:Date())}
            catch {message="无法读取部分记录，请检查钥匙串"}
        } else {message="钥匙串不可用，暂时仅保存在内存"}
    }
    private func report(_ text:String) {
        if message != text {message=text;onChange?()}
    }
    func start() {
        running=true
        prune()
        scheduleExpiry()
        watch()
    }
    func stop() {
        running=false
        timer?.invalidate(); timer=nil
        expiry?.invalidate(); expiry=nil
    }
    func setEnabled(_ value:Bool) {
        enabled=value
        prefs.set(value,forKey:"v3.recording")
        waitingForPermission=false
        watch()
        onChange?()
    }
    private func watch() {
        timer?.invalidate()
        timer=nil
        last=board.changeCount
        guard enabled && running else {return}
        let t=Timer(timeInterval:0.75,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,self.board.changeCount != self.last else {return}
                let app=NSWorkspace.shared.frontmostApplication
                self.poll(source:app?.localizedName ?? "应用",bundleID:app?.bundleIdentifier)
            }
        }
        t.tolerance=0.15
        RunLoop.main.add(t,forMode:.common)
        timer=t
    }
    private func scheduleExpiry() {
        expiry?.invalidate()
        guard running,let oldest=entries.last else {return}
        let next=oldest.date.addingTimeInterval(ClipVault.lifetime)
        let t=Timer(fire:next,interval:0,repeats:false) { [weak self] _ in
            MainActor.assumeIsolated { self?.prune(); self?.scheduleExpiry() }
        }
        RunLoop.main.add(t,forMode:.common)
        expiry=t
    }
    func poll(source:String,bundleID:String?) {
        guard enabled,running else {return}
        let change=board.changeCount
        guard change != last else {return}
        last=change
        let id=(bundleID ?? "").lowercased()
        guard !Self.excluded.contains(where:{id.hasPrefix($0)}) else {return}
        if board.accessBehavior == .alwaysDeny || (waitingForPermission && board.accessBehavior == .ask) {
            report("请在系统设置中允许 LaunchDock 访问剪贴板")
            return
        }
        let types=Set((board.types ?? []).map{$0.rawValue.lowercased()})
        guard types.isDisjoint(with:Self.privateTypes), !types.contains(marker.rawValue),
              !types.contains(where:{$0.contains("file-url") || $0.contains("filepromise") || $0.contains("filecontents")}) else {return}
        guard types.contains("public.utf8-plain-text") || types.contains("nsstringpboardtype") ||
                types.contains("public.png") || types.contains("public.tiff") else {return}
        var text:String?
        var image:Data?
        if types.contains("public.utf8-plain-text") || types.contains("nsstringpboardtype"),
           let value=board.string(forType:.string),!value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            guard value.utf8.count<=262_144 else {return}
            text=value
        } else if let data=board.data(forType:.png) ?? board.data(forType:.tiff) {
            guard let png=Self.png(from:data) else {return}
            image=png
        } else {
            if board.accessBehavior == .ask || board.accessBehavior == .alwaysDeny {
                waitingForPermission=true
                report("请在系统设置中允许 LaunchDock 访问剪贴板")
            }
            return
        }
        guard board.changeCount==change,enabled,running else {return}
        waitingForPermission=false
        if message.contains("允许 LaunchDock") {message=""}
        let previous=entries.firstIndex { $0.text==text && $0.image==image }
        if previous==0 && entries.first?.source==source && Date().timeIntervalSince(entries[0].date)<1 {return}
        let entry=Clip(id:previous.map{entries[$0].id} ?? UUID(),date:Date(),source:source,text:text,image:image)
        do {try vault?.put(entry)}
        catch {message="未能写入本机记录，请检查可用空间"}
        if let previous {entries.remove(at:previous)}
        entries.insert(entry,at:0)
        var size=entries.reduce(0){$0+$1.bytes}
        while (entries.count>500 || size>Self.maxBytes),let removed=entries.popLast() {
            size-=removed.bytes
            erase(removed.id)
        }
        scheduleExpiry()
        onChange?()
    }
    private static func png(from bytes:Data)->Data? {
        guard bytes.count<=24_000_000,let src=CGImageSourceCreateWithData(bytes as CFData,nil),
              let props=CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],
              let w=props[kCGImagePropertyPixelWidth] as? Int,let h=props[kCGImagePropertyPixelHeight] as? Int,
              w>0,h>0,w<=10_000,h<=10_000,w*h<=20_000_000 else {return nil}
        if CGImageSourceGetType(src) as String? == UTType.png.identifier {
            return bytes.count<=10_000_000 ? bytes : nil
        }
        guard let rep=NSBitmapImageRep(data:bytes),let png=rep.representation(using:.png,properties:[:]),png.count<=10_000_000 else {return nil}
        return png
    }
    func search(_ query:String)->[Clip] {
        let q=query.trimmingCharacters(in:.whitespacesAndNewlines)
        return q.isEmpty ? entries : entries.filter {
            ($0.text ?? "图片 image png 截图").localizedCaseInsensitiveContains(q) || $0.source.localizedCaseInsensitiveContains(q)
        }
    }
    @discardableResult func copy(_ item:Clip)->Bool {
        guard entries.contains(where:{$0.id==item.id}) else {return false}
        let value=NSPasteboardItem()
        if let text=item.text {value.setString(text,forType:.string)}
        else if let image=item.image {value.setData(image,forType:.png)}
        else {return false}
        value.setData(Data(),forType:marker)
        board.clearContents()
        let success=board.writeObjects([value])
        last=board.changeCount
        return success
    }
    private func erase(_ id:UUID) {
        do {try vault?.remove(id)}
        catch {message="部分记录未能删除"}
    }
    func remove(_ id:UUID) {
        entries.removeAll{$0.id==id}
        erase(id)
        scheduleExpiry();onChange?()
    }
    func clear() {
        last=board.changeCount
        do {try vault?.clear(); entries.removeAll()}
        catch {message="未能清空全部记录"}
        scheduleExpiry();onChange?()
    }
    func prune(now:Date=Date()) {
        let cutoff=now.addingTimeInterval(-ClipVault.lifetime)
        guard let oldest=entries.last,oldest.date<=cutoff else {return}
        while let item=entries.last,item.date<=cutoff {
            entries.removeLast()
            erase(item.id)
        }
        scheduleExpiry();onChange?()
    }
}
