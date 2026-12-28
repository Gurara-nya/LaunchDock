import AppKit
import Metal
import QuartzCore
import SwiftUI

enum RenderPerformance {
    /// Non-Apple / translated Metal GPUs (such as Qualcomm Adreno TurnipMetal on ported tablets)
    /// suffer shader-compilation stalls and RenderBox timeouts with macOS 26+ Liquid Glass
    /// refraction passes and continuous behind-window blur compositing.
    static let preferLightweightBackdrop: Bool = {
        guard let name = MTLCreateSystemDefaultDevice()?.name.lowercased() else { return true }
        return !name.contains("apple")
    }()

    static func resolveLightweight(_ preference: Launcher.RenderPreference) -> Bool {
        switch preference {
        case .auto: return preferLightweightBackdrop
        case .lightweight: return true
        case .glass: return false
        }
    }
}

/// Pure GPU Core Animation motion driver for show, hide, and interactive pinch/spread.
/// Keeps NSWindow.alphaValue fixed at 1.0 so WindowServer never executes per-frame
/// CGSSetWindowAlpha IPC or CPU NSAnimation timers during 120 Hz gestures.
/// Operates inside a window with a 32pt transparent bleed margin so scales > 1.0,
/// vertical lifts, and spring overshoots never clip rounded corners.
@MainActor final class PanelMotion {
    enum Style: Equatable {
        case pop    // Keyboard shortcut / Dock click: lifts gently up from 0.94 -> 1.0
        case pinch  // 4/5-finger pinch/spread: converges inward from 1.06 -> 1.0 (and expands outward on spread)
    }

    private var generation: UInt64 = 0
    private var lastPlaced: (progress: CGFloat, style: Style)?
    var reduce: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var closeTime: TimeInterval { reduce ? 0 : 0.14 }

    private func transform(for progress: CGFloat, bounds: CGRect, style: Style) -> CATransform3D {
        let p = min(1, max(0, progress))
        if p >= 0.999 { return CATransform3DIdentity }
        let scale: CGFloat
        let dy: CGFloat
        switch style {
        case .pop:
            scale = 0.94 + 0.06 * p
            dy = -12.0 * (1.0 - p)
        case .pinch:
            // Pinching fingers inward pulls the panel in (1.06 -> 1.0);
            // spreading fingers outward gently expands it away (1.0 -> 1.06).
            scale = 1.06 - 0.06 * p
            dy = 0
        }
        let cx = bounds.midX
        let cy = bounds.midY
        var t = CATransform3DMakeTranslation(cx, cy + dy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    func applyChrome(to layer: CALayer?, lightweight: Bool, opaque: Bool, dark: Bool) {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.cornerRadius = 27
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.borderWidth = 1
        layer.isDoubleSided = false
        if opaque || lightweight {
            layer.borderColor = NSColor.labelColor.withAlphaComponent(dark ? 0.20 : 0.13).cgColor
        } else {
            layer.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        }
        CATransaction.commit()
    }

    func cancelPending() {
        generation &+= 1
        lastPlaced = nil
    }

    func place(_ panel: NSPanel, layer: CALayer?, at value: Double, style: Style = .pinch) {
        let p = CGFloat(min(1, max(0, value)))
        if let lastPlaced, lastPlaced.style == style, p > 0, p < 1, abs(p - lastPlaced.progress) < 0.0025 {
            return
        }
        generation &+= 1
        lastPlaced = (p, style)
        // Smooth ease-out curve for interactive finger tracking so content becomes crisp quickly.
        let visualOpacity = Float(p <= 0 ? 0 : min(1, pow(p, 0.76)))
        if let layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "ld.motion")
            layer.transform = reduce ? CATransform3DIdentity : transform(for: p, bounds: layer.bounds, style: style)
            layer.opacity = visualOpacity
            CATransaction.commit()
        }
        if panel.alphaValue != 1 { panel.alphaValue = 1 }
    }

    func settle(
        _ panel: NSPanel,
        layer: CALayer?,
        visible: Bool,
        style: Style = .pop,
        completion: (@MainActor () -> Void)? = nil
    ) {
        generation &+= 1
        lastPlaced = nil
        let token = generation
        if panel.alphaValue != 1 { panel.alphaValue = 1 }

        guard let layer else {
            completion?()
            return
        }

        let targetOpacity: Float = visible ? 1 : 0
        let targetTransform = (visible || reduce)
            ? CATransform3DIdentity
            : transform(for: 0, bounds: layer.bounds, style: style)

        if reduce {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "ld.motion")
            layer.transform = targetTransform
            layer.opacity = targetOpacity
            CATransaction.commit()
            completion?()
            return
        }

        let presentation = layer.presentation() ?? layer
        let fromTransform = presentation.transform
        let fromOpacity = presentation.opacity

        // Clear any prior animation outside the completion transaction first.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "ld.motion")
        CATransaction.commit()

        let group = CAAnimationGroup()
        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = fromOpacity
        opacityAnim.toValue = targetOpacity

        if visible {
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: fromTransform)
            spring.toValue = NSValue(caTransform3D: targetTransform)
            spring.mass = 1.0
            spring.stiffness = 430
            spring.damping = 31
            spring.initialVelocity = 0
            let totalDuration = min(0.24, max(0.18, spring.settlingDuration))
            spring.duration = totalDuration

            opacityAnim.duration = min(0.135, totalDuration * 0.62)
            opacityAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            opacityAnim.fillMode = .forwards
            opacityAnim.isRemovedOnCompletion = false

            group.duration = totalDuration
            group.animations = [spring, opacityAnim]
        } else {
            let duration = closeTime
            let timing = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            let move = CABasicAnimation(keyPath: "transform")
            move.fromValue = NSValue(caTransform3D: fromTransform)
            move.toValue = NSValue(caTransform3D: targetTransform)
            move.duration = duration
            move.timingFunction = timing

            opacityAnim.duration = duration
            opacityAnim.timingFunction = timing

            group.duration = duration
            group.animations = [move, opacityAnim]
        }

        CATransaction.begin()
        if let completion {
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    completion()
                }
            }
        }
        CATransaction.setDisableActions(true)
        layer.transform = targetTransform
        layer.opacity = targetOpacity
        layer.add(group, forKey: "ld.motion")
        CATransaction.commit()
    }
}

struct LightweightCircleButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .background(
                Circle().fill(Color.primary.opacity(
                    scheme == .dark ? (pressed ? 0.22 : 0.11) : (pressed ? 0.16 : 0.065)
                ))
            )
            .overlay(
                Circle().strokeBorder(Color.primary.opacity(scheme == .dark ? 0.18 : 0.11), lineWidth: 1)
            )
            .contentShape(Circle())
            .scaleEffect(pressed && !reduceMotion ? 0.92 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: pressed)
    }
}
