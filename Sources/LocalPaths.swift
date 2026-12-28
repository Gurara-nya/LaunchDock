import Foundation
import Darwin

/// Accept only paths on the startup volume. A path string is screened before
/// any filesystem lookup. The mount table is a cached kernel snapshot, not
/// a scan of volumes. No path is resolved by following a symbolic link.
struct LocalPaths {
    /// One kernel mount-table snapshot reused across a full application scan so
    /// refreshing 80+ apps performs 1 getfsstat pair instead of 160+.
    struct MountSnapshot: Sendable {
        let disallowedMounts: [String]
        let valid: Bool

        init() {
            let n = getfsstat(nil, 0, MNT_NOWAIT)
            guard n > 0, n < 16384 else {
                disallowedMounts = []
                valid = false
                return
            }
            var table = Array<statfs>(repeating: statfs(), count: Int(n) + 8)
            let capacity = Int32(table.count * MemoryLayout<statfs>.stride)
            let read = table.withUnsafeMutableBufferPointer { getfsstat($0.baseAddress, capacity, MNT_NOWAIT) }
            guard read > 0, read < table.count else {
                disallowedMounts = []
                valid = false
                return
            }
            var mounts: [String] = []
            mounts.reserveCapacity(Int(read))
            for i in 0..<Int(read) {
                let mount = withUnsafeBytes(of: &table[i].f_mntonname) {
                    String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
                }
                if mount == "/" || mount == "/System/Volumes/Data" { continue }
                mounts.append(mount.lowercased())
            }
            disallowedMounts = mounts
            valid = true
        }

        func allows(_ path: String, systemSafari: Bool = false) -> Bool {
            guard valid else { return false }
            let folded = path.lowercased()
            let dataFolded = "/system/volumes/data" + folded
            for key in disallowedMounts {
                if systemSafari && key == "/system/volumes/preboot" { continue }
                if LocalPaths.descendant(folded, of: key) || LocalPaths.descendant(dataFolded, of: key) {
                    return false
                }
            }
            return true
        }
    }

    static let home = NSHomeDirectory()
    static let userApplications = [
        "/Applications",
        "/Applications/Utilities",
        home + "/Applications",
        home + "/Applications/Chrome Apps.localized"
    ]
    static let applications = [
        "/Applications", "/Applications/Utilities",
        "/System/Applications", "/System/Applications/Utilities",
        home + "/Applications", home + "/Applications/Chrome Apps.localized"
    ]
    static let finder = "/System/Library/CoreServices/Finder.app"
    static let safari = "/Applications/Safari.app"
    private static let safariSystem = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"

    static func descendant(_ path: String, of root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    static func isUserInstalledApp(_ path: String) -> Bool {
        guard path != safari && path != finder else { return false }
        let parent = (path as NSString).deletingLastPathComponent
        return userApplications.contains(parent)
    }

    static func allowedFolderName(_ path: String) -> Bool {
        guard home.hasPrefix("/Users/"), descendant(path, of: home),
              !path.utf8.contains(0), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return false }
        let lower = path.lowercased()
        return !descendant(lower, of: home.lowercased() + "/library/cloudstorage") &&
               !descendant(lower, of: home.lowercased() + "/library/mobile documents")
    }

    /// Only open directory handles for validation. Reject symlinks in any
    /// component, non-directories, and folders outside the system volume.
    private static func directory(_ path: String, mounts: MountSnapshot, systemSafari: Bool = false) -> Bool {
        guard mounts.allows(path, systemSafari: systemSafari) else { return false }
        let fd = Darwin.open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var target = stat(), root = stat()
        let systemRoot = systemSafari ? "/System/Volumes/Preboot" : "/"
        return fstat(fd, &target) == 0 && stat(systemRoot, &root) == 0 && root.st_dev == target.st_dev
    }

    static func folder(_ path: String) -> Bool {
        allowedFolderName(path) && directory(path, mounts: MountSnapshot())
    }

    static func appRoot(_ path: String) -> Bool {
        appRoot(path, mounts: MountSnapshot())
    }

    static func appRoot(_ path: String, mounts: MountSnapshot) -> Bool {
        applications.contains(path) && directory(path, mounts: mounts)
    }

    static func application(_ path: String) -> String? {
        application(path, mounts: MountSnapshot())
    }

    static func application(_ path: String, mounts: MountSnapshot) -> String? {
        if path == safari && directory(safariSystem, mounts: mounts, systemSafari: true) { return safariSystem }
        let parent = (path as NSString).deletingLastPathComponent
        guard path == finder || (applications.contains(parent) && path.lowercased().hasSuffix(".app") &&
                  path.split(separator: "/").allSatisfy({ $0 != ".." && $0 != "." })) else { return nil }
        return directory(path, mounts: mounts) ? path : nil
    }

    /// Only the launcher's own named state may be used for persistence.
    static func canUseStorage(_ url: URL) -> Bool {
        let target = url.path
        let mounts = MountSnapshot()
        guard allowedFolderName(target), mounts.allows(target) else { return false }
        var prefix = home
        guard directory(prefix, mounts: mounts) else { return false }
        for component in target.dropFirst(home.count).split(separator: "/") {
            prefix += "/" + component
            var entry = stat()
            if lstat(prefix, &entry) != 0 { return errno == ENOENT }
            if entry.st_mode & S_IFMT != S_IFDIR { return false }
        }
        return directory(target, mounts: mounts)
    }
}
