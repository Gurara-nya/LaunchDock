import AppKit
import SwiftUI

final class LauncherWindow: NSPanel, DirectEventWindow {
    var eventInterceptor: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    func dispatchDirectEvent(_ event: NSEvent) {
        super.sendEvent(event)
    }

    override func sendEvent(_ event: NSEvent) {
        if let eventInterceptor, eventInterceptor(event) {
            return
        }
        super.sendEvent(event)
    }
}

@MainActor final class WindowHost: NSObject, NSWindowDelegate {
    let model: Launcher
    let panel: LauncherWindow
    var onPanelVisibilityChanged: ((Bool) -> Void)?

    private let container: TouchHostContainerView
    private let motionView: NSView
    private let swipe = SwipeFeedback()
    private var touchInteraction: TouchInteractionController!
    private var events: Any?
    private var appearanceObserver: NSKeyValueObservation?
    private var prior: NSRunningApplication?
    private var display: NSScreen?
    private var presenting = false
    private var presentingTask: Task<Void, Never>?
    private var closing = false
    private var restoreFocusTask: Task<Void, Never>?
    private let motion = PanelMotion()
    private var interactive: Bool?
    private var scrollX: CGFloat = 0
    private var scrollY: CGFloat = 0
    private var swiped = false
    private var magnification: CGFloat = 0
    private var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Transparent margin around the visible card so pinch scale (> 1.0),
    /// pop lift, and spring overshoots never clip against NSWindow bounds.
    static let bleed: CGFloat = 32

    /// Current GPU layer opacity (panel.alphaValue stays fixed at 1.0 to avoid WindowServer IPC).
    var visualOpacity: CGFloat {
        CGFloat(motionView.layer?.opacity ?? 0)
    }

    /// Visible card frame in window coordinates (inset by bleed from panel.frame).
    var cardFrameInWindow: NSRect {
        motionView.frame
    }

    init(_ model: Launcher) {
        self.model = model
        let cardSize = NSSize(width: 650, height: 590)
        let windowSize = NSSize(width: cardSize.width + Self.bleed * 2, height: cardSize.height + Self.bleed * 2)
        let windowRect = NSRect(origin: .zero, size: windowSize)
        let cardRect = NSRect(x: Self.bleed, y: Self.bleed, width: cardSize.width, height: cardSize.height)
        panel = LauncherWindow(
            contentRect: windowRect,
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        container = TouchHostContainerView(frame: windowRect)
        motionView = NSView(frame: cardRect)
        super.init()

        model.effectiveLightweight = RenderPerformance.resolveLightweight(model.renderPreference)
        panel.title = "LaunchDock"
        panel.delegate = self
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.alphaValue = 1
        panel.hasShadow = !model.effectiveLightweight
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.animationBehavior = .none

        let hosting = NSHostingView(rootView: LauncherPanel(model: model, swipe: swipe))
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: cardSize)
        hosting.autoresizingMask = [.width, .height]
        motionView.wantsLayer = true
        motionView.autoresizingMask = [.width, .height]
        motionView.addSubview(hosting)
        container.autoresizingMask = [.width, .height]
        container.contentCardView = motionView
        container.addSubview(motionView)
        panel.contentView = container
        resize()
        refreshLayerChrome()

        appearanceObserver = panel.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refreshLayerChrome() }
        }

        touchInteraction = TouchInteractionController(
            window: panel,
            container: container,
            onNavigate: { [weak self] right in
                self?.navigate(right: right) ?? false
            },
            onHorizontalPreview: { [weak self] dx, ending in
                guard let self else { return }
                if ending || dx == 0 {
                    if self.swipe.offsetX != 0 {
                        withAnimation(self.reduced ? nil : .spring(duration: 0.22, bounce: 0.08)) {
                            self.swipe.offsetX = 0
                        }
                    }
                    return
                }
                let canMove = (dx < 0 && !self.model.historyOnly) || (dx > 0 && self.model.historyOnly)
                let damped = canMove
                    ? TouchDragClassifier.rubberBand(dx, limit: 72)
                    : TouchDragClassifier.rubberBand(dx * 0.25, limit: 22)
                if abs(self.swipe.offsetX - damped) >= 0.5 {
                    self.swipe.offsetX = damped
                }
            }
        )
        container.onDirectTouchCountChanged = { [weak self] count in
            if count >= 2 {
                self?.touchInteraction.cancelForMultiTouch()
            }
        }
        panel.eventInterceptor = { [weak self] event in
            guard let self, !self.model.insideModal else { return false }
            return self.touchInteraction.intercept(event)
        }

        model.dismiss = { [weak self] in self?.hide() }
        model.addFolders = { [weak self] in self?.pickFolder() }
        model.clearHistory = { [weak self] in self?.confirmClear() }
        model.onAppsScanned = { [weak self, weak model] apps, invalidated in
            let priority = (model?.pins ?? []) + (model?.recentApps.map(\.path) ?? [])
            IconStore.prefetch(apps, priorityPaths: priority, invalidatedPaths: invalidated)
            // Pre-warm grid layout off-screen before the first pinch fly-in.
            self?.container.layoutSubtreeIfNeeded()
        }
        model.onRenderPreferenceChanged = { [weak self] pref in
            self?.applyRenderPreference(pref)
        }

        events = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel, .magnify, .swipe]) { [weak self] event in
            guard let self, !self.model.insideModal, self.panel.isKeyWindow, event.window === self.panel else { return event }
            if event.type == .magnify || event.type == .scrollWheel || event.type == .swipe {
                return self.gesture(event) ? nil : event
            }
            if event.type != .keyDown {
                let cardPoint = self.motionView.convert(event.locationInWindow, from: nil)
                if cardPoint.y > self.motionView.bounds.height - 75 { self.model.listFocused = false }
                return event
            }
            return self.handle(event) ? nil : event
        }
    }

    private func refreshLayerChrome() {
        let dark = panel.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        motion.applyChrome(to: motionView.layer, lightweight: model.effectiveLightweight, opaque: opaque, dark: dark)
    }

    func applyRenderPreference(_ preference: Launcher.RenderPreference) {
        let lightweight = RenderPerformance.resolveLightweight(preference)
        model.effectiveLightweight = lightweight
        panel.hasShadow = !lightweight
        refreshLayerChrome()
        if !lightweight && panel.isVisible {
            panel.invalidateShadow()
        }
    }

    func resize() {
        let bounds = (display ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 720)
        let cardWidth = min(650.0, bounds.width - 22)
        let cardHeight = min(650.0, bounds.height - 24)
        let top = min(bounds.maxY - 12, bounds.midY + cardHeight / 2 + 22)
        let cardScreenRect = NSRect(x: bounds.midX - cardWidth / 2, y: top - cardHeight, width: cardWidth, height: cardHeight).integral
        let windowRect = cardScreenRect.insetBy(dx: -Self.bleed, dy: -Self.bleed).integral
        let expectedCardFrame = NSRect(x: Self.bleed, y: Self.bleed, width: cardScreenRect.width, height: cardScreenRect.height)

        if panel.frame != windowRect {
            let animate = panel.isVisible && !reduced && !model.effectiveLightweight
            panel.setFrame(windowRect, display: true, animate: animate)
            if panel.hasShadow { panel.invalidateShadow() }
        }
        if motionView.frame != expectedCardFrame {
            motionView.frame = expectedCardFrame
        }
    }

    private func prepare(style: PanelMotion.Style) {
        closing = false
        restoreFocusTask?.cancel()
        restoreFocusTask = nil
        motion.cancelPending()
        touchInteraction.stopAll()
        if swipe.offsetX != 0 { swipe.offsetX = 0 }
        guard !panel.isVisible else { return }
        let front = NSWorkspace.shared.frontmostApplication
        prior = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        display = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        model.reset()
        resize()
        refreshLayerChrome()
        model.history.prune()
        model.refreshAppsIfNeeded()
        motion.place(panel, layer: motionView.layer, at: 0, style: style)
    }

    func show(style: PanelMotion.Style = .pop) {
        guard !model.insideModal else { return }
        presenting = true
        presentingTask?.cancel()
        closing = false
        restoreFocusTask?.cancel()
        restoreFocusTask = nil
        interactive = nil
        prepare(style: style)
        model.refreshAppsIfNeeded()
        onPanelVisibilityChanged?(true)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        model.focus?()
        motion.settle(panel, layer: motionView.layer, visible: true, style: style)
        DispatchQueue.main.async { [weak self] in
            self?.model.focus?()
        }
        presentingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !Task.isCancelled else { return }
            self.presenting = false
            self.presentingTask = nil
        }
    }

    func hide(style: PanelMotion.Style = .pop) {
        guard panel.isVisible, !model.insideModal, !closing else { return }
        presentingTask?.cancel()
        presentingTask = nil
        presenting = false
        interactive = nil
        closing = true
        touchInteraction.stopAll()
        if swipe.offsetX != 0 { swipe.offsetX = 0 }
        motion.settle(panel, layer: motionView.layer, visible: false, style: style) { [weak self] in
            self?.completeClose()
        }
    }

    private func completeClose() {
        closing = false
        touchInteraction.stopAll()
        panel.orderOut(nil)
        onPanelVisibilityChanged?(false)
        let appToRestore = prior
        prior = nil
        model.reset()
        if NSApp.isActive, let appToRestore {
            restoreFocusTask?.cancel()
            restoreFocusTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, !Task.isCancelled, !self.panel.isVisible, NSApp.isActive else { return }
                appToRestore.activate()
                self.restoreFocusTask = nil
            }
        }
    }

    func showHistory() {
        if model.insideModal { return }
        show()
        model.showHistory()
    }

    func toggle() {
        if panel.isVisible && panel.isKeyWindow && !closing { hide() } else { show() }
    }

    func trackPinch(_ action: PinchTracker.Action, source: LDInputSourceMask = []) {
        guard !model.insideModal else { return }
        switch action {
        case let .progress(open, fraction):
            if interactive == nil {
                guard open ? (!panel.isVisible || closing) : (panel.isVisible && !closing) else { return }
                interactive = open
                touchInteraction.cancelForMultiTouch()
                if open {
                    prepare(style: .pinch)
                    onPanelVisibilityChanged?(true)
                    // Don't steal keyboard focus for a cancelled pinch.
                    panel.orderFrontRegardless()
                }
            }
            guard interactive == open else { return }
            motion.place(panel, layer: motionView.layer, at: open ? fraction : 1 - fraction, style: .pinch)
        case let .ended(open, commit):
            guard interactive == open else { return }
            interactive = nil
            if open == commit {
                show(style: .pinch)
            } else {
                hide(style: .pinch)
            }
        }
    }

    private func gesture(_ e: NSEvent) -> Bool {
        if e.type == .magnify {
            if e.phase.contains(.began) { magnification = 0 }
            magnification += e.magnification
            if e.phase.contains(.ended) || e.phase.contains(.cancelled) {
                if interactive == false {
                    trackPinch(.ended(open: false, commit: magnification > model.pinchSensitivity.threshold && !e.phase.contains(.cancelled)))
                }
                magnification = 0
            } else if magnification > 0.022 || interactive == false {
                trackPinch(.progress(open: false, fraction: max(0, min(1, magnification / (model.pinchSensitivity.threshold * 1.7)))))
            }
            return true
        }
        if e.type == .swipe {
            guard abs(e.deltaX) > abs(e.deltaY) else { return false }
            return navigate(right: e.deltaX > 0)
        }
        guard e.hasPreciseScrollingDeltas, e.momentumPhase.isEmpty else { return false }
        if e.phase.contains(.began) { scrollX = 0; scrollY = 0; swiped = false }
        scrollX += e.scrollingDeltaX
        scrollY += abs(e.scrollingDeltaY)
        if swiped { return true }
        guard abs(scrollX) > 70 && abs(scrollX) > scrollY * 2.5 else { return false }
        swiped = navigate(right: scrollX > 0)
        return swiped
    }

    private func navigate(right: Bool) -> Bool {
        if right && model.historyOnly { model.back(); return true }
        if !right && !model.historyOnly { model.showHistory(); return true }
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if !model.insideModal {
            model.focus?()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.panel.isKeyWindow, !self.presenting, !self.model.insideModal, !NSApp.isActive else { return }
            self.hide()
        }
    }

    func pickFolder() {
        guard !model.insideModal else { return }
        model.insideModal = true
        let alert = NSAlert()
        alert.messageText = "固定本机文件夹"
        alert.informativeText = "输入主目录内的路径，或选择常用位置。不读取文件夹里的内容。"
        let input = NSComboBox(frame: NSRect(x: 0, y: 0, width: 340, height: 28))
        input.addItems(withObjectValues: ["~/Desktop", "~/Documents", "~/Downloads", "~/Projects", "~/Pictures", "~/Movies", "~/Music"])
        input.stringValue = "~/"
        input.completes = false
        input.setAccessibilityLabel("本机文件夹路径")
        alert.accessoryView = input
        alert.addButton(withTitle: "固定")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = input
        if alert.runModal() == .alertFirstButtonReturn {
            let raw = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            var path = raw == "~" ? LocalPaths.home : raw.hasPrefix("~/") ? LocalPaths.home + raw.dropFirst() : raw
            if path.hasSuffix("/") { path.removeLast() }
            if LocalPaths.allowedFolderName(path) {
                model.pinFolders([URL(fileURLWithPath: path, isDirectory: true)])
            } else { model.showNotice("仅支持本机主目录下的文件夹") }
        }
        model.insideModal = false
        panel.makeKeyAndOrderFront(nil)
        model.focus?()
    }

    func confirmClear() {
        guard !model.insideModal else { return }
        model.insideModal = true
        let alert = NSAlert()
        alert.messageText = "清空剪贴板历史？"
        alert.informativeText = "会删除 LaunchDock 在本机保存的全部剪贴板记录。当前系统剪贴板不受影响。"
        alert.addButton(withTitle: "取消")
        let clear = alert.addButton(withTitle: "清空"); clear.hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn { model.history.clear() }
        model.insideModal = false
        panel.makeKeyAndOrderFront(nil)
        model.focus?()
    }

    private func handle(_ e: NSEvent) -> Bool {
        if let text = panel.firstResponder as? NSTextView, text.hasMarkedText() { return false }
        let flags = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if e.keyCode == 36 || e.keyCode == 76 {
            guard !e.isARepeat else { return true }
            model.perform(reveal: flags.contains(.command))
            return true
        }
        if flags == [.command, .shift] && e.keyCode == 9 { model.showHistory(); return true }
        if flags == [.command] {
            switch e.keyCode {
            case 18, 19, 20, 21, 23, 22, 26, 28, 25:
                if let digit = Int(e.charactersIgnoringModifiers ?? ""), digit > 0 {
                    model.quickOpen(digit - 1)
                    return true
                }
            case 3, 37:
                model.listFocused = false; model.focus?()
                (panel.firstResponder as? NSTextView)?.selectAll(nil)
                return true
            case 124:
                if !model.historyOnly { model.showHistory(); return true }
                return false
            case 33, 123:
                guard model.historyOnly else { return false }
                model.back(); return true
            case 51:
                guard model.historyOnly, case .clip(let item) = model.current else { return false }
                model.history.remove(item.id)
                return true
            case 125: model.move(10_000_000); return true
            case 126: model.move(-10_000_000); return true
            case 8:
                guard model.listFocused else { return false }
                if case .clip(let item) = model.current { model.copyEntry(item); return true }
                guard let path = model.currentPath else { return false }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
                model.showNotice("已复制路径")
                return true
            case 13: hide(); return true
            default: return false
            }
            return false
        }
        if flags == [.shift] && e.keyCode == 48 { model.listFocused = false; model.focus?(); return true }
        guard flags.isEmpty else { return false }
        switch e.keyCode {
        case 53: model.escape()
        case 48: model.listFocused.toggle(); model.focus?()
        case 115: model.move(-10_000_000)
        case 119: model.move(10_000_000)
        case 116: model.move(model.isHome ? -15 : -8)
        case 121: model.move(model.isHome ? 15 : 8)
        case 125: model.stepRow(1)
        case 126: model.stepRow(-1)
        case 123, 124:
            guard model.isHome else { model.listFocused = false; return false }
            model.move(e.keyCode == 123 ? -1 : 1)
        default:
            if let chars = e.characters, let ch = chars.unicodeScalars.first,
               !CharacterSet.controlCharacters.contains(ch) || e.keyCode == 51 {
                model.listFocused = false
                if !(panel.firstResponder is NSTextView) { model.focus?() }
            }
            return false
        }
        return true
    }
}
