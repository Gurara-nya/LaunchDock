import AppKit
import Foundation

/// Prevents macOS's built-in pinch-to-Apps (`com.apple.SystemGestures.showApplications`
/// and `com.apple.dock.showLaunchpadGestureEnabled`) and spread-to-Show-Desktop
/// (`showDesktop` / `showDesktopGestureEnabled`) from overlapping with LaunchDock's
/// 4/5-finger gestures. Saves the user's original preference values once and restores
/// them cleanly when disabled or when LaunchDock exits.
@MainActor final class SystemGestureGuard {
    struct StoredBool: Codable, Equatable {
        let existed: Bool
        let value: Bool
    }
    struct StoredInt: Codable, Equatable {
        let existed: Bool
        let value: Int
    }
    struct Backup: Codable, Equatable {
        var touchShowApplications: StoredBool
        var touchShowDesktop: StoredBool
        var dockShowLaunchpad: StoredBool
        var dockShowDesktop: StoredBool
        var trackpadFourFingerPinch: StoredInt
        var trackpadFiveFingerPinch: StoredInt
        var btTrackpadFourFingerPinch: StoredInt
        var btTrackpadFiveFingerPinch: StoredInt
    }

    private enum Domain {
        static let systemGestures = "com.apple.SystemGestures"
        static let dock = "com.apple.dock"
        static let trackpad = "com.apple.AppleMultitouchTrackpad"
        static let btTrackpad = "com.apple.driver.AppleBluetoothMultitouch.trackpad"
    }

    private let backupKey = "v3.savedSystemGestures"
    private let prefs: UserDefaults
    private let systemGesturesDomain: String
    private let dockDomain: String
    private let trackpadDomain: String
    private let btTrackpadDomain: String
    private let postSystemNotifications: Bool

    private var suppressAppsActive = false
    private var suppressDesktopActive = false
    private var restoreDesktopTask: Task<Void, Never>?

    init(
        prefs: UserDefaults = .standard,
        systemGesturesDomain: String = Domain.systemGestures,
        dockDomain: String = Domain.dock,
        trackpadDomain: String = Domain.trackpad,
        btTrackpadDomain: String = Domain.btTrackpad,
        postSystemNotifications: Bool = true
    ) {
        self.prefs = prefs
        self.systemGesturesDomain = systemGesturesDomain
        self.dockDomain = dockDomain
        self.trackpadDomain = trackpadDomain
        self.btTrackpadDomain = btTrackpadDomain
        self.postSystemNotifications = postSystemNotifications
    }

    /// Ensures any leftover temporary Show-Desktop suppression from an abnormal exit
    /// is restored cleanly on startup.
    func recoverIfNeeded(shouldSuppressApps: Bool) {
        if let backup = loadBackup() {
            restoreBool(backup.touchShowDesktop, key: "showDesktop", domain: systemGesturesDomain)
            restoreBool(backup.dockShowDesktop, key: "showDesktopGestureEnabled", domain: dockDomain)
            if !shouldSuppressApps {
                restoreAll()
            } else {
                suppressAppsActive = true
                applyAppsSuppression()
            }
        } else if shouldSuppressApps {
            setSuppressSystemAppsPinch(true)
        }
    }

    /// Suppresses (or restores) system pinch-to-Apps on both touchscreen and trackpad.
    func setSuppressSystemAppsPinch(_ enabled: Bool) {
        if enabled {
            ensureBackupSaved()
            suppressAppsActive = true
            applyAppsSuppression()
        } else {
            restoreAll()
        }
    }

    /// Temporarily suppresses macOS's spread-to-Show-Desktop gesture ONLY while
    /// LaunchDock is visible / interacting with a spread-to-close gesture, restoring
    /// the user's Show Desktop gesture right after the panel dismisses.
    func setPanelVisible(_ visible: Bool) {
        guard suppressAppsActive else { return }
        restoreDesktopTask?.cancel()
        restoreDesktopTask = nil

        if visible {
            guard !suppressDesktopActive else { return }
            ensureBackupSaved()
            suppressDesktopActive = true
            writeBool(false, key: "showDesktop", domain: systemGesturesDomain)
            writeBool(false, key: "showDesktopGestureEnabled", domain: dockDomain)
            synchronize(domains: [systemGesturesDomain, dockDomain], notifyDock: true, notifyTrackpad: false)
        } else {
            guard suppressDesktopActive else { return }
            // Keep Show Desktop suppressed briefly while fingers finish lifting off the glass.
            restoreDesktopTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard let self, !Task.isCancelled else { return }
                self.restoreDesktopOnly()
            }
        }
    }

    /// Restores every backed-up system preference to its exact original state.
    func restoreAll() {
        restoreDesktopTask?.cancel()
        restoreDesktopTask = nil
        suppressAppsActive = false
        suppressDesktopActive = false

        guard let backup = loadBackup() else { return }
        restoreBool(backup.touchShowApplications, key: "showApplications", domain: systemGesturesDomain)
        restoreBool(backup.touchShowDesktop, key: "showDesktop", domain: systemGesturesDomain)
        restoreBool(backup.dockShowLaunchpad, key: "showLaunchpadGestureEnabled", domain: dockDomain)
        restoreBool(backup.dockShowDesktop, key: "showDesktopGestureEnabled", domain: dockDomain)
        restoreInt(backup.trackpadFourFingerPinch, key: "TrackpadFourFingerPinchGesture", domain: trackpadDomain)
        restoreInt(backup.trackpadFiveFingerPinch, key: "TrackpadFiveFingerPinchGesture", domain: trackpadDomain)
        restoreInt(backup.btTrackpadFourFingerPinch, key: "TrackpadFourFingerPinchGesture", domain: btTrackpadDomain)
        restoreInt(backup.btTrackpadFiveFingerPinch, key: "TrackpadFiveFingerPinchGesture", domain: btTrackpadDomain)

        synchronize(
            domains: [systemGesturesDomain, dockDomain, trackpadDomain, btTrackpadDomain],
            notifyDock: true,
            notifyTrackpad: true
        )
        prefs.removeObject(forKey: backupKey)
    }

    static func openSystemGestureSettings(hasTouchscreen: Bool) {
        let candidates = hasTouchscreen
            ? [
                "x-apple.systempreferences:com.apple.Touch-Settings.extension",
                "x-apple.systempreferences:com.apple.Trackpad-Settings.extension"
            ]
            : [
                "x-apple.systempreferences:com.apple.Trackpad-Settings.extension"
            ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    // MARK: - Internal CFPreferences helpers

    private func applyAppsSuppression() {
        writeBool(false, key: "showApplications", domain: systemGesturesDomain)
        writeBool(false, key: "showLaunchpadGestureEnabled", domain: dockDomain)
        writeInt(0, key: "TrackpadFourFingerPinchGesture", domain: trackpadDomain)
        writeInt(0, key: "TrackpadFiveFingerPinchGesture", domain: trackpadDomain)
        writeInt(0, key: "TrackpadFourFingerPinchGesture", domain: btTrackpadDomain)
        writeInt(0, key: "TrackpadFiveFingerPinchGesture", domain: btTrackpadDomain)
        synchronize(
            domains: [systemGesturesDomain, dockDomain, trackpadDomain, btTrackpadDomain],
            notifyDock: true,
            notifyTrackpad: true
        )
    }

    private func restoreDesktopOnly() {
        suppressDesktopActive = false
        guard let backup = loadBackup() else { return }
        restoreBool(backup.touchShowDesktop, key: "showDesktop", domain: systemGesturesDomain)
        restoreBool(backup.dockShowDesktop, key: "showDesktopGestureEnabled", domain: dockDomain)
        synchronize(domains: [systemGesturesDomain, dockDomain], notifyDock: true, notifyTrackpad: false)
    }

    private func ensureBackupSaved() {
        if loadBackup() != nil { return }
        let backup = Backup(
            touchShowApplications: readBool(key: "showApplications", domain: systemGesturesDomain),
            touchShowDesktop: readBool(key: "showDesktop", domain: systemGesturesDomain),
            dockShowLaunchpad: readBool(key: "showLaunchpadGestureEnabled", domain: dockDomain),
            dockShowDesktop: readBool(key: "showDesktopGestureEnabled", domain: dockDomain),
            trackpadFourFingerPinch: readInt(key: "TrackpadFourFingerPinchGesture", domain: trackpadDomain),
            trackpadFiveFingerPinch: readInt(key: "TrackpadFiveFingerPinchGesture", domain: trackpadDomain),
            btTrackpadFourFingerPinch: readInt(key: "TrackpadFourFingerPinchGesture", domain: btTrackpadDomain),
            btTrackpadFiveFingerPinch: readInt(key: "TrackpadFiveFingerPinchGesture", domain: btTrackpadDomain)
        )
        if let encoded = try? JSONEncoder().encode(backup) {
            prefs.set(encoded, forKey: backupKey)
        }
    }

    private func loadBackup() -> Backup? {
        guard let data = prefs.data(forKey: backupKey) else { return nil }
        return try? JSONDecoder().decode(Backup.self, from: data)
    }

    private func readBool(key: String, domain: String) -> StoredBool {
        CFPreferencesAppSynchronize(domain as CFString)
        guard let raw = CFPreferencesCopyAppValue(key as CFString, domain as CFString) else {
            return StoredBool(existed: false, value: true)
        }
        if let num = raw as? NSNumber {
            return StoredBool(existed: true, value: num.boolValue)
        }
        return StoredBool(existed: false, value: true)
    }

    private func readInt(key: String, domain: String) -> StoredInt {
        CFPreferencesAppSynchronize(domain as CFString)
        guard let raw = CFPreferencesCopyAppValue(key as CFString, domain as CFString) else {
            return StoredInt(existed: false, value: 0)
        }
        if let num = raw as? NSNumber {
            return StoredInt(existed: true, value: num.intValue)
        }
        return StoredInt(existed: false, value: 0)
    }

    private func writeBool(_ value: Bool, key: String, domain: String) {
        CFPreferencesSetValue(
            key as CFString,
            value as CFBoolean,
            domain as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    private func writeInt(_ value: Int, key: String, domain: String) {
        CFPreferencesSetValue(
            key as CFString,
            NSNumber(value: value),
            domain as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    private func restoreBool(_ stored: StoredBool, key: String, domain: String) {
        CFPreferencesSetValue(
            key as CFString,
            stored.existed ? (stored.value as CFBoolean) : nil,
            domain as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    private func restoreInt(_ stored: StoredInt, key: String, domain: String) {
        CFPreferencesSetValue(
            key as CFString,
            stored.existed ? NSNumber(value: stored.value) : nil,
            domain as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    private func synchronize(domains: [String], notifyDock: Bool, notifyTrackpad: Bool) {
        for d in domains {
            CFPreferencesSynchronize(d as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        guard postSystemNotifications else { return }
        let dist = CFNotificationCenterGetDistributedCenter()
        if notifyTrackpad {
            CFNotificationCenterPostNotification(
                dist,
                CFNotificationName("com.apple.AppleMultitouchTrackpadDomainDidChangeNotification" as CFString),
                nil, nil, true
            )
        }
        if notifyDock {
            CFNotificationCenterPostNotification(
                dist,
                CFNotificationName("com.apple.dock.prefschanged" as CFString),
                nil, nil, true
            )
        }
    }
}
