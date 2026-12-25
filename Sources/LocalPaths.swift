import Foundation
import Darwin

/// Accept only paths on the startup volume. A path string is screened before
/// any filesystem lookup. The mount table is a cached kernel snapshot, not
/// a scan of volumes. No path is resolved by following a symbolic link.
struct LocalPaths {
    static let home=NSHomeDirectory()
    static let applications=["/Applications","/Applications/Utilities","/System/Applications",
                             "/System/Applications/Utilities",home+"/Applications",home+"/Applications/Chrome Apps.localized"]
    static let finder="/System/Library/CoreServices/Finder.app"
    static let safari="/Applications/Safari.app"
    private static let safariSystem="/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"

    static func descendant(_ path:String, of root:String)->Bool {
        path==root || path.hasPrefix(root+"/")
    }
    static func allowedFolderName(_ path:String)->Bool {
        guard home.hasPrefix("/Users/"),descendant(path,of:home),
              !path.utf8.contains(0),!path.contains("//"),
              !path.split(separator:"/").contains(where:{$0=="." || $0==".."}) else {return false}
        let lower=path.lowercased()
        return !descendant(lower,of:home.lowercased()+"/library/cloudstorage") &&
               !descendant(lower,of:home.lowercased()+"/library/mobile documents")
    }

    private static func mountAllowed(_ path:String, systemSafari:Bool=false)->Bool {
        let n=getfsstat(nil,0,MNT_NOWAIT)
        guard n>0,n<16384 else {return false}
        var table=Array<statfs>(repeating:statfs(),count:Int(n)+8)
        let capacity=Int32(table.count*MemoryLayout<statfs>.stride)
        let read=table.withUnsafeMutableBufferPointer {getfsstat($0.baseAddress,capacity,MNT_NOWAIT)}
        guard read>0,read<table.count else {return false}
        let folded=path.lowercased()
        for i in 0..<Int(read) {
            let mount=withUnsafeBytes(of:&table[i].f_mntonname) {
                String(decoding:$0.prefix(while:{$0 != 0}),as:UTF8.self)
            }
            if mount=="/" || mount=="/System/Volumes/Data" {continue}
            if systemSafari && mount=="/System/Volumes/Preboot" {continue}
            let key=mount.lowercased()
            if descendant(folded,of:key) || descendant("/system/volumes/data"+folded,of:key) {
                return false
            }
        }
        return true
    }

    /// Only open directory handles for validation. Reject symlinks in any
    /// component, non-directories, and folders outside the system volume.
    private static func directory(_ path:String, systemSafari:Bool=false)->Bool {
        guard mountAllowed(path,systemSafari:systemSafari) else {return false}
        let fd=Darwin.open(path,O_EVTONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
        guard fd>=0 else {return false}
        defer {close(fd)}
        var target=stat(),root=stat()
        let systemRoot=systemSafari ? "/System/Volumes/Preboot" : "/"
        return fstat(fd,&target)==0 && stat(systemRoot,&root)==0 && root.st_dev==target.st_dev
    }

    static func folder(_ path:String)->Bool {
        allowedFolderName(path) && directory(path)
    }

    static func appRoot(_ path:String)->Bool {
        applications.contains(path) && directory(path)
    }
    static func application(_ path:String)->String? {
        if path==safari && directory(safariSystem,systemSafari:true) {return safariSystem}
        let parent=(path as NSString).deletingLastPathComponent
        guard path==finder || (applications.contains(parent) && path.lowercased().hasSuffix(".app") &&
                  path.split(separator:"/").allSatisfy({$0 != ".." && $0 != "."})) else {return nil}
        return directory(path) ? path : nil
    }

    /// Only the launcher's own named state may be used for persistence.
    static func canUseStorage(_ url:URL)->Bool {
        let target=url.path
        guard allowedFolderName(target),mountAllowed(target) else {return false}
        var prefix=home
        guard directory(prefix) else {return false}
        for component in target.dropFirst(home.count).split(separator:"/") {
            prefix+="/"+component
            var entry=stat()
            if lstat(prefix,&entry) != 0 {return errno==ENOENT}
            if entry.st_mode & S_IFMT != S_IFDIR {return false}
        }
        return directory(target)
    }
}
