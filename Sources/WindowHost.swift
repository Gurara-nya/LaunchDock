import AppKit
import SwiftUI

final class LauncherWindow: NSPanel {
    override var canBecomeKey: Bool {true}
    override var canBecomeMain: Bool {true}
}

@MainActor final class WindowHost: NSObject, NSWindowDelegate {
    let model: Launcher
    let panel: LauncherWindow
    private var events: Any?
    private var prior: NSRunningApplication?
    private var display: NSScreen?
    private var presenting = false
    private let motion=PanelMotion()
    private var closeTask:Task<Void,Never>?
    private var interactive:Bool?
    private var scrollX:CGFloat=0
    private var scrollY:CGFloat=0
    private var swiped=false
    private var magnification:CGFloat=0
    private var reduced:Bool {NSWorkspace.shared.accessibilityDisplayShouldReduceMotion}

    init(_ model:Launcher) {
        self.model=model
        panel=LauncherWindow(contentRect:NSRect(x:0,y:0,width:650,height:590),
                             styleMask:[.borderless,.fullSizeContentView],backing:.buffered,defer:false)
        super.init()
        panel.title="LaunchDock"
        panel.delegate=self
        panel.level = .floating
        panel.hidesOnDeactivate=false
        panel.isOpaque=false
        panel.backgroundColor = .clear
        panel.hasShadow=true
        panel.isReleasedWhenClosed=false
        panel.isMovableByWindowBackground=false
        panel.collectionBehavior=[.moveToActiveSpace,.fullScreenAuxiliary]
        panel.animationBehavior = .none
        let view=NSHostingView(rootView:AnimatedPanel(motion:motion,model:model))
        view.sizingOptions=[]
        panel.contentView=view
        model.dismiss={ [weak self] in self?.hide() }
        model.addFolders={ [weak self] in self?.pickFolder() }
        model.clearHistory={ [weak self] in self?.confirmClear() }
        events=NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.leftMouseDown,.rightMouseDown,.scrollWheel,.magnify,.swipe]) { [weak self] event in
            guard let self, !self.model.insideModal, self.panel.isKeyWindow, event.window === self.panel else {return event}
            if event.type == .magnify || event.type == .scrollWheel || event.type == .swipe {
                return self.gesture(event) ? nil : event
            }
            if event.type != .keyDown {
                if event.locationInWindow.y > self.panel.frame.height-75 {self.model.listFocused=false}
                return event
            }
            return self.handle(event) ? nil : event
        }
    }
    func resize() {
        let bounds = (display ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:1280,height:720)
        let width=min(650.0,bounds.width-22)
        let height=min(650.0,bounds.height-24)
        let top=min(bounds.maxY-12,bounds.midY+height/2+22)
        let rect=NSRect(x:bounds.midX-width/2,y:top-height,width:width,height:height).integral
        let animate=panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.setFrame(rect,display:true,animate:animate)
        panel.invalidateShadow()
    }
    private func prepare() {
        closeTask?.cancel()
        closeTask=nil
        guard !panel.isVisible else {return}
        let front=NSWorkspace.shared.frontmostApplication
        prior = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        display=NSScreen.screens.first(where: {$0.frame.contains(NSEvent.mouseLocation)}) ?? NSScreen.main
        model.reset()
        resize()
        model.history.prune()
        motion.place(panel,at:0)
    }

    func show() {
        guard !model.insideModal else {return}
        presenting=true
        interactive=nil
        prepare()
        NSApp.activate(ignoringOtherApps:true)
        panel.makeKeyAndOrderFront(nil)
        model.focus?()
        motion.settle(panel,visible:true)
        DispatchQueue.main.async { [weak self] in
            self?.model.focus?()
            self?.presenting=false
        }
    }
    func hide() {
        guard panel.isVisible, !model.insideModal, closeTask==nil else {return}
        interactive=nil
        motion.settle(panel,visible:false)
        if reduced {completeClose();return}
        closeTask=Task { @MainActor [weak self] in
            try? await Task.sleep(for:.milliseconds(160))
            guard let self,!Task.isCancelled else {return}
            self.completeClose()
        }
    }
    private func completeClose() {
        closeTask=nil
        panel.orderOut(nil)
        if NSApp.isActive {prior?.activate()}
        prior=nil
        model.reset()
    }
    func showHistory() {
        if model.insideModal {return}
        show()
        model.showHistory()
    }
    func toggle() {
        if panel.isVisible && panel.isKeyWindow && closeTask==nil {hide()} else {show()}
    }

    func trackPinch(_ action:PinchTracker.Action) {
        guard !model.insideModal else {return}
        switch action {
        case let .progress(open,fraction):
            if interactive==nil {
                guard open ? !panel.isVisible || closeTask != nil : panel.isVisible && closeTask==nil else {return}
                interactive=open
                if open {
                    prepare()
                    // Don't steal keyboard focus for a cancelled pinch.
                    panel.orderFrontRegardless()
                }
            }
            guard interactive==open else {return}
            motion.place(panel,at:open ? fraction : 1-fraction)
        case let .ended(open,commit):
            guard interactive==open else {return}
            interactive=nil
            if open==commit {show()} else {hide()}
        }
    }

    private func gesture(_ e:NSEvent)->Bool {
        if e.type == .magnify {
            if e.phase.contains(.began) {magnification=0}
            magnification += e.magnification
            if e.phase.contains(.ended) || e.phase.contains(.cancelled) {
                if interactive==false {
                    trackPinch(.ended(open:false,commit:magnification>model.pinchSensitivity.threshold && !e.phase.contains(.cancelled)))
                }
                magnification=0
            } else if magnification>0.022 || interactive==false {
                trackPinch(.progress(open:false,fraction:max(0,min(1,magnification/(model.pinchSensitivity.threshold*1.7)))))
            }
            return true
        }
        if e.type == .swipe {
            guard abs(e.deltaX)>abs(e.deltaY) else {return false}
            return navigate(right:e.deltaX>0)
        }
        guard e.hasPreciseScrollingDeltas,e.momentumPhase.isEmpty else {return false}
        if e.phase.contains(.began) {scrollX=0;scrollY=0;swiped=false}
        scrollX+=e.scrollingDeltaX
        scrollY+=abs(e.scrollingDeltaY)
        if swiped {return true}
        guard abs(scrollX)>70 && abs(scrollX)>scrollY*2.5 else {return false}
        swiped=navigate(right:scrollX>0)
        return swiped
    }
    private func navigate(right:Bool)->Bool {
        if right && model.historyOnly {model.back();return true}
        if !right && !model.historyOnly {model.showHistory();return true}
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.panel.isKeyWindow, !self.presenting, !self.model.insideModal, !NSApp.isActive else {return}
            self.hide()
        }
    }

    func pickFolder() {
        guard !model.insideModal else {return}
        model.insideModal=true
        let alert=NSAlert()
        alert.messageText="固定本机文件夹"
        alert.informativeText="输入主目录内的路径，或选择常用位置。不读取文件夹里的内容。"
        let input=NSComboBox(frame:NSRect(x:0,y:0,width:340,height:28))
        input.addItems(withObjectValues:["~/Desktop","~/Documents","~/Downloads","~/Projects","~/Pictures","~/Movies","~/Music"])
        input.stringValue="~/"
        input.completes=false
        input.setAccessibilityLabel("本机文件夹路径")
        alert.accessoryView=input
        alert.addButton(withTitle:"固定")
        alert.addButton(withTitle:"取消")
        alert.window.initialFirstResponder=input
        if alert.runModal() == .alertFirstButtonReturn {
            let raw=input.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
            var path=raw=="~" ? LocalPaths.home : raw.hasPrefix("~/") ? LocalPaths.home+raw.dropFirst() : raw
            if path.hasSuffix("/") {path.removeLast()}
            if LocalPaths.allowedFolderName(path) {
                model.pinFolders([URL(fileURLWithPath:path,isDirectory:true)])
            } else {model.showNotice("仅支持本机主目录下的文件夹")}
        }
        model.insideModal=false
        panel.makeKeyAndOrderFront(nil)
        model.focus?()
    }
    func confirmClear() {
        guard !model.insideModal else {return}
        model.insideModal=true
        let alert=NSAlert()
        alert.messageText="清空剪贴板历史？"
        alert.informativeText="会删除 LaunchDock 在本机保存的全部剪贴板记录。当前系统剪贴板不受影响。"
        alert.addButton(withTitle:"取消")
        let clear=alert.addButton(withTitle:"清空");clear.hasDestructiveAction=true
        if alert.runModal() == .alertSecondButtonReturn {model.history.clear()}
        model.insideModal=false
        panel.makeKeyAndOrderFront(nil)
        model.focus?()
    }

    private func handle(_ e:NSEvent) -> Bool {
        if let text=panel.firstResponder as? NSTextView, text.hasMarkedText() {return false}
        let flags=e.modifierFlags.intersection([.command,.control,.option,.shift])
        if e.keyCode==36 || e.keyCode==76 {
            guard !e.isARepeat else {return true}
            model.perform(reveal:flags.contains(.command))
            return true
        }
        if flags == [.command,.shift] && e.keyCode==9 {model.showHistory();return true}
        if flags == [.command] {
            switch e.keyCode {
            case 18,19,20,21,23,22,26,28,25:
                if let digit=Int(e.charactersIgnoringModifiers ?? ""),digit>0 {
                    model.quickOpen(digit-1)
                    return true
                }
            case 3,37: model.listFocused=false;model.focus?(); (panel.firstResponder as? NSTextView)?.selectAll(nil); return true
            case 124:
                if !model.historyOnly {model.showHistory();return true}
                return false
            case 33,123:
                guard model.historyOnly else {return false}
                model.back();return true
            case 51:
                guard model.historyOnly,case .clip(let item)=model.current else {return false}
                model.history.remove(item.id)
                return true
            case 125: model.move(10_000_000);return true
            case 126: model.move(-10_000_000);return true
            case 8:
                guard model.listFocused else {return false}
                if case .clip(let item)=model.current {model.copyEntry(item);return true}
                guard let path=model.currentPath else {return false}
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path,forType:.string)
                model.showNotice("已复制路径")
                return true
            case 13: hide();return true
            default: return false
            }
            return false
        }
        if flags == [.shift] && e.keyCode==48 {model.listFocused=false;model.focus?();return true}
        guard flags.isEmpty else {return false}
        switch e.keyCode {
        case 53:model.escape()
        case 48: model.listFocused.toggle();model.focus?()
        case 115: model.move(-10_000_000)
        case 119: model.move(10_000_000)
        case 116: model.move(model.isHome ? -15 : -8)
        case 121: model.move(model.isHome ? 15 : 8)
        case 125: model.stepRow(1)
        case 126: model.stepRow(-1)
        case 123,124:
            guard model.isHome else { model.listFocused=false; return false }
            model.move(e.keyCode==123 ? -1 : 1)
        default:
            if let chars=e.characters, let ch=chars.unicodeScalars.first,
               !CharacterSet.controlCharacters.contains(ch) || e.keyCode==51 {
                model.listFocused=false
                if !(panel.firstResponder is NSTextView) {model.focus?()}
            }
            return false
        }
        return true
    }
}
