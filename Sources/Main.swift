import AppKit
import Carbon
import ServiceManagement

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var host: WindowHost?
    private var hotkey: EventHotKeyRef?
    private var clipboardKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let pinch = TrackpadController()
    private let systemGestures = SystemGestureGuard()
    private let loginMenu = NSMenuItem(title: "登录时启动", action: #selector(toggleLogin), keyEquivalent: "")
    private let gestureMenu = NSMenuItem(title: "四指捏合", action: #selector(togglePinch), keyEquivalent: "")
    private let suppressMenu = NSMenuItem(title: "屏蔽系统捏合展开 Apps", action: #selector(toggleSuppressSystemGestures), keyEquivalent: "")
    private var listeners: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let fm = FileManager.default
        let prefs = UserDefaults.standard
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LaunchDock", isDirectory: true)
        let vault = try? ClipVault(directory: support.appendingPathComponent("History-v3"), key: ClipKey.local())
        let history = ClipHistory(vault: vault, pasteboard: .general, prefs: prefs)
        prefs.removeObject(forKey: "v2.root")
        let model = Launcher(prefs: prefs, history: history)
        host = WindowHost(model)
        makeMenu()
        model.hotKeyReady = registerShortcut()
        model.toggleLogin = { [weak self] in self?.toggleLogin() }
        model.togglePinch = { [weak self] in self?.togglePinch() }
        model.onSuppressSystemGesturesChanged = { [weak self] _ in
            self?.syncSystemGestureGuard()
        }
        model.openSystemGestureSettings = { [weak model] in
            SystemGestureGuard.openSystemGestureSettings(hasTouchscreen: model?.hasTouchscreen ?? false)
        }
        host?.onPanelVisibilityChanged = { [weak self] visible in
            self?.systemGestures.setPanelVisible(visible)
        }
        model.start()
        updateLoginMenu()
        setupTouchGestures(initialBoot: true)
        if !model.hotKeyReady { model.showNotice("⌃⌥空格 已被占用，请从程序坞打开") }

        let center = NSWorkspace.shared.notificationCenter
        listeners.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pinch.stop(); self?.host?.model.history.stop() }
        })
        listeners.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                self?.setupTouchGestures(initialBoot: false)
                self?.host?.model.history.start()
            }
        })

        let openedAtLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        if !openedAtLogin { host?.show() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        host?.show()
        return true
    }

    func applicationDidResignActive(_ notification: Notification) { host?.hide() }

    func applicationWillTerminate(_ notification: Notification) {
        pinch.stop()
        systemGestures.restoreAll()
        host?.model.stop()
        for observer in listeners { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let clipboardKey { UnregisterEventHotKey(clipboardKey) }
        if let handler { RemoveEventHandler(handler) }
    }

    private func registerShortcut() -> Bool {
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, ref in
            guard let event, let ref else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let err = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard err == noErr, key.signature == 0x4c443232 else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<AppDelegate>.fromOpaque(ref).takeUnretainedValue()
            let keyID = key.id
            DispatchQueue.main.async {
                if keyID == 2 { owner.host?.showHistory() } else { owner.host?.toggle() }
            }
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { return false }
        host?.model.clipboardKeyReady = RegisterEventHotKey(
            UInt32(kVK_ANSI_V), UInt32(controlKey | optionKey),
            EventHotKeyID(signature: 0x4c443232, id: 2),
            GetApplicationEventTarget(), 0, &clipboardKey
        ) == noErr
        return RegisterEventHotKey(
            UInt32(kVK_Space), UInt32(controlKey | optionKey),
            EventHotKeyID(signature: 0x4c443232, id: 1),
            GetApplicationEventTarget(), 0, &hotkey
        ) == noErr
    }

    private func updateLoginMenu() {
        let enabled = SMAppService.mainApp.status == .enabled
        host?.model.launchAtLogin = enabled
        loginMenu.state = enabled ? .on : .off
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() }
            else if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            else { try service.register() }
            updateLoginMenu()
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { host?.model.showNotice(error.localizedDescription) }
    }

    private func syncSystemGestureGuard(initialBoot: Bool = false) {
        guard let host else { return }
        let shouldSuppress = host.model.pinchEnabled && host.model.suppressSystemGestures
        suppressMenu.state = host.model.suppressSystemGestures ? .on : .off
        if initialBoot {
            systemGestures.recoverIfNeeded(shouldSuppressApps: shouldSuppress)
        } else {
            systemGestures.setSuppressSystemAppsPinch(shouldSuppress)
        }
    }

    private func applyTouchSources(_ mask: LDInputSourceMask, enabled: Bool, initialBoot: Bool = false) {
        guard let host else { return }
        host.model.hasTrackpad = mask.contains(.trackpad)
        host.model.hasTouchscreen = mask.contains(.touchscreen)
        let connected = enabled && !mask.isEmpty
        host.model.pinchEnabled = connected
        gestureMenu.title = host.model.gestureLabel
        gestureMenu.state = connected ? .on : .off
        syncSystemGestureGuard(initialBoot: initialBoot)
    }

    private func setupTouchGestures(initialBoot: Bool) {
        guard let host else { return }
        let enabled = UserDefaults.standard.object(forKey: "v2.pinch") as? Bool ?? true
        pinch.stop()
        if enabled {
            let initialMask = pinch.start(host: host) { [weak self] updatedMask in
                self?.applyTouchSources(updatedMask, enabled: true)
            }
            applyTouchSources(initialMask, enabled: true, initialBoot: initialBoot)
            if initialMask.isEmpty {
                host.model.showNotice("未检测到触控板或触屏，可使用 ⌃⌥空格")
            }
        } else {
            applyTouchSources([], enabled: false, initialBoot: initialBoot)
        }
    }

    @objc private func togglePinch() {
        let next = !(UserDefaults.standard.object(forKey: "v2.pinch") as? Bool ?? true)
        UserDefaults.standard.set(next, forKey: "v2.pinch")
        setupTouchGestures(initialBoot: false)
    }

    @objc private func toggleSuppressSystemGestures() {
        guard let host else { return }
        host.model.suppressSystemGestures.toggle()
    }

    @objc private func revealPanel() { host?.show() }
    @objc private func closePanel() { host?.hide() }
    @objc private func pinFolder() { host?.show(); host?.pickFolder() }
    @objc private func showClipboard() { host?.showHistory() }
    @objc private func refresh() { host?.model.scanApps() }

    private func makeMenu() {
        let bar = NSMenu()
        func submenu(_ name: String) -> NSMenu {
            let root = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: name)
            root.submenu = menu; bar.addItem(root)
            return menu
        }
        let app = submenu("LaunchDock")
        app.addItem(withTitle: "关于 LaunchDock", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        loginMenu.target = self
        app.addItem(loginMenu)
        gestureMenu.target = self
        app.addItem(gestureMenu)
        suppressMenu.target = self
        app.addItem(suppressMenu)
        app.addItem(.separator())
        app.addItem(withTitle: "剪贴板历史", action: #selector(showClipboard), keyEquivalent: "V").target = self
        app.addItem(withTitle: "固定文件夹…", action: #selector(pinFolder), keyEquivalent: ",").target = self
        app.addItem(withTitle: "刷新应用", action: #selector(refresh), keyEquivalent: "r").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "退出 LaunchDock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("文件")
        file.addItem(withTitle: "显示 LaunchDock", action: #selector(revealPanel), keyEquivalent: "k").target = self
        file.addItem(withTitle: "收起面板", action: #selector(closePanel), keyEquivalent: "w").target = self
        let edit = submenu("编辑")
        for (title, selector, key) in [("撤销", "undo:", "z"), ("重做", "redo:", "Z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(selector), keyEquivalent: key)
        }
        NSApp.mainMenu = bar
    }
}

@main enum LaunchDock {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--login-status") || CommandLine.arguments.contains("--enable-login-item") {
            let item = SMAppService.mainApp
            if CommandLine.arguments.contains("--enable-login-item") && item.status == .notRegistered {
                do { try item.register() } catch { print(error.localizedDescription); exit(1) }
            }
            let status = item.status
            print("LaunchDock login:", status == .enabled ? "enabled" : status == .requiresApproval ? "approval required" : "not registered (\(status.rawValue))")
            exit(status == .enabled ? 0 : 1)
        }
        if CommandLine.arguments.contains("--check-clipboard-storage") {
            do {
                let key = try ClipKey.local()
                guard key == (try ClipKey.local()) else { exit(1) }
                print("Local history key available in Keychain")
                print("Pasteboard access policy:", NSPasteboard.general.accessBehavior.rawValue)
            } catch { print("Keychain unavailable", (error as NSError).code); exit(1) }
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
