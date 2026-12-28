import AppKit
import SwiftUI
import CryptoKit
import ScreenCaptureKit

@main
struct PanelChecks {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/LaunchDockQA-"+UUID().uuidString)
        let folder = base.appendingPathComponent("Documents")
        let settings = UserDefaults(suiteName: "LaunchDockQA." + base.lastPathComponent)!
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let board=NSPasteboard.withUniqueName()
        defer {board.releaseGlobally()}
        let vault=try! ClipVault(directory:base.appendingPathComponent("Vault"),key:SymmetricKey(size:.bits256))
        let clips=ClipHistory(vault:vault,pasteboard:board,prefs:settings)
        let model=Launcher(prefs:settings,history:clips)
        let pinned=["研究笔记","工作文档","会议资料","个人网站","临时草稿","设计素材","论文","项目归档","Keynote"]
        let urls=pinned.map {folder.appendingPathComponent($0)}
        for directory in urls {try! FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)}
        model.pinFolders(urls)
        let shell = WindowHost(model)
        func check(_ value: Bool, _ name: String) {
            if !value { print("FAIL", name); exit(1) }
            print("OK",name)
        }
        func step(_ ms: Int = 240) async {
            try? await Task.sleep(for: .milliseconds(ms))
        }
        func shot(_ name: String) async throws {
            guard CommandLine.arguments.contains("--snapshots") else {return}
            let shareable = try await SCShareableContent.currentProcess
            let window = shareable.windows.first { $0.windowID == CGWindowID(shell.panel.windowNumber) }!
            let config = SCStreamConfiguration()
            config.width = Int(shell.panel.frame.width)
            config.height = Int(shell.panel.frame.height)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
            try NSBitmapImageRep(cgImage: image).representation(using:.png,properties:[:])!.write(to: URL(fileURLWithPath: ".build/" + name + ".png"))
        }
        func key(_ code: UInt16, _ chars: String,_ flags:NSEvent.ModifierFlags=[]) {
            app.sendEvent(NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:flags, timestamp:ProcessInfo.processInfo.systemUptime, windowNumber:shell.panel.windowNumber, context:nil, characters:chars, charactersIgnoringModifiers:chars, isARepeat:false, keyCode:code)!)
        }
        Task { @MainActor in
            model.start()
            for _ in 0..<150 {
                if !model.apps.isEmpty { break }
                await step(50)
            }
            shell.show()
            await step()
            check(!model.apps.isEmpty && shell.panel.isVisible, "grid on launch")
            check(shell.panel.frame.width >= shell.cardFrameInWindow.width + WindowHost.bleed * 2 - 1 &&
                  shell.panel.frame.height >= shell.cardFrameInWindow.height + WindowHost.bleed * 2 - 1,
                  "window provides transparent bleed margin so pinch fly-in never clips")
            check(shell.panel.contentView?.hitTest(NSPoint(x: 4, y: 4)) == nil,
                  "transparent bleed margin stays click-through")
            let original = model.pins
            if let p = original.first {
                model.togglePin(p)
                check(!model.pins.contains(p), "unpin")
                model.togglePin(p)
                check(model.pins.contains(p), "pin")
            }
            try? await shot("Home")
            check(shell.panel.firstResponder is NSTextView, "field focused")
            if let editor=shell.panel.firstResponder as? NSTextView,
               model.apps.contains(where:{$0.name=="WeChat"}) {
                editor.setMarkedText("w'x",selectedRange:NSRange(location:3,length:0),replacementRange:NSRange(location:0,length:0))
                await step(120)
                check(editor.hasMarkedText() && editor.string=="w'x","leave IME composition intact")
                check(model.matches.first?.name=="WeChat","wx preview while composing pinyin")
                editor.insertText("微信",replacementRange:editor.markedRange())
                await step(120)
                check(!editor.hasMarkedText() && model.query=="微信" && shell.panel.isVisible,"commit Chinese before launching")
                model.escape()
                await step(80)
            }
            key(119,"\u{f72b}")
            check(model.selection == model.actions.count-1,"End selects last application")
            key(115,"\u{f729}")
            check(model.selection == 0,"Home returns to top")
            key(13,"w")
            key(7,"x")
            await step()
            if model.apps.contains(where:{$0.name=="WeChat"}) {
                check(model.matches.first?.name=="WeChat","typed wx selects WeChat")
            }
            if let editor=shell.panel.firstResponder as? NSTextView, editor.hasMarkedText() {
                editor.insertText("wx",replacementRange:editor.markedRange())
            }
            key(53,"\u{1b}")
            key(40,"k")
            await step()
            check(model.query == "k", "direct typing into search")
            if let editor=shell.panel.firstResponder as? NSTextView,editor.hasMarkedText() {
                editor.insertText("k",replacementRange:editor.markedRange())
            }
            for text in ["Keynote 下午三点开会","Keynote 标题和排版","Keynote 演示文稿"] {
                board.clearContents()
                board.setString(text,forType:.string)
                clips.poll(source:"备忘录",bundleID:"com.apple.Notes")
            }
            model.query = "abcdefgh"
            model.query = "Keynote"
            await step(400)
            check(model.foundFolders.count==1 && model.foundClips.count==3,"pinned folder and clipboard history share query")
            try? await shot("Search")
            key(125,"\u{f701}")
            check(model.selection == 1, "down arrow navigates results")
            key(124,"\u{f703}",.command)
            await step(260)
            check(model.historyOnly && model.foundClips.count == 3, "clipboard-only view")
            try? await shot("Clipboard")
            key(33,"[",.command)
            check(!model.historyOnly && model.query == "Keynote", "back preserves query")
            model.escape()
            check(model.query.isEmpty, "escape returns to grid")
            shell.showHistory()
            await step()
            check(model.historyOnly && model.foundClips.count == 3,"open history without query")
            key(125,"\u{f701}")
            key(36,"\r")
            await step(300)
            check(board.string(forType:.string)=="Keynote 标题和排版" && !shell.panel.isVisible,"Return restores selected text and dismisses")
            shell.show()
            await step(320)
            shell.hide()
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                check(shell.panel.isVisible,"close animates before ordering out")
            }
            shell.show()
            await step(320)
            check(shell.panel.isVisible && shell.visualOpacity > 0.99 && shell.panel.alphaValue == 1, "reopening interrupts the close animation on GPU layer")
            // Verify direct-touch 1-finger vertical scroll & horizontal swipe inside the panel.
            @MainActor func mouse(_ type: NSEvent.EventType, at point: NSPoint, time: TimeInterval) {
                if let ev = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: time,
                                               windowNumber: shell.panel.windowNumber, context: nil,
                                               eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                    shell.panel.sendEvent(ev)
                }
            }
            @MainActor func firstScrollView(_ view: NSView?) -> NSScrollView? {
                guard let view else { return nil }
                if let sv = view as? NSScrollView { return sv }
                for sub in view.subviews {
                    if let found = firstScrollView(sub) { return found }
                }
                return nil
            }
            let mid = NSPoint(x: shell.panel.frame.width * 0.5, y: shell.panel.frame.height * 0.5)
            let t0 = ProcessInfo.processInfo.systemUptime
            if let sv = firstScrollView(shell.panel.contentView),
               let doc = sv.documentView, doc.frame.height > sv.contentView.bounds.height + 20 {
                let startY = sv.contentView.bounds.origin.y
                mouse(.leftMouseDown, at: mid, time: t0)
                mouse(.leftMouseDragged, at: NSPoint(x: mid.x, y: mid.y + 18), time: t0 + 0.02)
                mouse(.leftMouseDragged, at: NSPoint(x: mid.x, y: mid.y + 84), time: t0 + 0.05)
                mouse(.leftMouseUp, at: NSPoint(x: mid.x, y: mid.y + 84), time: t0 + 0.06)
                await step(120)
                check(sv.contentView.bounds.origin.y != startY && shell.panel.isVisible, "1-finger touch drag scrolls app grid without triggering launch")
            }
            let t1 = ProcessInfo.processInfo.systemUptime
            mouse(.leftMouseDown, at: mid, time: t1)
            mouse(.leftMouseDragged, at: NSPoint(x: mid.x - 24, y: mid.y), time: t1 + 0.02)
            mouse(.leftMouseDragged, at: NSPoint(x: mid.x - 90, y: mid.y), time: t1 + 0.05)
            mouse(.leftMouseUp, at: NSPoint(x: mid.x - 90, y: mid.y), time: t1 + 0.06)
            await step(120)
            check(model.historyOnly, "1-finger horizontal swipe left opens clipboard history")
            let t2 = ProcessInfo.processInfo.systemUptime
            mouse(.leftMouseDown, at: mid, time: t2)
            mouse(.leftMouseDragged, at: NSPoint(x: mid.x + 24, y: mid.y), time: t2 + 0.02)
            mouse(.leftMouseDragged, at: NSPoint(x: mid.x + 90, y: mid.y), time: t2 + 0.05)
            mouse(.leftMouseUp, at: NSPoint(x: mid.x + 90, y: mid.y), time: t2 + 0.06)
            await step(120)
            check(!model.historyOnly, "1-finger horizontal swipe right returns to app grid")
            shell.hide()
            await step(310)
            check(!shell.panel.isVisible,"close completes")
            shell.trackPinch(.progress(open:true, fraction:0.38))
            check(shell.panel.isVisible && shell.visualOpacity < 0.95 && shell.panel.alphaValue == 1, "four-finger opening follows touch progress via GPU layer")
            shell.trackPinch(.ended(open:true, commit:false))
            await step()
            check(!shell.panel.isVisible,"partial pinch cancels")
            shell.trackPinch(.progress(open:true,fraction:0.88))
            shell.trackPinch(.ended(open:true,commit:true))
            await step()
            check(shell.panel.isVisible && shell.panel.isKeyWindow,"pinch completes")
            shell.trackPinch(.progress(open:false,fraction:0.35))
            shell.trackPinch(.ended(open:false,commit:false))
            await step()
            check(shell.panel.isVisible && shell.visualOpacity > 0.99,"spread cancellation restores panel")
            shell.trackPinch(.progress(open:false,fraction:0.9))
            shell.trackPinch(.ended(open:false,commit:true))
            await step()
            check(!shell.panel.isVisible,"spread closes panel")
            shell.show()
            await step(300)
            model.query = "Calculator"
            await step(220)
            check(model.matches.first?.name == "Calculator", "select Calculator")
            let old = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.calculator")
            if old.isEmpty {
                key(36,"\r")
                for _ in 0..<80 {
                    if !NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.calculator").isEmpty { break }
                    await step(50)
                }
                await step(360)
                let started = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.calculator")
                check(!started.isEmpty && !shell.panel.isVisible, "launch app through NSWorkspace and hide")
                started.first?.terminate()
            }
            model.stop()
            settings.removePersistentDomain(forName:"LaunchDockQA." + base.lastPathComponent)
            print("PASS panel checks")
            app.stop(nil)
            if let event = NSEvent.otherEvent(with: .applicationDefined, location:.zero, modifierFlags:[], timestamp:0, windowNumber:0, context:nil, subtype:0,data1:0,data2:0) { app.postEvent(event,atStart:false) }
        }
        app.run()
        _ = shell
    }
}
