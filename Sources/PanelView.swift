import SwiftUI
import AppKit

/// Isolated observable object for real-time horizontal swipe preview so dragging
/// only shifts the content switcher without invalidating the header, footer, or app grid.
@MainActor final class SwipeFeedback: ObservableObject {
    @Published var offsetX: CGFloat = 0
}

struct PanelMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let effect = NSVisualEffectView()
        effect.blendingMode = .behindWindow
        effect.material = .popover
        effect.state = .active
        return effect
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct InputField: NSViewRepresentable {
    @ObservedObject var model: Launcher
    @MainActor final class Delegate: NSObject, NSTextFieldDelegate {
        let model: Launcher
        weak var field: NSTextField?
        init(_ model: Launcher) {
            self.model = model
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged(_:)),
                                                   name: NSTextView.didChangeSelectionNotification, object: nil)
        }
        deinit {
            NotificationCenter.default.removeObserver(self)
        }
        @objc private func selectionChanged(_ n: Notification) {
            guard let editor = n.object as? NSTextView, editor === field?.currentEditor(), editor.hasMarkedText() else { return }
            showComposition(editor)
        }
        private func showComposition(_ editor: NSTextView) {
            let value = editor.string
            guard let range = Range(editor.markedRange(), in: value) else { return }
            // The Chinese input method inserts syllable separators into the
            // marked range. Remove them from the search copy only.
            let syllables = value[range].filter { !"'’ ‘".contains($0) }
            let preview = value.replacingCharacters(in: range, with: syllables)
            if model.query != preview { model.query = preview }
        }
        func controlTextDidChange(_ obj: Notification) {
            guard let f = obj.object as? NSTextField else { return }
            if let editor = f.currentEditor() as? NSTextView, editor.hasMarkedText() {
                showComposition(editor)
                return
            }
            if model.query != f.stringValue { model.query = f.stringValue }
        }
    }
    func makeCoordinator() -> Delegate { Delegate(model) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 20, weight: .regular)
        field.placeholderString = "搜索应用、固定文件夹和剪贴板"
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.usesSingleLineMode = true
        context.coordinator.field = field
        field.delegate = context.coordinator
        field.setAccessibilityLabel("搜索应用、固定文件夹和剪贴板")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        model.focus = { [weak field, weak model] in
            guard let field, let model, let window = field.window else { return }
            if let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText(), editor.string != model.query {
                // Keep Esc followed by an immediate new key in the same run-loop
                // turn from appending to the query that just got cleared.
                editor.string = model.query
                editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            } else if field.currentEditor() == nil && field.stringValue != model.query {
                field.stringValue = model.query
            }
            if window.firstResponder !== field.currentEditor() {
                window.makeFirstResponder(field)
                let end = (field.stringValue as NSString).length
                field.currentEditor()?.selectedRange = NSRange(location: end, length: 0)
            }
        }
        DispatchQueue.main.async { model.focus?() }
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
        let hint = model.historyOnly ? "搜索剪贴板历史" : "搜索应用、固定文件夹和剪贴板"
        if field.placeholderString != hint { field.placeholderString = hint }
        if field.stringValue != model.query { field.stringValue = model.query }
    }
}

private struct AdaptiveSearchCapsule: ViewModifier {
    let lightweight: Bool
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder func body(content: Content) -> some View {
        if lightweight {
            content
                .background(
                    Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.095 : 0.055))
                )
                .overlay(
                    Capsule().strokeBorder(Color.primary.opacity(scheme == .dark ? 0.16 : 0.10), lineWidth: 1)
                )
        } else {
            content.glassEffect(.regular, in: .capsule)
        }
    }
}

private struct AdaptiveCircleActionButton: View {
    let systemName: String
    let size: CGFloat
    let lightweight: Bool
    let helpText: String
    let accessibilityText: String
    let action: () -> Void

    var body: some View {
        if lightweight {
            Button(action: action) {
                Image(systemName: systemName)
                    .font(.system(size: size, weight: .medium))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(LightweightCircleButtonStyle())
            .help(helpText)
            .accessibilityLabel(accessibilityText)
        } else {
            Button(action: action) {
                Image(systemName: systemName)
                    .font(.system(size: size, weight: .medium))
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .help(helpText)
            .accessibilityLabel(accessibilityText)
        }
    }
}

/// Hosts the permanently mounted NativeAppGridView and MixedResults with smooth GPU
/// slide + fade transitions and real-time horizontal finger swipe tracking.
private struct PanelContentArea: View {
    @ObservedObject var model: Launcher
    @ObservedObject var swipe: SwipeFeedback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let home = model.isHome
        let drag = swipe.offsetX
        let slideDelta: CGFloat = reduceMotion ? 0 : 28

        ZStack {
            // Keep the hardware-tiled AppGrid mounted permanently so returning from
            // Search or Clipboard History is 0 ms instant without rebuilding the grid.
            NativeAppGridView(model: model)
                .opacity(home ? 1 : 0)
                .offset(x: (home ? 0 : -slideDelta) + (home ? drag : 0))
                .allowsHitTesting(home)
                .accessibilityHidden(!home)

            if !home {
                MixedResults(model: model)
                    .offset(x: drag)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .opacity.combined(with: .offset(x: model.historyOnly ? slideDelta : 0)),
                        removal: .opacity.combined(with: .offset(x: model.historyOnly ? slideDelta : 0))
                    ))
            }
        }
        .clipped()
        .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.06), value: home)
        .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.06), value: model.historyOnly)
    }
}

struct LauncherPanel: View {
    @ObservedObject var model: Launcher
    let swipe: SwipeFeedback
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let light = model.effectiveLightweight
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if model.historyOnly {
                    AdaptiveCircleActionButton(
                        systemName: "chevron.backward",
                        size: 17,
                        lightweight: light,
                        helpText: "返回混合结果  Esc",
                        accessibilityText: "返回混合结果"
                    ) { model.back() }
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(.secondary)
                    InputField(model: model).frame(maxWidth: .infinity)
                    if !model.query.isEmpty {
                        Button { model.query = ""; model.focus?() } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 17))
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 32)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("清空搜索")
                        .accessibilityLabel("清空搜索")
                        .transition(.opacity)
                    }
                }
                .padding(.leading, 17)
                .padding(.trailing, model.query.isEmpty ? 17 : 8)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .modifier(AdaptiveSearchCapsule(lightweight: light))
                if !model.historyOnly {
                    AdaptiveCircleActionButton(
                        systemName: "clipboard",
                        size: 18,
                        lightweight: light,
                        helpText: "剪贴板历史  ⌃⌥V",
                        accessibilityText: "剪贴板历史"
                    ) { model.showHistory() }
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
                if model.hasTouchscreen {
                    AdaptiveCircleActionButton(
                        systemName: "xmark",
                        size: 15,
                        lightweight: light,
                        helpText: "收起面板  Esc",
                        accessibilityText: "收起面板"
                    ) { model.dismiss?() }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.historyOnly)
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)

            PanelContentArea(model: model, swipe: swipe)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().padding(.horizontal, 20)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if opaque {
                Color(nsColor: .windowBackgroundColor)
            } else if light {
                Color(nsColor: .windowBackgroundColor).opacity(scheme == .dark ? 0.92 : 0.95)
            } else {
                PanelMaterial()
            }
        }
        // Rounded clipping & 1px border are applied in hardware on container.layer
        // (eliminating SwiftUI's per-frame offscreen 1300x1300 clipShape mask pass).
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Menu {
                Button("固定文件夹…") { model.addFolders?() }
                Button("刷新应用") { model.scanApps(force: true) }
                Toggle("显示最近安装", isOn: $model.showRecentApps)
                Divider()
                Button("剪贴板历史") { model.showHistory() }
                Button(model.history.enabled ? "暂停记录剪贴板" : "继续记录剪贴板") {
                    model.history.setEnabled(!model.history.enabled)
                }
                Button("清空剪贴板历史…") { model.clearHistory?() }.disabled(model.history.entries.isEmpty)
                Divider()
                if let toggle = model.togglePinch {
                    Button(model.pinchEnabled ? "关闭\(model.gestureLabel)" : "开启\(model.gestureLabel)", action: toggle)
                    Toggle("屏蔽系统捏合展开 Apps", isOn: $model.suppressSystemGestures)
                    Picker("捏合灵敏度", selection: $model.pinchSensitivity) {
                        ForEach(PinchTracker.Sensitivity.allCases, id: \.rawValue) { level in
                            Text(level.title).tag(level)
                        }
                    }.pickerStyle(.menu)
                    if let openSettings = model.openSystemGestureSettings {
                        Button("系统手势设置…", action: openSettings)
                    }
                }
                Picker("渲染模式", selection: $model.renderPreference) {
                    ForEach(Launcher.RenderPreference.allCases, id: \.rawValue) { mode in
                        Text(mode.title).tag(mode)
                    }
                }.pickerStyle(.menu)
                if let toggle = model.toggleLogin {
                    Button(model.launchAtLogin ? "关闭登录时启动" : "开启登录时启动", action: toggle)
                }
                Button("退出 LaunchDock") { NSApp.terminate(nil) }
            } label: {
                Label("选项", systemImage: "slider.horizontal.3")
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if !model.notice.isEmpty {
                Text(model.notice).foregroundStyle(.primary).lineLimit(1).help(model.notice)
            } else if !model.history.message.isEmpty {
                Text(model.history.message).foregroundStyle(.orange).lineLimit(1).help(model.history.message)
            } else if model.historyOnly {
                Text("\(model.foundClips.count) 条  ·  本机保留 7 天")
            } else if !model.history.enabled {
                Label("剪贴板已暂停", systemImage: "pause.circle")
            } else if model.isHome {
                Text("\(model.apps.count) 个应用  ·  \(model.folders.count) 个文件夹")
            }

            Spacer(minLength: 4)

            if model.historyOnly {
                Text(model.hasTouchscreen ? "右滑返回    点选复制" : "↩ 复制    ⌘⌫ 删除")
            } else if model.isHome {
                if model.hasTouchscreen {
                    Text("左滑剪贴板    捏合呼出")
                } else {
                    if model.clipboardKeyReady { Text("⌃⌥V 剪贴板") }
                    if model.hotKeyReady { Text("⌃⌥空格 呼出") }
                }
            } else if case .clip = model.current {
                Text("↩ 复制    ⌘→ 剪贴板")
            } else {
                Text("↩ 打开    ⌘↩ 访达")
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 23)
        .frame(height: 44)
    }
}

struct AppMenu: View {
    let item: AppEntry
    let model: Launcher
    var body: some View {
        Button("打开") { model.open(item.url, app: true) }
        Button("在访达中显示") { model.open(item.url, app: true, reveal: true) }
        Divider()
        let pinned = model.pins.contains(item.path)
        Button(pinned ? "从常用移除" : "固定到常用") { model.togglePin(item.path) }
        if pinned, let i = model.pins.firstIndex(of: item.path) {
            Button("向前移") { model.movePin(item.path, by: -1) }.disabled(i == 0)
            Button("向后移") { model.movePin(item.path, by: 1) }.disabled(i == model.pins.count - 1)
        }
    }
}

private struct FolderMenu: View {
    let folder: PinnedFolder
    let model: Launcher
    var body: some View {
        Button("打开文件夹") { model.open(folder.url) }
        Button("在访达中显示") { model.open(folder.url, reveal: true) }
        Button("复制路径") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(folder.path, forType: .string) }
        Divider()
        if let i = model.folders.firstIndex(of: folder) {
            Button("向前移") { model.moveFolder(folder.path, by: -1) }.disabled(i == 0)
            Button("向后移") { model.moveFolder(folder.path, by: 1) }.disabled(i == model.folders.count - 1)
        }
        Button("取消固定") { model.removeFolder(folder.path) }
    }
}

private struct HistoryHeader: View {
    @ObservedObject var model: Launcher
    var body: some View {
        HStack(spacing: 12) {
            Text("剪贴板历史").font(.system(size: 17, weight: .semibold))
            Spacer()
            Button {
                model.history.setEnabled(!model.history.enabled)
            } label: {
                Label(model.history.enabled ? "暂停记录" : "恢复记录",
                      systemImage: model.history.enabled ? "pause.circle" : "play.circle")
                    .padding(.horizontal, 8)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
            }
            Button { model.clearHistory?() } label: {
                Image(systemName: "trash")
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .disabled(model.history.entries.isEmpty)
            .help("清空剪贴板历史")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 9)
        .padding(.bottom, 6)
    }
}

private struct MixedResults: View {
    @ObservedObject var model: Launcher
    var body: some View {
        let allowHover = !model.hasTouchscreen || model.hasTrackpad
        VStack(spacing: 0) {
            if model.historyOnly {
                HistoryHeader(model: model).padding(.horizontal, 15).padding(.top, 6)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if !model.matches.isEmpty {
                            heading("应用")
                            ForEach(Array(model.matches.enumerated()), id: \.element.path) { i, app in
                                ResultRow(name: app.name, subtitle: "", selected: i == model.selection, allowHover: allowHover) {
                                    if let cg = IconStore.cgImage(for: app) {
                                        Image(decorative: cg, scale: IconStore.displayScale).resizable()
                                    } else {
                                        Image(systemName: "app").font(.system(size: 26)).foregroundStyle(.secondary)
                                    }
                                } action: {
                                    model.open(app.url, app: true, reveal: NSEvent.modifierFlags.contains(.command))
                                }
                                .contextMenu { AppMenu(item: app, model: model) }
                                .id("app:" + app.path)
                            }
                        }
                        if !model.foundFolders.isEmpty {
                            heading("固定文件夹")
                            ForEach(Array(model.foundFolders.enumerated()), id: \.element.path) { n, f in
                                let i = model.matches.count + n
                                ResultRow(name: f.name, subtitle: f.shortPath, selected: i == model.selection, allowHover: allowHover) {
                                    Image(systemName: "folder.fill").font(.system(size: 28)).foregroundStyle(.cyan.gradient)
                                } action: {
                                    model.open(f.url, reveal: NSEvent.modifierFlags.contains(.command))
                                }
                                .help(f.shortPath)
                                .contextMenu { FolderMenu(folder: f, model: model) }
                                .id("folder:" + f.path)
                            }
                        }
                        if !model.foundClips.isEmpty {
                            if !model.historyOnly {
                                HStack {
                                    heading("剪贴板")
                                    Spacer()
                                    Button("查看全部 ›") { model.showHistory() }
                                        .buttonStyle(.link)
                                        .padding(.trailing, 10)
                                }
                            }
                            ForEach(Array(model.foundClips.enumerated()), id: \.element.id) { n, item in
                                let i = model.matches.count + model.foundFolders.count + n
                                ClipRow(
                                    model: model,
                                    item: item,
                                    selected: model.selection == i,
                                    showQuickDelete: model.historyOnly && model.hasTouchscreen,
                                    allowHover: allowHover
                                )
                                .equatable()
                                .id("clip:" + item.id.uuidString)
                            }
                        }
                        if !model.hasAnyResults {
                            VStack(spacing: 10) {
                                Image(systemName: model.historyOnly ? "clipboard" : "magnifyingglass").font(.system(size: 30))
                                Text(model.query.isEmpty ? "暂无剪贴板记录" : "没有匹配结果").font(.headline)
                                if model.historyOnly && model.query.isEmpty {
                                    Text(model.history.enabled ? "新复制的文字和图片会显示在这里" : "已暂停记录").font(.callout)
                                }
                            }
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 90)
                        }
                    }
                    .id((model.historyOnly ? "clips:" : "mixed:") + model.query)
                    .padding(.horizontal, 15)
                    .padding(.bottom, 12)
                }
                .onChange(of: model.selection) { _, _ in
                    if let id = model.scrollID { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 17, weight: .semibold)).padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
    }
}

private struct ClipRow: View, Equatable {
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    let model: Launcher
    let item: Clip
    let selected: Bool
    let showQuickDelete: Bool
    let allowHover: Bool

    static func == (lhs: ClipRow, rhs: ClipRow) -> Bool {
        lhs.item.id == rhs.item.id &&
        lhs.item.date == rhs.item.date &&
        lhs.selected == rhs.selected &&
        lhs.showQuickDelete == rhs.showQuickDelete &&
        lhs.allowHover == rhs.allowHover
    }

    var body: some View {
        HStack(spacing: 4) {
            ResultRow(
                name: item.title,
                subtitle: item.source + "  ·  " + Self.dateFormatter.string(from: item.date),
                selected: selected,
                allowHover: allowHover
            ) {
                if let bytes = item.image, let cg = ClipThumb.cgImage(item.id, bytes) {
                    Image(decorative: cg, scale: IconStore.displayScale)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                } else {
                    Image(systemName: "doc.on.clipboard").font(.system(size: 22)).foregroundStyle(.secondary)
                }
            } action: {
                model.copyEntry(item)
            }
            if showQuickDelete {
                Button {
                    model.history.remove(item.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("删除这条记录")
                .accessibilityLabel("删除这条记录")
            }
        }
        .contextMenu {
            Button("复制") { model.copyEntry(item) }
            Button("删除这条记录", role: .destructive) { model.history.remove(item.id) }
        }
    }
}

@MainActor enum ClipThumb {
    private static var images: [UUID: CGImage] = [:]
    private static var order: [UUID] = []
    private static let limit = 48

    static func cgImage(_ id: UUID, _ data: Data) -> CGImage? {
        if let hit = images[id] { return hit }
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 72,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        images[id] = cg
        order.append(id)
        if order.count > limit {
            let old = order.removeFirst()
            images.removeValue(forKey: old)
        }
        return cg
    }
}

private struct ResultRow<Symbol: View>: View {
    let name: String
    let subtitle: String
    let selected: Bool
    let allowHover: Bool
    @ViewBuilder var symbol: () -> Symbol
    let action: () -> Void
    @ViewState var over = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 13) {
                symbol().frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 15, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if !subtitle.isEmpty {
                        Text(subtitle).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).font(.system(size: 12))
                    }
                }
                Spacer(minLength: 0)
                if selected { Image(systemName: "return").foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.2) : over ? .primary.opacity(0.065) : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { if allowHover { over = $0 } }
    }
}

// Command Line Tools 27 ships the property wrapper without the SwiftUI macro plugin.
typealias ViewState<Value> = SwiftUI.State<Value>
