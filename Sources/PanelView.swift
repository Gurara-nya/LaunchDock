import SwiftUI
import AppKit

@MainActor enum IconStore {
    static let cache: NSCache<NSString,NSImage> = {
        let c=NSCache<NSString,NSImage>()
        c.countLimit=240
        return c
    }()
    static func icon(_ path:String) -> NSImage {
        if let image=cache.object(forKey:path as NSString) {return image}
        guard let local=LocalPaths.application(path) else {return NSImage(systemSymbolName:"app",accessibilityDescription:"应用")!}
        let image=NSWorkspace.shared.icon(forFile:local)
        cache.setObject(image, forKey:path as NSString)
        return image
    }
}

struct PanelMaterial: NSViewRepresentable {
    func makeNSView(context:Context) -> NSVisualEffectView {
        let effect=NSVisualEffectView()
        effect.blendingMode = .behindWindow
        effect.material = .popover
        effect.state = .active
        return effect
    }
    func updateNSView(_ nsView:NSVisualEffectView,context:Context) {}
}

struct InputField: NSViewRepresentable {
    @ObservedObject var model: Launcher
    @MainActor final class Delegate: NSObject, NSTextFieldDelegate {
        let model: Launcher
        weak var field:NSTextField?
        init(_ model: Launcher) {
            self.model=model
            super.init()
            NotificationCenter.default.addObserver(self,selector:#selector(selectionChanged(_:)),
                                                   name:NSTextView.didChangeSelectionNotification,object:nil)
        }
        @objc private func selectionChanged(_ n:Notification) {
            guard let editor=n.object as? NSTextView,editor===field?.currentEditor(),editor.hasMarkedText() else {return}
            showComposition(editor)
        }
        private func showComposition(_ editor:NSTextView) {
            let value=editor.string
            guard let range=Range(editor.markedRange(),in:value) else {return}
            // The Chinese input method inserts syllable separators into the
            // marked range. Remove them from the search copy only.
            let syllables=value[range].filter {!"'’ ‘".contains($0)}
            let preview=value.replacingCharacters(in:range,with:syllables)
            if model.query != preview {model.query=preview}
        }
        func controlTextDidChange(_ obj: Notification) {
            guard let f=obj.object as? NSTextField else { return }
            if let editor=f.currentEditor() as? NSTextView,editor.hasMarkedText() {
                showComposition(editor)
                return
            }
            if model.query != f.stringValue {model.query=f.stringValue}
        }
    }
    func makeCoordinator() -> Delegate {Delegate(model)}
    func makeNSView(context:Context) -> NSTextField {
        let field=NSTextField()
        field.isBordered=false
        field.drawsBackground=false
        field.focusRingType = .none
        field.font = .systemFont(ofSize:20,weight:.regular)
        field.placeholderString = "搜索应用、固定文件夹和剪贴板"
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.usesSingleLineMode = true
        context.coordinator.field=field
        field.delegate=context.coordinator
        field.setAccessibilityLabel("搜索应用、固定文件夹和剪贴板")
        field.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        field.setContentHuggingPriority(.defaultLow,for:.horizontal)
        model.focus = { [weak field, weak model] in
            guard let field, let model, let window=field.window else {return}
            if let editor=field.currentEditor() as? NSTextView, !editor.hasMarkedText(), editor.string != model.query {
                // Keep Esc followed by an immediate new key in the same run-loop
                // turn from appending to the query that just got cleared.
                editor.string=model.query
                editor.setSelectedRange(NSRange(location:editor.string.utf16.count,length:0))
            } else if field.currentEditor()==nil && field.stringValue != model.query {
                field.stringValue=model.query
            }
            if window.firstResponder !== field.currentEditor() {
                window.makeFirstResponder(field)
                let end=(field.stringValue as NSString).length
                field.currentEditor()?.selectedRange=NSRange(location:end,length:0)
            }
        }
        DispatchQueue.main.async {model.focus?()}
        return field
    }
    func updateNSView(_ field:NSTextField,context:Context) {
        if (field.currentEditor() as? NSTextView)?.hasMarkedText()==true {return}
        let hint=model.historyOnly ? "搜索剪贴板历史" : "搜索应用、固定文件夹和剪贴板"
        if field.placeholderString != hint {field.placeholderString=hint}
        if field.stringValue != model.query {field.stringValue=model.query}
    }
}

struct LauncherPanel: View {
    @ObservedObject var model:Launcher
    @Environment(\.accessibilityReduceTransparency) private var opaque
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:11) {
                if model.historyOnly {
                    Button {model.back()} label: {
                        Image(systemName:"chevron.backward").font(.system(size:17,weight:.medium)).frame(width:33,height:34)
                    }.buttonStyle(.glass).buttonBorderShape(.circle).help("返回混合结果  Esc")
                }
                HStack(spacing:10) {
                    Image(systemName:"magnifyingglass").font(.system(size:19,weight:.medium)).foregroundStyle(.secondary)
                    InputField(model:model).frame(maxWidth:.infinity)
                    if !model.query.isEmpty {
                        Button {model.query="";model.focus?()} label: {
                            Image(systemName:"xmark.circle.fill").font(.system(size:17)).foregroundStyle(.secondary)
                        }.buttonStyle(.plain).help("清空搜索")
                    }
                }
                .padding(.horizontal,17).frame(maxWidth:.infinity).frame(height:50)
                .glassEffect(.regular,in:.capsule)
                if !model.historyOnly {
                    Button {model.showHistory()} label: {
                        Image(systemName:"clipboard").font(.system(size:18,weight:.medium)).frame(width:32,height:34)
                    }.buttonStyle(.glass).buttonBorderShape(.circle).help("剪贴板历史  ⌃⌥V")
                    .accessibilityLabel("剪贴板历史")
                }
            }.padding(.horizontal,22).padding(.top,20).padding(.bottom,14)
            ZStack {
                if model.isHome { AppGrid(model:model) }
                else { MixedResults(model:model) }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
            Divider().padding(.horizontal,20)
            footer
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .background {
            if opaque {Color(nsColor:.windowBackgroundColor)}
            else {PanelMaterial()}
        }
        .clipShape(RoundedRectangle(cornerRadius:27,style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:27,style:.continuous).strokeBorder(.white.opacity(0.22),lineWidth:1))
    }
    private var footer:some View {
        HStack(spacing:10) {
            Menu {
                Button("固定文件夹…") {model.addFolders?()}
                Button("刷新应用") {model.scanApps()}
                Divider()
                Button("剪贴板历史") {model.showHistory()}
                Button(model.history.enabled ? "暂停记录剪贴板" : "继续记录剪贴板") {
                    model.history.setEnabled(!model.history.enabled)
                }
                Button("清空剪贴板历史…") {model.clearHistory?()}.disabled(model.history.entries.isEmpty)
                Divider()
                if let toggle=model.togglePinch {
                    Button(model.pinchEnabled ? "关闭四指捏合" : "开启四指捏合", action:toggle)
                    Picker("捏合灵敏度",selection:$model.pinchSensitivity) {
                        ForEach(PinchTracker.Sensitivity.allCases,id:\.rawValue) { level in
                            Text(level.title).tag(level)
                        }
                    }.pickerStyle(.menu)
                }
                if let toggle=model.toggleLogin {
                    Button(model.launchAtLogin ? "关闭登录时启动" : "开启登录时启动",action:toggle)
                }
                Button("退出 LaunchDock") {NSApp.terminate(nil)}
            } label: {
                Label("选项",systemImage:"slider.horizontal.3")
            }.menuStyle(.borderlessButton).fixedSize()
            if !model.notice.isEmpty {
                Text(model.notice).foregroundStyle(.primary).lineLimit(1).help(model.notice)
            } else if !model.history.message.isEmpty {
                Text(model.history.message).foregroundStyle(.orange).lineLimit(1).help(model.history.message)
            } else if model.historyOnly {
                Text("\(model.foundClips.count) 条  ·  本机保留 7 天")
            } else if !model.history.enabled {
                Label("剪贴板已暂停",systemImage:"pause.circle")
            } else if model.isHome {
                Text("\(model.apps.count) 个应用  ·  \(model.folders.count) 个文件夹")
            }
            Spacer(minLength:4)
            if model.historyOnly { Text("↩ 复制    ⌘⌫ 删除") }
            else if model.isHome {
                if model.clipboardKeyReady {Text("⌃⌥V 剪贴板")}
                if model.hotKeyReady {Text("⌃⌥空格 呼出")}
            } else if case .clip=model.current {Text("↩ 复制    ⌘→ 剪贴板")}
            else {Text("↩ 打开    ⌘↩ 访达")}
        }
        .font(.system(size:12)).foregroundStyle(.secondary).padding(.horizontal,23).frame(height:42)
    }
}

struct AppMenu: View {
    let item:AppEntry
    @ObservedObject var model:Launcher
    var body:some View {
        Button("打开") {model.open(item.url,app:true)}
        Button("在访达中显示") {model.open(item.url,app:true,reveal:true)}
        Divider()
        let pinned = model.pins.contains(item.path)
        Button(pinned ? "从常用移除" : "固定到常用") {model.togglePin(item.path)}
        if pinned, let i = model.pins.firstIndex(of:item.path) {
            Button("向前移") {model.movePin(item.path,by:-1)}.disabled(i==0)
            Button("向后移") {model.movePin(item.path,by:1)}.disabled(i==model.pins.count-1)
        }
    }
}

private struct AppGrid: View {
    @ObservedObject var model:Launcher
    var body:some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    let pinned=model.favorites
                    if !pinned.isEmpty {
                        title("常用")
                        group(pinned,start:0)
                        Divider().padding(.vertical,4).padding(.horizontal,7)
                    }
                    HStack(spacing:6) {
                        title("固定文件夹")
                        Spacer()
                        Button {model.addFolders?()} label: {
                            Image(systemName:"plus.circle").font(.system(size:17)).padding(.trailing,10)
                        }.buttonStyle(.plain).foregroundStyle(.secondary).help("固定文件夹  ⌘,")
                        .accessibilityLabel("固定文件夹")
                    }
                    if model.folders.isEmpty {
                        Button("选择文件夹…") {model.addFolders?()}.buttonStyle(.link).padding(.leading,11)
                    } else {
                        LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:6),count:3),spacing:5) {
                            ForEach(Array(model.folders.enumerated()),id:\.element.id) { i,f in
                                let index=pinned.count+i
                                FolderButton(folder:f,selected:model.listFocused && model.selection==index,model:model)
                                    .id("folder:"+f.path)
                            }
                        }
                    }
                    Divider().padding(.vertical,4).padding(.horizontal,7)
                    title("全部应用")
                    group(model.apps,start:pinned.count+model.folders.count)
                    if model.apps.isEmpty {ProgressView().frame(maxWidth:.infinity).padding(45)}
                }.padding(.horizontal,15).padding(.top,6).padding(.bottom,12)
            }
            .onChange(of:model.selection) { _,_ in if let id=model.scrollID {proxy.scrollTo(id)} }
        }
    }
    func title(_ s:String) -> some View {
        Text(s).font(.system(size:18,weight:.semibold)).padding(.horizontal,10)
    }
    func group(_ apps:[AppEntry],start:Int) ->some View {
        LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:5),count:5),spacing:6) {
            ForEach(Array(apps.enumerated()),id:\.element.path) { n,app in
                AppTile(app:app,selected:model.listFocused && model.selection==n+start,model:model)
                    .id((start==0 && !model.favorites.isEmpty ? "pin:" : "app:")+app.path)
            }
        }
    }
}

private struct AppTile: View {
    let app:AppEntry
    let selected:Bool
    @ObservedObject var model:Launcher
    @ViewState var over=false
    var body:some View {
        Button {
            model.open(app.url,app:true,reveal:NSEvent.modifierFlags.contains(.command))
        } label: {
            VStack(spacing:4) {
                Image(nsImage:IconStore.icon(app.path)).resizable().interpolation(.high).frame(width:62,height:62)
                Text(app.name).lineLimit(1).truncationMode(.middle).font(.system(size:13,weight:.medium))
            }
            .frame(maxWidth:.infinity).frame(height:102)
            .padding(.horizontal,3)
            .background(RoundedRectangle(cornerRadius:15).fill(selected ? Color.accentColor.opacity(0.22) : over ? .primary.opacity(0.08) : .clear))
            .contentShape(Rectangle())
        }.buttonStyle(TilePress())
         .onHover {over=$0}
         .help(app.name + "\n" + app.path)
         .contextMenu {AppMenu(item:app,model:model)}
    }
}

private struct FolderMenu:View {
    let folder:PinnedFolder
    @ObservedObject var model:Launcher
    var body:some View {
        Button("打开文件夹") {model.open(folder.url)}
        Button("在访达中显示") {model.open(folder.url,reveal:true)}
        Button("复制路径") {NSPasteboard.general.clearContents();NSPasteboard.general.setString(folder.path,forType:.string)}
        Divider()
        if let i=model.folders.firstIndex(of:folder) {
            Button("向前移") {model.moveFolder(folder.path,by:-1)}.disabled(i==0)
            Button("向后移") {model.moveFolder(folder.path,by:1)}.disabled(i==model.folders.count-1)
        }
        Button("取消固定") {model.removeFolder(folder.path)}
    }
}

private struct FolderButton:View {
    let folder:PinnedFolder
    let selected:Bool
    @ObservedObject var model:Launcher
    @ViewState var over=false
    var body:some View {
        Button {
            model.open(folder.url,reveal:NSEvent.modifierFlags.contains(.command))
        } label: {
            HStack(spacing:8) {
                Image(systemName:"folder.fill").font(.system(size:20)).foregroundStyle(.cyan.gradient)
                Text(folder.name).font(.system(size:13,weight:.medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength:0)
            }.padding(.horizontal,10).frame(height:36)
                .background(RoundedRectangle(cornerRadius:10).fill(selected ? Color.accentColor.opacity(0.23) : .primary.opacity(over ? 0.11 : 0.048)))
                .contentShape(Rectangle())
        }.buttonStyle(TilePress()).onHover {over=$0}
         .help(folder.name+"\n"+folder.shortPath)
         .contextMenu {FolderMenu(folder:folder,model:model)}
    }
}

private struct HistoryHeader:View {
    @ObservedObject var model:Launcher
    var body:some View {
        HStack(spacing:14) {
            Text("剪贴板历史").font(.system(size:17,weight:.semibold))
            Spacer()
            Button {
                model.history.setEnabled(!model.history.enabled)
            } label: {
                Label(model.history.enabled ? "暂停记录" : "恢复记录",systemImage:model.history.enabled ? "pause.circle" : "play.circle")
            }
            Button { model.clearHistory?() } label: {
                Image(systemName:"trash")
            }.disabled(model.history.entries.isEmpty).help("清空剪贴板历史")
        }.buttonStyle(.plain).padding(.horizontal,9).padding(.bottom,8)
    }
}

private struct MixedResults:View {
    @ObservedObject var model:Launcher
    var body:some View {
        VStack(spacing:0) {
            if model.historyOnly {
                HistoryHeader(model:model).padding(.horizontal,15).padding(.top,6)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:3) {
                        if !model.matches.isEmpty {
                            heading("应用")
                            ForEach(Array(model.matches.enumerated()),id:\.element.path) { i,app in
                                ResultRow(name:app.name,subtitle:"",selected:i==model.selection) {
                                    Image(nsImage:IconStore.icon(app.path)).resizable().interpolation(.high)
                                } action: {
                                    model.open(app.url,app:true,reveal:NSEvent.modifierFlags.contains(.command))
                                }.contextMenu {AppMenu(item:app,model:model)}.id("app:"+app.path)
                            }
                        }
                        if !model.foundFolders.isEmpty {
                            heading("固定文件夹")
                            ForEach(Array(model.foundFolders.enumerated()),id:\.element.path) { n,f in
                                let i=model.matches.count+n
                                ResultRow(name:f.name,subtitle:f.shortPath,selected:i==model.selection) {
                                    Image(systemName:"folder.fill").font(.system(size:28)).foregroundStyle(.cyan.gradient)
                                } action: {
                                    model.open(f.url,reveal:NSEvent.modifierFlags.contains(.command))
                                }.help(f.shortPath).contextMenu {FolderMenu(folder:f,model:model)}.id("folder:"+f.path)
                            }
                        }
                        if !model.foundClips.isEmpty {
                            if !model.historyOnly {
                                HStack {
                                    heading("剪贴板")
                                    Spacer()
                                    Button("查看全部 ›") {model.showHistory()}.buttonStyle(.link).padding(.trailing,10)
                                }
                            }
                            ForEach(Array(model.foundClips.enumerated()),id:\.element.id) { n,item in
                                let i=model.matches.count+model.foundFolders.count+n
                                ClipRow(model:model,item:item,selected:model.selection==i).id("clip:"+item.id.uuidString)
                            }
                        }
                        if model.actions.isEmpty {
                            VStack(spacing:10) {
                                Image(systemName:model.historyOnly ? "clipboard" : "magnifyingglass").font(.system(size:30))
                                Text(model.query.isEmpty ? "暂无剪贴板记录" : "没有匹配结果").font(.headline)
                                if model.historyOnly && model.query.isEmpty {
                                    Text(model.history.enabled ? "新复制的文字和图片会显示在这里" : "已暂停记录").font(.callout)
                                }
                            }.foregroundStyle(.secondary).frame(maxWidth:.infinity).padding(.top,90)
                        }
                    }.id((model.historyOnly ? "clips:" : "mixed:")+model.query).padding(.horizontal,15).padding(.bottom,12)
                }.onChange(of:model.selection) { _,_ in
                    if let id=model.scrollID {proxy.scrollTo(id)}
                }
            }
        }
    }
    private func heading(_ title:String)->some View {
        Text(title).font(.system(size:17,weight:.semibold)).padding(.horizontal,10).padding(.top,8).padding(.bottom,4)
    }
}

private struct ClipRow:View {
    @ObservedObject var model:Launcher
    let item:Clip
    let selected:Bool
    var body:some View {
        ResultRow(name:item.title,subtitle:item.source+"  ·  "+item.date.formatted(.dateTime.month().day().hour().minute()), selected:selected) {
            if let bytes=item.image,let thumbnail=ClipThumb.image(item.id,bytes) {
                Image(nsImage:thumbnail).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius:5))
            } else {
                Image(systemName:"doc.on.clipboard").font(.system(size:22)).foregroundStyle(.secondary)
            }
        } action: {
            model.copyEntry(item)
        }.contextMenu {
            Button("复制") {model.copyEntry(item)}
            Button("删除这条记录",role:.destructive) {model.history.remove(item.id)}
        }
    }
}

@MainActor enum ClipThumb {
    private static let images:NSCache<NSUUID,NSImage> = {
        let c=NSCache<NSUUID,NSImage>()
        c.countLimit=40
        return c
    }()
    static func image(_ id:UUID,_ data:Data)->NSImage? {
        if let image=images.object(forKey:id as NSUUID) {return image}
        guard let src=CGImageSourceCreateWithData(data as CFData,nil),
              let cg=CGImageSourceCreateThumbnailAtIndex(src,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,
                         kCGImageSourceThumbnailMaxPixelSize:96,kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary) else {return nil}
        let image=NSImage(cgImage:cg,size:.zero)
        images.setObject(image,forKey:id as NSUUID)
        return image
    }
}

private struct ResultRow<Symbol:View>:View {
    let name:String
    let subtitle:String
    let selected:Bool
    @ViewBuilder var symbol:()->Symbol
    let action:()->Void
    @ViewState var over=false
    var body:some View {
        Button(action:action) {
            HStack(spacing:13) {
                symbol().frame(width:36,height:36)
                VStack(alignment:.leading,spacing:2) {
                    Text(name).font(.system(size:15,weight:.medium)).lineLimit(1).truncationMode(.middle)
                    if !subtitle.isEmpty {
                        Text(subtitle).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).font(.system(size:12))
                    }
                }
                Spacer(minLength:0)
                if selected {Image(systemName:"return").foregroundStyle(.secondary)}
            }.padding(.horizontal,12).frame(height:52).contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius:10).fill(selected ? Color.accentColor.opacity(0.2) : over ? .primary.opacity(0.065) : .clear))
        }.buttonStyle(.plain).onHover {over=$0}
    }
}

// Command Line Tools 27 ships the property wrapper without the SwiftUI macro plugin.
typealias ViewState<Value> = SwiftUI.State<Value>
