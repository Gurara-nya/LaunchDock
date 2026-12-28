import AppKit
import os

/// Coalesces high-frequency (120–240 Hz) native touch frames into a single pending
/// slot so the main actor always processes the freshest geometry without frame backlog.
private final class PendingTouchFrame: @unchecked Sendable {
    struct Payload {
        var radius: Double
        var x: Double
        var y: Double
        var time: Double
        var source: LDInputSourceMask
    }

    private let lock = OSAllocatedUnfairLock<Payload?>(initialState: nil)
    private let scheduled = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// Returns true if the caller should schedule a drain on the main queue.
    func push(_ payload: Payload) -> Bool {
        lock.withLock { current in
            if let existing = current, existing.radius <= 0, payload.radius > 0 {
                // Keep new gesture start if it superseded a release frame.
                current = payload
            } else {
                current = payload
            }
        }
        return scheduled.withLock { already in
            if already { return false }
            already = true
            return true
        }
    }

    func pop() -> Payload? {
        scheduled.withLock { $0 = false }
        return lock.withLock { current in
            defer { current = nil }
            return current
        }
    }

    func clear() {
        lock.withLock { $0 = nil }
        scheduled.withLock { $0 = false }
    }
}

/// Only the centroid and spread of a multi-touch gesture leave the native callback.
/// Supports both built-in Mac trackpads (4-finger) and HID touchscreens (4/5-finger).
@MainActor final class TrackpadController {
    private var tracker = PinchTracker()
    private var generation = 0
    private var active = false
    private var activeSource: LDInputSourceMask = []
    private var release: Task<Void, Never>?
    private weak var window: WindowHost?
    private let pending = PendingTouchFrame()

    var availableSources: LDInputSourceMask { LDAvailableTouchSources() }

    @discardableResult
    func start(host: WindowHost, onAvailabilityChange: (@MainActor (LDInputSourceMask) -> Void)? = nil) -> LDInputSourceMask {
        stop()
        window = host
        let token = generation
        pending.clear()
        let pendingRef = pending

        let mask = LDStartTouchGestures({ [weak self] radius, x, y, source in
            let time = ProcessInfo.processInfo.systemUptime
            let needsDrain = pendingRef.push(.init(radius: radius, x: x, y: y, time: time, source: source))
            guard needsDrain else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token, self.active else { return }
                guard let frame = pendingRef.pop() else { return }
                self.consume(frame, token: token)
            }
        }, { [weak self] updatedMask in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token, self.active else { return }
                onAvailabilityChange?(updatedMask)
            }
        })

        // Keep session active even if only hotplugging is waiting (mask may become non-empty
        // once an external USB touchscreen connects), while reporting initial availability.
        active = true
        return mask
    }

    private func consume(_ frame: PendingTouchFrame.Payload, token: Int) {
        release?.cancel()
        if frame.radius <= 0 {
            let bridgeMs = frame.source.contains(.touchscreen) ? 42 : 58
            // Bridge brief single-frame contact drops as a thumb or fifth finger rolls off.
            release = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(bridgeMs))
                guard let self, !Task.isCancelled, self.generation == token, self.active else { return }
                self.deliver(radius: 0, x: 0, y: 0, time: frame.time, source: frame.source)
                self.activeSource = []
            }
        } else {
            release = nil
            if !activeSource.isEmpty && activeSource != frame.source {
                deliver(radius: 0, x: 0, y: 0, time: frame.time, source: activeSource)
            }
            activeSource = frame.source
            deliver(radius: frame.radius, x: frame.x, y: frame.y, time: frame.time, source: frame.source)
        }
    }

    private func deliver(radius: Double, x: Double, y: Double, time: Double, source: LDInputSourceMask) {
        tracker.sensitivity = window?.model.pinchSensitivity ?? .sensitive
        if let action = tracker.frame(radius: radius, x: x, y: y, time: time) {
            window?.trackPinch(action, source: source)
        }
    }

    func stop() {
        generation += 1
        release?.cancel()
        release = nil
        pending.clear()
        if active { LDStopPinch() }
        active = false
        activeSource = []
        tracker = PinchTracker()
        window?.trackPinch(.ended(open: true, commit: false))
        window?.trackPinch(.ended(open: false, commit: false))
        window = nil
    }
}
