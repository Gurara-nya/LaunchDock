import AppKit
import QuartzCore

/// Container view that hosts the SwiftUI content and observes direct touchscreen
/// contact count so multi-finger gestures cleanly suppress stray single-finger taps
/// and long-presses know when input came from a touch screen.
@MainActor final class TouchHostContainerView: NSView {
    var onDirectTouchCountChanged: ((Int) -> Void)?
    weak var contentCardView: NSView?
    private(set) var activeDirectTouchCount = 0
    private(set) var lastDirectTouchTime: CFTimeInterval = 0

    var isRecentDirectTouch: Bool {
        activeDirectTouchCount > 0 || (CACurrentMediaTime() - lastDirectTouchTime) < 0.14
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        allowedTouchTypes = [.direct]
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Keep the transparent animation bleed margin click-through so tapping
        // just outside the visible card dismisses LaunchDock naturally.
        if let card = contentCardView, !card.frame.contains(point) {
            return nil
        }
        return super.hitTest(point)
    }

    private func updateTouches(from event: NSEvent) {
        let touching = event.touches(matching: .touching, in: self).filter { $0.type == .direct }
        activeDirectTouchCount = touching.count
        lastDirectTouchTime = CACurrentMediaTime()
        onDirectTouchCountChanged?(activeDirectTouchCount)
    }

    override func touchesBegan(with event: NSEvent) {
        updateTouches(from: event)
        super.touchesBegan(with: event)
    }

    override func touchesMoved(with event: NSEvent) {
        updateTouches(from: event)
        super.touchesMoved(with: event)
    }

    override func touchesEnded(with event: NSEvent) {
        updateTouches(from: event)
        super.touchesEnded(with: event)
    }

    override func touchesCancelled(with event: NSEvent) {
        activeDirectTouchCount = 0
        lastDirectTouchTime = CACurrentMediaTime()
        onDirectTouchCountChanged?(0)
        super.touchesCancelled(with: event)
    }
}

/// Pure geometric helper for classifying touch pan / swipe / tap interactions (unit-testable).
struct TouchDragClassifier {
    enum Mode: Equatable {
        case pending
        case verticalScroll
        case horizontalSwipe
    }

    static let dragThreshold: CGFloat = 10
    static let swipeCommitDistance: CGFloat = 56
    static let swipeFlickDistance: CGFloat = 34
    static let swipeFlickVelocity: CGFloat = 260

    static func classify(dx: CGFloat, dy: CGFloat) -> Mode {
        let travel = hypot(dx, dy)
        guard travel >= dragThreshold else { return .pending }
        if abs(dx) > abs(dy) * 1.65 {
            return .horizontalSwipe
        }
        return .verticalScroll
    }

    static func shouldCommitSwipe(dx: CGFloat, velocityX: CGFloat) -> Bool {
        abs(dx) >= swipeCommitDistance || (abs(dx) >= swipeFlickDistance && abs(velocityX) >= swipeFlickVelocity && (dx * velocityX > 0))
    }

    /// Classic damped rubber-band curve for smooth iOS-like overscroll resistance.
    static func rubberBand(_ raw: CGFloat, limit: CGFloat = 68) -> CGFloat {
        let sign: CGFloat = raw >= 0 ? 1 : -1
        let mag = abs(raw)
        return sign * (limit * mag) / (mag + limit * 1.65)
    }
}

@MainActor protocol DirectEventWindow: NSWindow {
    func dispatchDirectEvent(_ event: NSEvent)
}

/// Coordinates direct 1-finger touch scrolling with rubber-band overscroll & 120 Hz
/// momentum inertia, live interactive horizontal swipe navigation (Home <-> Clipboard),
/// and touch long-press context menus inside the LaunchDock panel.
@MainActor final class TouchInteractionController: NSObject {
    private weak var window: DirectEventWindow?
    private weak var container: TouchHostContainerView?
    private let onNavigate: (Bool) -> Bool
    private let onHorizontalPreview: (CGFloat, Bool) -> Void

    private var tracking = false
    private var mode: TouchDragClassifier.Mode = .pending
    private var startPoint: NSPoint = .zero
    private var lastPoint: NSPoint = .zero
    private var lastTimestamp: TimeInterval = 0
    private var velocityX: CGFloat = 0
    private var velocityY: CGFloat = 0
    private var activeScrollView: NSScrollView?
    private var rawOverscrollY: CGFloat = 0
    private var consumedByTouch = false
    private var swipeTriggered = false
    private var longPressTask: Task<Void, Never>?

    // Momentum coasting state
    private var momentumLink: CADisplayLink?
    private var momentumScrollView: NSScrollView?
    private var momentumVelocityY: CGFloat = 0
    private var lastMomentumTick: CFTimeInterval = 0

    // Re-entrancy guard when injecting synthetic cancel / right-click events.
    private var forwardingSynthetic = false

    init(
        window: DirectEventWindow,
        container: TouchHostContainerView,
        onNavigate: @escaping (Bool) -> Bool,
        onHorizontalPreview: @escaping (CGFloat, Bool) -> Void = { _, _ in }
    ) {
        self.window = window
        self.container = container
        self.onNavigate = onNavigate
        self.onHorizontalPreview = onHorizontalPreview
        super.init()
    }

    func stopAll() {
        cancelLongPress()
        stopMomentum()
        if let sv = activeScrollView, rawOverscrollY != 0 {
            snapBackOverscroll(on: sv, animated: false)
        }
        if mode == .horizontalSwipe {
            onHorizontalPreview(0, false)
        }
        tracking = false
        mode = .pending
        activeScrollView = nil
        rawOverscrollY = 0
        consumedByTouch = false
        swipeTriggered = false
    }

    /// Cancels any active 1-finger press/scroll immediately when multi-finger pinch/spread starts.
    func cancelForMultiTouch() {
        stopMomentum()
        cancelLongPress()
        if let sv = activeScrollView, rawOverscrollY != 0 {
            snapBackOverscroll(on: sv, animated: false)
        }
        if mode == .horizontalSwipe {
            onHorizontalPreview(0, true)
        }
        if tracking && !consumedByTouch {
            cancelUnderlyingButtonPress()
        }
        tracking = false
        mode = .pending
        activeScrollView = nil
        rawOverscrollY = 0
        consumedByTouch = true
    }

    /// Intercepts mouse events inside LauncherWindow.sendEvent(_:).
    /// Returns true if the event was consumed and should NOT be forwarded to super.sendEvent.
    func intercept(_ event: NSEvent) -> Bool {
        if forwardingSynthetic { return false }
        guard let window else { return false }

        switch event.type {
        case .leftMouseDown:
            return handleDown(event, in: window)
        case .leftMouseDragged:
            return handleDragged(event, in: window)
        case .leftMouseUp:
            return handleUp(event, in: window)
        case .scrollWheel:
            stopMomentum()
            return false
        default:
            return false
        }
    }

    private func handleDown(_ event: NSEvent, in window: DirectEventWindow) -> Bool {
        cancelLongPress()
        let wasFastCoasting = abs(momentumVelocityY) > 120
        stopMomentum()

        // If 2+ direct fingers are already down (e.g. starting a spread-to-close), swallow stray click.
        if (container?.activeDirectTouchCount ?? 0) >= 2 {
            consumedByTouch = true
            tracking = false
            return true
        }

        let loc = event.locationInWindow
        guard let scrollView = findScrollView(at: loc, in: window) else {
            tracking = false
            consumedByTouch = false
            activeScrollView = nil
            return false
        }

        if rawOverscrollY != 0 {
            snapBackOverscroll(on: scrollView, animated: false)
        }

        tracking = true
        mode = .pending
        startPoint = loc
        lastPoint = loc
        lastTimestamp = event.timestamp
        velocityX = 0
        velocityY = 0
        rawOverscrollY = 0
        activeScrollView = scrollView
        swipeTriggered = false
        consumedByTouch = wasFastCoasting

        if wasFastCoasting {
            return true
        }

        if container?.isRecentDirectTouch == true {
            let pressLocation = loc
            longPressTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(440))
                guard let self, !Task.isCancelled, self.tracking, self.mode == .pending, !self.consumedByTouch else { return }
                self.triggerContextMenu(at: pressLocation)
            }
        }
        return false
    }

    private func handleDragged(_ event: NSEvent, in window: DirectEventWindow) -> Bool {
        guard tracking else { return consumedByTouch }
        let loc = event.locationInWindow
        let dt = max(0.004, min(0.1, event.timestamp - lastTimestamp))
        let stepDx = loc.x - lastPoint.x
        let stepDy = loc.y - lastPoint.y
        velocityX = velocityX * 0.45 + (stepDx / dt) * 0.55
        velocityY = velocityY * 0.45 + (stepDy / dt) * 0.55
        lastPoint = loc
        lastTimestamp = event.timestamp

        let totalDx = loc.x - startPoint.x
        let totalDy = loc.y - startPoint.y

        if mode == .pending {
            let classified = TouchDragClassifier.classify(dx: totalDx, dy: totalDy)
            guard classified != .pending else { return consumedByTouch }
            mode = classified
            cancelLongPress()
            if !consumedByTouch {
                cancelUnderlyingButtonPress()
                consumedByTouch = true
            }
        }

        switch mode {
        case .pending:
            return consumedByTouch
        case .verticalScroll:
            if let sv = activeScrollView {
                scrollWithRubberBand(sv, byDeltaY: stepDy)
            }
            return true
        case .horizontalSwipe:
            onHorizontalPreview(totalDx, false)
            return true
        }
    }

    private func handleUp(_ event: NSEvent, in window: DirectEventWindow) -> Bool {
        cancelLongPress()
        let sv = activeScrollView
        let finishedMode = mode
        let hadOverscroll = rawOverscrollY != 0
        defer {
            tracking = false
            mode = .pending
            activeScrollView = nil
            rawOverscrollY = 0
            swipeTriggered = false
        }
        guard tracking else {
            let swallow = consumedByTouch
            consumedByTouch = false
            return swallow
        }

        if consumedByTouch {
            if finishedMode == .verticalScroll, let sv {
                if hadOverscroll {
                    snapBackOverscroll(on: sv, animated: true)
                } else if abs(velocityY) > 42 {
                    startMomentum(on: sv, velocityY: min(max(velocityY, -3800), 3800))
                }
            } else if finishedMode == .horizontalSwipe {
                let totalDx = event.locationInWindow.x - startPoint.x
                let committed = TouchDragClassifier.shouldCommitSwipe(dx: totalDx, velocityX: velocityX)
                onHorizontalPreview(0, true)
                if committed {
                    _ = onNavigate(totalDx > 0)
                }
            }
            consumedByTouch = false
            return true
        }
        return false
    }

    private func cancelLongPress() {
        longPressTask?.cancel()
        longPressTask = nil
    }

    /// Releases any highlighted control without triggering its click action.
    private func cancelUnderlyingButtonPress() {
        guard let window else { return }
        let offscreen = NSPoint(x: -9999, y: -9999)
        let now = ProcessInfo.processInfo.systemUptime
        forwardingSynthetic = true
        defer { forwardingSynthetic = false }
        if let drag = NSEvent.mouseEvent(
            with: .leftMouseDragged, location: offscreen, modifierFlags: [],
            timestamp: now, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 0
        ) {
            window.dispatchDirectEvent(drag)
        }
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp, location: offscreen, modifierFlags: [],
            timestamp: now, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 0
        ) {
            window.dispatchDirectEvent(up)
        }
    }

    private func triggerContextMenu(at location: NSPoint) {
        guard let window else { return }
        consumedByTouch = true
        tracking = false
        mode = .pending
        cancelUnderlyingButtonPress()

        let now = ProcessInfo.processInfo.systemUptime
        forwardingSynthetic = true
        defer { forwardingSynthetic = false }
        if let rightDown = NSEvent.mouseEvent(
            with: .rightMouseDown, location: location, modifierFlags: [],
            timestamp: now, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        ) {
            window.dispatchDirectEvent(rightDown)
        }
        if let rightUp = NSEvent.mouseEvent(
            with: .rightMouseUp, location: location, modifierFlags: [],
            timestamp: now, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 0
        ) {
            window.dispatchDirectEvent(rightUp)
        }
    }

    private func findScrollView(at windowPoint: NSPoint, in window: NSWindow) -> NSScrollView? {
        guard let contentView = window.contentView else { return nil }
        if let card = container?.contentCardView {
            let local = card.convert(windowPoint, from: nil)
            if !card.bounds.contains(local) || local.y > card.bounds.height - 84 || local.y < 44 {
                return nil
            }
        } else if windowPoint.y > contentView.bounds.height - 84 || windowPoint.y < 44 {
            return nil
        }
        var current = contentView.hitTest(contentView.convert(windowPoint, from: nil))
        while let view = current {
            if let sv = view as? NSScrollView {
                return sv
            }
            current = view.superview
        }
        return nil
    }

    private func scrollWithRubberBand(_ scrollView: NSScrollView, byDeltaY deltaY: CGFloat) {
        guard let docView = scrollView.documentView else { return }
        let clipView = scrollView.contentView
        let visibleHeight = clipView.bounds.height
        let docHeight = docView.frame.height
        let maxY = max(0, docHeight - visibleHeight)

        let currentOrigin = clipView.bounds.origin
        let signedDelta = clipView.isFlipped ? deltaY : -deltaY
        var remaining = signedDelta

        // First unwind any existing rubber-band overscroll before moving content origin.
        if rawOverscrollY != 0 {
            let nextOver = rawOverscrollY + remaining
            if (rawOverscrollY > 0 && nextOver < 0) || (rawOverscrollY < 0 && nextOver > 0) {
                rawOverscrollY = 0
                remaining = nextOver
                applyOverscrollTransform(on: docView, raw: 0)
            } else {
                rawOverscrollY = nextOver
                applyOverscrollTransform(on: docView, raw: rawOverscrollY)
                return
            }
        }

        let desiredY = currentOrigin.y + remaining
        let clampedY = min(maxY, max(0, desiredY))
        if abs(clampedY - currentOrigin.y) > 0.05 {
            clipView.scroll(to: NSPoint(x: currentOrigin.x, y: clampedY))
            scrollView.reflectScrolledClipView(clipView)
        }

        let overflow = desiredY - clampedY
        if abs(overflow) > 0.1 {
            rawOverscrollY += overflow
            applyOverscrollTransform(on: docView, raw: rawOverscrollY)
        }
    }

    private func applyOverscrollTransform(on docView: NSView, raw: CGFloat) {
        docView.wantsLayer = true
        guard let layer = docView.layer else { return }
        let visual = TouchDragClassifier.rubberBand(-raw)
        let ty = docView.isFlipped ? visual : -visual
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "ld.bounce")
        layer.transform = abs(ty) < 0.05 ? CATransform3DIdentity : CATransform3DMakeTranslation(0, ty, 0)
        CATransaction.commit()
    }

    private func snapBackOverscroll(on scrollView: NSScrollView, animated: Bool) {
        rawOverscrollY = 0
        guard let docView = scrollView.documentView, let layer = docView.layer else { return }
        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "ld.bounce")
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
            return
        }
        let fromTransform = layer.presentation()?.transform ?? layer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: fromTransform)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.stiffness = 380
        spring.damping = 28
        spring.duration = min(0.32, spring.settlingDuration)
        layer.add(spring, forKey: "ld.bounce")
        CATransaction.commit()
    }

    @discardableResult
    private func scrollClamped(_ scrollView: NSScrollView, byDeltaY deltaY: CGFloat) -> Bool {
        guard let docView = scrollView.documentView else { return false }
        let clipView = scrollView.contentView
        let maxY = max(0, docView.frame.height - clipView.bounds.height)
        guard maxY > 0.5 else { return false }

        let currentOrigin = clipView.bounds.origin
        let signedDelta = clipView.isFlipped ? deltaY : -deltaY
        let targetY = min(maxY, max(0, currentOrigin.y + signedDelta))
        guard abs(targetY - currentOrigin.y) > 0.05 else { return false }

        clipView.scroll(to: NSPoint(x: currentOrigin.x, y: targetY))
        scrollView.reflectScrolledClipView(clipView)
        return true
    }

    private func startMomentum(on scrollView: NSScrollView, velocityY: CGFloat) {
        stopMomentum()
        guard let container else { return }
        momentumScrollView = scrollView
        momentumVelocityY = velocityY
        lastMomentumTick = CACurrentMediaTime()

        let link = container.displayLink(target: self, selector: #selector(tickMomentum))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        momentumLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func tickMomentum() {
        guard let sv = momentumScrollView, let window, window.isVisible else {
            stopMomentum()
            return
        }
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0.001, now - lastMomentumTick))
        lastMomentumTick = now

        let dy = momentumVelocityY * dt
        let moved = scrollClamped(sv, byDeltaY: dy)
        momentumVelocityY *= pow(0.935, dt * 60.0)
        if !moved || abs(momentumVelocityY) < 10 {
            stopMomentum()
        }
    }

    private func stopMomentum() {
        momentumLink?.invalidate()
        momentumLink = nil
        momentumScrollView = nil
        momentumVelocityY = 0
    }
}
