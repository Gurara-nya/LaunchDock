import AppKit
import QuartzCore
import SwiftUI

/// Pre-rasterizes application icons into exact display-sized immutable CGImages
/// (e.g. 124x124 px @2x instead of 1024x1024 multi-rep NSImages) off the main thread.
@MainActor enum IconStore {
    private static var images: [String: CGImage] = [:]
    private static var inFlight: Set<String> = []
    private static var prefetchTask: Task<Void, Never>?
    private static var symbolCache: [String: CGImage] = [:]
    private static var waiters: [ObjectIdentifier: (String) -> Void] = [:]

    nonisolated static let targetPoints: CGFloat = 62
    static var displayScale: CGFloat {
        max(1, min(3, (NSScreen.main?.backingScaleFactor ?? 2).rounded()))
    }
    private static var targetPixels: Int {
        Int(targetPoints * displayScale)
    }

    static func addObserver(_ owner: AnyObject, handler: @escaping (String) -> Void) {
        waiters[ObjectIdentifier(owner)] = handler
    }

    static func removeObserver(_ owner: AnyObject) {
        waiters.removeValue(forKey: ObjectIdentifier(owner))
    }

    static func invalidate(paths: [String]) {
        for path in paths {
            images.removeValue(forKey: path)
            inFlight.remove(path)
        }
    }

    nonisolated private static func rasterize(path: String, pixels: Int) -> CGImage? {
        let raw = NSWorkspace.shared.icon(forFile: path)
        let size = NSSize(width: targetPoints, height: targetPoints)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            ctx.imageInterpolation = .high
            NSGraphicsContext.current = ctx
            raw.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    static func cachedCGImage(for path: String) -> CGImage? {
        images[path]
    }

    /// Returns cached CGImage immediately or rasterizes synchronously on first miss
    /// (used for small search result lists).
    static func cgImage(for app: AppEntry) -> CGImage? {
        if let hit = images[app.path] { return hit }
        if let built = rasterize(path: app.resolvedPath, pixels: targetPixels) {
            images[app.path] = built
            return built
        }
        return nil
    }

    /// Requests an icon asynchronously for the main AppGrid without blocking scroll frames.
    static func requestAsync(for app: AppEntry) -> CGImage? {
        if let hit = images[app.path] { return hit }
        guard !inFlight.contains(app.path) else { return nil }
        inFlight.insert(app.path)
        let path = app.path
        let resolved = app.resolvedPath
        let pixels = targetPixels
        Task.detached(priority: .userInitiated) {
            let built = rasterize(path: resolved, pixels: pixels)
            await MainActor.run {
                inFlight.remove(path)
                guard let built else { return }
                images[path] = built
                for cb in waiters.values { cb(path) }
            }
        }
        return nil
    }

    static func prefetch(_ apps: [AppEntry], priorityPaths: [String] = [], invalidatedPaths: [String] = []) {
        if !invalidatedPaths.isEmpty {
            invalidate(paths: invalidatedPaths)
        }
        prefetchTask?.cancel()
        let pixels = targetPixels
        let prioritySet = Set(priorityPaths)
        let prioritized = apps.filter { prioritySet.contains($0.path) } + apps.filter { !prioritySet.contains($0.path) }
        let work = prioritized.compactMap { app -> (String, String)? in
            images[app.path] == nil ? (app.path, app.resolvedPath) : nil
        }
        guard !work.isEmpty else { return }
        prefetchTask = Task.detached(priority: .userInitiated) {
            for (index, item) in work.enumerated() {
                if Task.isCancelled { return }
                if index == 30 {
                    // Yield after initial visible viewport icons are warm.
                    await Task.yield()
                }
                guard let built = rasterize(path: item.1, pixels: pixels) else { continue }
                await MainActor.run {
                    if images[item.0] == nil {
                        images[item.0] = built
                        for cb in waiters.values { cb(item.0) }
                    }
                }
            }
        }
    }

    static func symbolCGImage(name: String, pointSize: CGFloat, boxPt: CGFloat, color: NSColor, appearanceKey: String = "any") -> CGImage? {
        let px = Int(boxPt * displayScale)
        let key = "\(name):\(Int(pointSize)):\(px):\(appearanceKey)"
        if let hit = symbolCache[key] { return hit }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            .applying(.init(paletteColors: [color]))
        guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
            return nil
        }
        let size = NSSize(width: boxPt, height: boxPt)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            let drawRect = NSRect(
                x: (boxPt - sym.size.width) * 0.5,
                y: (boxPt - sym.size.height) * 0.5,
                width: sym.size.width,
                height: sym.size.height
            )
            sym.draw(in: drawRect)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = rep.cgImage else { return nil }
        symbolCache[key] = cg
        return cg
    }

    static func folderIconCGImage(sizePt: CGFloat = 22) -> CGImage? {
        symbolCGImage(name: "folder.fill", pointSize: sizePt - 2, boxPt: sizePt, color: .systemCyan)
    }
}

/// Hardware-tiled native AppKit scroll view for LaunchDock's Home grid.
/// Replaces SwiftUI LazyVGrid (which tears down/rebuilds subviews & 90+ hover tracking areas
/// on TurnipMetal during scrolling) with dirty-rect CoreGraphics + GPU tile caching.
struct NativeAppGridView: NSViewRepresentable {
    @ObservedObject var model: Launcher

    func makeNSView(context: Context) -> AppGridScrollView {
        let view = AppGridScrollView(model: model)
        view.sync(with: model)
        return view
    }

    func updateNSView(_ nsView: AppGridScrollView, context: Context) {
        nsView.sync(with: model)
    }
}

@MainActor final class AppGridScrollView: NSScrollView {
    let canvas: AppGridCanvasView

    init(model: Launcher) {
        self.canvas = AppGridCanvasView(model: model)
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        wantsLayer = true
        contentView.wantsLayer = true
        contentView.drawsBackground = false
        documentView = canvas
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        canvas.updateWidth(contentView.bounds.width)
    }

    func sync(with model: Launcher) {
        canvas.sync(with: model)
    }

    func scrollToTop() {
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }
}

@MainActor final class AppGridCanvasView: NSView {
    enum HitTarget: Equatable {
        case app(index: Int, app: AppEntry, rect: CGRect, iconRect: CGRect)
        case folder(index: Int, folder: PinnedFolder, rect: CGRect)
        case addFolder(rect: CGRect)
        case chooseFolderLink(rect: CGRect)

        var frame: CGRect {
            switch self {
            case let .app(_, _, r, _), let .folder(_, _, r), let .addFolder(r), let .chooseFolderLink(r):
                return r
            }
        }
    }

    private struct SectionHeader {
        let title: String
        let rect: CGRect
    }

    private struct CachedDrawStyle {
        let isDark: Bool
        let headerAttrs: [NSAttributedString.Key: Any]
        let tileLabelAttrs: [NSAttributedString.Key: Any]
        let folderLabelAttrs: [NSAttributedString.Key: Any]
        let linkAttrs: [NSAttributedString.Key: Any]
        let separatorColor: CGColor
        let selectedTileColor: CGColor
        let hoveredTileColor: CGColor
        let selectedFolderColor: CGColor
        let hoveredFolderColor: CGColor
        let idleFolderColor: CGColor
        let placeholderColor: CGColor
        let plusCG: CGImage?
    }

    private unowned let model: Launcher
    private var apps: [AppEntry] = []
    private var favorites: [AppEntry] = []
    private var recentApps: [AppEntry] = []
    private var folders: [PinnedFolder] = []
    private var selectedIndex: Int?
    private var hoveredIndex: Int?
    private var pressedTarget: HitTarget?
    private var enableHoverTracking = false
    private var trackingArea: NSTrackingArea?
    private var lastWidth: CGFloat = 0
    private var drawStyle: CachedDrawStyle?

    // Precomputed layout geometry (sorted in non-decreasing minY order for fast dirty-rect culling)
    private var headers: [SectionHeader] = []
    private var dividers: [CGRect] = []
    private var items: [HitTarget] = []
    private var rectByActionIndex: [Int: CGRect] = [:]
    private var rectsByAppPath: [String: [CGRect]] = [:]
    private var contentHeight: CGFloat = 100

    // GPU-composited tactile press overlay (avoids redrawing the grid on finger down/up)
    private let pressLayer: CALayer = {
        let layer = CALayer()
        layer.isHidden = true
        layer.cornerCurve = .continuous
        return layer
    }()

    // Cached paragraph styles
    private static let centerStyle: NSMutableParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineBreakMode = .byTruncatingMiddle
        return p
    }()
    private static let leftStyle: NSMutableParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.alignment = .left
        p.lineBreakMode = .byTruncatingMiddle
        return p
    }()

    override var isFlipped: Bool { true }
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(model: Launcher) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 650, height: 400))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.addSublayer(pressLayer)

        IconStore.addObserver(self) { [weak self] path in
            self?.invalidateIcon(forPath: path)
        }
    }

    deinit {
        MainActor.assumeIsolated {
            IconStore.removeObserver(self)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        drawStyle = nil
        needsDisplay = true
    }

    private func resolvedStyle() -> CachedDrawStyle {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if let drawStyle, drawStyle.isDark == isDark { return drawStyle }
        var built: CachedDrawStyle!
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let plusCG = IconStore.symbolCGImage(
                name: "plus.circle",
                pointSize: 17,
                boxPt: 22,
                color: .secondaryLabelColor,
                appearanceKey: isDark ? "dark" : "light"
            )
            built = CachedDrawStyle(
                isDark: isDark,
                headerAttrs: [
                    .font: NSFont.systemFont(ofSize: 18, weight: .semibold),
                    .foregroundColor: NSColor.labelColor
                ],
                tileLabelAttrs: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: Self.centerStyle
                ],
                folderLabelAttrs: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: Self.leftStyle
                ],
                linkAttrs: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: NSColor.controlAccentColor
                ],
                separatorColor: NSColor.separatorColor.cgColor,
                selectedTileColor: NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor,
                hoveredTileColor: NSColor.labelColor.withAlphaComponent(0.08).cgColor,
                selectedFolderColor: NSColor.controlAccentColor.withAlphaComponent(0.23).cgColor,
                hoveredFolderColor: NSColor.labelColor.withAlphaComponent(0.11).cgColor,
                idleFolderColor: NSColor.labelColor.withAlphaComponent(0.048).cgColor,
                placeholderColor: NSColor.labelColor.withAlphaComponent(0.06).cgColor,
                plusCG: plusCG
            )
        }
        drawStyle = built
        return built
    }

    private func invalidateIcon(forPath path: String) {
        guard let rects = rectsByAppPath[path] else { return }
        for r in rects {
            setNeedsDisplay(r)
        }
    }

    func updateWidth(_ width: CGFloat) {
        let rounded = max(240, floor(width))
        guard abs(rounded - lastWidth) >= 0.5 else { return }
        lastWidth = rounded
        rebuildLayout()
    }

    func sync(with model: Launcher) {
        let dataChanged = apps != model.apps
            || favorites != model.favorites
            || recentApps != model.recentApps
            || folders != model.folders
        let nextSelection: Int? = model.listFocused ? model.selection : nil
        let selectionChanged = selectedIndex != nextSelection
        let shouldHover = !model.hasTouchscreen || model.hasTrackpad

        if shouldHover != enableHoverTracking {
            enableHoverTracking = shouldHover
            if !shouldHover, let old = hoveredIndex {
                hoveredIndex = nil
                if let r = rectByActionIndex[old] { setNeedsDisplay(r) }
            }
            updateTrackingAreas()
        }

        if dataChanged {
            apps = model.apps
            favorites = model.favorites
            recentApps = model.recentApps
            folders = model.folders
            selectedIndex = nextSelection
            clearPressVisual(animated: false)
            rebuildLayout()
            return
        }

        if selectionChanged {
            let old = selectedIndex
            selectedIndex = nextSelection
            if let old, let r = rectByActionIndex[old] { setNeedsDisplay(r) }
            if let nextSelection, let r = rectByActionIndex[nextSelection] {
                setNeedsDisplay(r)
                smoothScrollToVisible(r.insetBy(dx: 0, dy: -12))
            }
        }
    }

    private func smoothScrollToVisible(_ rect: CGRect) {
        guard let sv = enclosingScrollView else {
            scrollToVisible(rect)
            return
        }
        let clip = sv.contentView
        let vis = clip.bounds
        var targetY = vis.origin.y
        if rect.minY < vis.minY {
            targetY = rect.minY
        } else if rect.maxY > vis.maxY {
            targetY = rect.maxY - vis.height
        } else {
            return
        }
        let maxY = max(0, bounds.height - vis.height)
        targetY = min(maxY, max(0, targetY))
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            clip.scroll(to: NSPoint(x: vis.origin.x, y: targetY))
            sv.reflectScrolledClipView(clip)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clip.animator().setBoundsOrigin(NSPoint(x: vis.origin.x, y: targetY))
            } completionHandler: { [weak sv, weak clip] in
                Task { @MainActor in
                    if let sv, let clip { sv.reflectScrolledClipView(clip) }
                }
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
            trackingArea = nil
        }
        guard enableHoverTracking else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func rebuildLayout() {
        let width = lastWidth > 0 ? lastWidth : max(240, bounds.width)
        let padX: CGFloat = 15
        let innerWidth = max(200, width - padX * 2)

        headers.removeAll(keepingCapacity: true)
        dividers.removeAll(keepingCapacity: true)
        items.removeAll(keepingCapacity: true)
        rectByActionIndex.removeAll(keepingCapacity: true)
        rectsByAppPath.removeAll(keepingCapacity: true)

        var y: CGFloat = 8
        var actionIdx = 0

        func layoutApps(_ list: [AppEntry]) {
            let cols = 5
            let spacingX: CGFloat = 5
            let spacingY: CGFloat = 6
            let tileW = floor((innerWidth - spacingX * CGFloat(cols - 1)) / CGFloat(cols))
            let tileH: CGFloat = 102
            let iconSize: CGFloat = 62

            for (i, app) in list.enumerated() {
                let col = i % cols
                let row = i / cols
                let x = padX + CGFloat(col) * (tileW + spacingX)
                let ty = y + CGFloat(row) * (tileH + spacingY)
                let rect = CGRect(x: x, y: ty, width: tileW, height: tileH)
                let iconRect = CGRect(
                    x: floor(rect.midX - iconSize * 0.5),
                    y: rect.minY + 10,
                    width: iconSize,
                    height: iconSize
                )
                items.append(.app(index: actionIdx, app: app, rect: rect, iconRect: iconRect))
                rectByActionIndex[actionIdx] = rect
                rectsByAppPath[app.path, default: []].append(rect)
                actionIdx += 1
            }
            if !list.isEmpty {
                let rows = (list.count + cols - 1) / cols
                y += CGFloat(rows) * tileH + CGFloat(max(0, rows - 1)) * spacingY
            }
        }

        // Section 1: Favorites ("常用")
        if !favorites.isEmpty {
            headers.append(SectionHeader(title: "常用", rect: CGRect(x: padX + 10, y: y, width: innerWidth - 20, height: 24)))
            y += 32
            layoutApps(favorites)
            y += 12
            dividers.append(CGRect(x: padX + 7, y: y, width: innerWidth - 14, height: 1))
            y += 12
        }

        // Section 2: Recently Installed ("最近安装")
        if !recentApps.isEmpty {
            headers.append(SectionHeader(title: "最近安装", rect: CGRect(x: padX + 10, y: y, width: innerWidth - 20, height: 24)))
            y += 32
            layoutApps(recentApps)
            y += 12
            dividers.append(CGRect(x: padX + 7, y: y, width: innerWidth - 14, height: 1))
            y += 12
        }

        // Section 3: Pinned Folders ("固定文件夹")
        headers.append(SectionHeader(title: "固定文件夹", rect: CGRect(x: padX + 10, y: y, width: innerWidth - 60, height: 24)))
        let addRect = CGRect(x: padX + innerWidth - 38, y: y - 5, width: 34, height: 34)
        items.append(.addFolder(rect: addRect))
        y += 32

        if folders.isEmpty {
            let chooseRect = CGRect(x: padX + 10, y: y, width: 120, height: 28)
            items.append(.chooseFolderLink(rect: chooseRect))
            y += 34
        } else {
            let cols = 3
            let spacing: CGFloat = 6
            let cellW = floor((innerWidth - spacing * CGFloat(cols - 1)) / CGFloat(cols))
            let cellH: CGFloat = 40
            for (i, folder) in folders.enumerated() {
                let col = i % cols
                let row = i / cols
                let x = padX + CGFloat(col) * (cellW + spacing)
                let fy = y + CGFloat(row) * (cellH + spacing)
                let rect = CGRect(x: x, y: fy, width: cellW, height: cellH)
                items.append(.folder(index: actionIdx, folder: folder, rect: rect))
                rectByActionIndex[actionIdx] = rect
                actionIdx += 1
            }
            let rows = (folders.count + cols - 1) / cols
            y += CGFloat(rows) * cellH + CGFloat(max(0, rows - 1)) * spacing
        }

        y += 12
        dividers.append(CGRect(x: padX + 7, y: y, width: innerWidth - 14, height: 1))
        y += 12

        // Section 4: All Apps ("全部应用")
        headers.append(SectionHeader(title: "全部应用", rect: CGRect(x: padX + 10, y: y, width: innerWidth - 20, height: 24)))
        y += 32
        if apps.isEmpty {
            y += 90
        } else {
            layoutApps(apps)
        }
        y += 16

        contentHeight = max(y, enclosingScrollView?.contentView.bounds.height ?? 300)
        setFrameSize(NSSize(width: width, height: contentHeight))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let style = resolvedStyle()
        let dirtyMinY = dirtyRect.minY
        let dirtyMaxY = dirtyRect.maxY

        // Section titles
        for h in headers {
            if h.rect.minY > dirtyMaxY { break }
            if h.rect.maxY < dirtyMinY { continue }
            if h.rect.intersects(dirtyRect) {
                (h.title as NSString).draw(in: h.rect, withAttributes: style.headerAttrs)
            }
        }

        // Dividers
        ctx.setFillColor(style.separatorColor)
        for d in dividers {
            if d.minY > dirtyMaxY { break }
            if d.maxY < dirtyMinY { continue }
            if d.intersects(dirtyRect) { ctx.fill(d) }
        }

        let folderCG = IconStore.folderIconCGImage(sizePt: 22)

        for target in items {
            let rect = target.frame
            if rect.minY > dirtyMaxY { break }
            if rect.maxY < dirtyMinY { continue }
            guard rect.intersects(dirtyRect) else { continue }

            switch target {
            case let .app(index, app, rect, iconRect):
                let isSelected = selectedIndex == index
                let isHovered = hoveredIndex == index
                if isSelected || isHovered {
                    let path = CGPath(roundedRect: rect, cornerWidth: 15, cornerHeight: 15, transform: nil)
                    ctx.setFillColor(isSelected ? style.selectedTileColor : style.hoveredTileColor)
                    ctx.addPath(path)
                    ctx.fillPath()
                }
                if let cg = IconStore.requestAsync(for: app) {
                    drawFlippedCGImage(cg, in: iconRect, context: ctx)
                } else {
                    let ph = CGPath(roundedRect: iconRect.insetBy(dx: 4, dy: 4), cornerWidth: 14, cornerHeight: 14, transform: nil)
                    ctx.setFillColor(style.placeholderColor)
                    ctx.addPath(ph)
                    ctx.fillPath()
                }
                let textRect = CGRect(x: rect.minX + 4, y: iconRect.maxY + 6, width: rect.width - 8, height: 18)
                (app.name as NSString).draw(in: textRect, withAttributes: style.tileLabelAttrs)

            case let .folder(index, folder, rect):
                let isSelected = selectedIndex == index
                let isHovered = hoveredIndex == index
                let bg = isSelected ? style.selectedFolderColor : (isHovered ? style.hoveredFolderColor : style.idleFolderColor)
                let path = CGPath(roundedRect: rect, cornerWidth: 10, cornerHeight: 10, transform: nil)
                ctx.setFillColor(bg)
                ctx.addPath(path)
                ctx.fillPath()

                if let folderCG {
                    let fRect = CGRect(x: rect.minX + 10, y: floor(rect.midY - 11), width: 22, height: 22)
                    drawFlippedCGImage(folderCG, in: fRect, context: ctx)
                }
                let textRect = CGRect(x: rect.minX + 39, y: floor(rect.midY - 9), width: rect.width - 48, height: 18)
                (folder.name as NSString).draw(in: textRect, withAttributes: style.folderLabelAttrs)

            case let .addFolder(rect):
                if let plusCG = style.plusCG {
                    let drawRect = CGRect(x: floor(rect.midX - 11), y: floor(rect.midY - 11), width: 22, height: 22)
                    drawFlippedCGImage(plusCG, in: drawRect, context: ctx)
                }

            case let .chooseFolderLink(rect):
                ("选择文件夹…" as NSString).draw(in: rect.offsetBy(dx: 0, dy: 4), withAttributes: style.linkAttrs)
            }
        }
    }

    private func drawFlippedCGImage(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    // MARK: - Hit Testing & Mouse / Touch Events

    private func hitTestItem(at point: NSPoint) -> HitTarget? {
        for target in items {
            let r = target.frame
            if r.minY > point.y { break }
            if r.maxY < point.y { continue }
            if r.contains(point) { return target }
        }
        return nil
    }

    private func showPressVisual(for target: HitTarget) {
        let rect = target.frame
        let corner: CGFloat
        switch target {
        case .app: corner = 15
        case .folder: corner = 10
        case .addFolder: corner = 17
        case .chooseFolderLink: corner = 6
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pressLayer.removeAllAnimations()
        pressLayer.frame = rect
        pressLayer.cornerRadius = corner
        pressLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
        pressLayer.opacity = 1
        pressLayer.transform = CATransform3DMakeScale(0.945, 0.945, 1)
        pressLayer.isHidden = false
        CATransaction.commit()

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = 0.945
        scale.duration = 0.085
        scale.timingFunction = CAMediaTimingFunction(name: .easeOut)
        pressLayer.add(scale, forKey: "press")
    }

    private func clearPressVisual(animated: Bool) {
        pressedTarget = nil
        guard !pressLayer.isHidden else { return }
        if !animated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pressLayer.removeAllAnimations()
            pressLayer.isHidden = true
            CATransaction.commit()
            return
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.pressedTarget == nil else { return }
                self.pressLayer.isHidden = true
            }
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = pressLayer.presentation()?.opacity ?? pressLayer.opacity
        fade.toValue = Float(0)
        fade.duration = 0.12
        CATransaction.setDisableActions(true)
        pressLayer.opacity = 0
        pressLayer.add(fade, forKey: "release")
        CATransaction.commit()
    }

    override func mouseMoved(with event: NSEvent) {
        guard enableHoverTracking else { return }
        let p = convert(event.locationInWindow, from: nil)
        let next: Int?
        switch hitTestItem(at: p) {
        case let .app(index, _, _, _), let .folder(index, _, _): next = index
        default: next = nil
        }
        guard next != hoveredIndex else { return }
        let old = hoveredIndex
        hoveredIndex = next
        if let old, let r = rectByActionIndex[old] { setNeedsDisplay(r) }
        if let next, let r = rectByActionIndex[next] { setNeedsDisplay(r) }
    }

    override func mouseExited(with event: NSEvent) {
        guard let old = hoveredIndex else { return }
        hoveredIndex = nil
        if let r = rectByActionIndex[old] { setNeedsDisplay(r) }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let hit = hitTestItem(at: p) else {
            clearPressVisual(animated: false)
            return
        }
        pressedTarget = hit
        showPressVisual(for: hit)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressedTarget else { return }
        let p = convert(event.locationInWindow, from: nil)
        if hitTestItem(at: p) != pressedTarget {
            clearPressVisual(animated: true)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let target = pressedTarget
        clearPressVisual(animated: true)
        guard let target else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard hitTestItem(at: p) == target else { return }
        let reveal = event.modifierFlags.contains(.command)
        switch target {
        case let .app(_, app, _, _):
            model.open(app.url, app: true, reveal: reveal)
        case let .folder(_, folder, _):
            model.open(folder.url, reveal: reveal)
        case .addFolder, .chooseFolderLink:
            model.addFolders?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        clearPressVisual(animated: false)
        let p = convert(event.locationInWindow, from: nil)
        guard let hit = hitTestItem(at: p) else { return }
        let menu = NSMenu()
        switch hit {
        case let .app(_, app, _, _):
            menu.addItem(actionItem("打开") { [weak model] in model?.open(app.url, app: true) })
            menu.addItem(actionItem("在访达中显示") { [weak model] in model?.open(app.url, app: true, reveal: true) })
            menu.addItem(.separator())
            let pinned = model.pins.contains(app.path)
            menu.addItem(actionItem(pinned ? "从常用移除" : "固定到常用") { [weak model] in model?.togglePin(app.path) })
            if pinned, let idx = model.pins.firstIndex(of: app.path) {
                let back = actionItem("向前移") { [weak model] in model?.movePin(app.path, by: -1) }
                back.isEnabled = idx > 0
                menu.addItem(back)
                let fwd = actionItem("向后移") { [weak model] in model?.movePin(app.path, by: 1) }
                fwd.isEnabled = idx < model.pins.count - 1
                menu.addItem(fwd)
            }
        case let .folder(_, folder, _):
            menu.addItem(actionItem("打开文件夹") { [weak model] in model?.open(folder.url) })
            menu.addItem(actionItem("在访达中显示") { [weak model] in model?.open(folder.url, reveal: true) })
            menu.addItem(actionItem("复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(folder.path, forType: .string)
            })
            menu.addItem(.separator())
            if let idx = model.folders.firstIndex(of: folder) {
                let back = actionItem("向前移") { [weak model] in model?.moveFolder(folder.path, by: -1) }
                back.isEnabled = idx > 0
                menu.addItem(back)
                let fwd = actionItem("向后移") { [weak model] in model?.moveFolder(folder.path, by: 1) }
                fwd.isEnabled = idx < model.folders.count - 1
                menu.addItem(fwd)
            }
            menu.addItem(actionItem("取消固定") { [weak model] in model?.removeFolder(folder.path) })
        default:
            return
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func actionItem(_ title: String, handler: @escaping @MainActor () -> Void) -> NSMenuItem {
        ClosureMenuItem(title: title, handler: handler)
    }
}

@MainActor private final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void
    init(title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func invoke() { handler() }
}
