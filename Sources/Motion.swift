import AppKit
import SwiftUI

@MainActor final class PanelMotion: ObservableObject {
    @Published var progress: CGFloat = 1
    var reduce: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var closeTime: TimeInterval { reduce ? 0 : 0.145 }
    func place(_ panel:NSPanel, at value:Double) {
        let p = CGFloat(min(1,max(0,value)))
        progress = reduce ? 1 : p
        panel.alphaValue = p
    }

    func settle(_ panel:NSPanel, visible:Bool) {
        let goal: CGFloat=visible ? 1 : 0
        guard !reduce else {place(panel,at:goal);return}
        let duration = visible ? 0.19 : closeTime
        withAnimation(visible ? .spring(duration:0.235,bounce:0.12) : .easeIn(duration:duration)) {
            progress=goal
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration=duration
            context.timingFunction=CAMediaTimingFunction(name:visible ? .easeOut : .easeIn)
            panel.animator().alphaValue=goal
        }
    }
}

/// Hide and show by transforming the panel's content rather than continuously
/// relaying out every grid cell and the behind-window material.
struct AnimatedPanel:View {
    @ObservedObject var motion:PanelMotion
    let model:Launcher
    var body:some View {
        LauncherPanel(model:model)
            .scaleEffect(0.89+0.11*motion.progress)
            .offset(y:10*(1-motion.progress))
    }
}

struct TilePress:ButtonStyle {
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    func makeBody(configuration:Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.91 : 1)
            .opacity(configuration.isPressed ? 0.81 : 1)
            .animation(reduceMotion ? nil : .spring(duration:0.17,bounce:0.12),value:configuration.isPressed)
    }
}
