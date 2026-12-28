import Foundation

@main enum HardwareCheck {
    static func main() {
        var seenMask: LDInputSourceMask = []
        for _ in 0..<2 {
            let mask = LDStartTouchGestures({ _, _, _, _ in }, nil)
            guard !mask.isEmpty else {
                print("No built-in trackpad or HID touchscreen stream")
                exit(1)
            }
            Thread.sleep(forTimeInterval: 0.15)
            let available = LDAvailableTouchSources()
            guard !available.isEmpty else {
                print("Touch source disappeared unexpectedly")
                exit(1)
            }
            seenMask = available
            LDStopPinch()
        }
        print("PASS touch hardware registration and stop/restart (trackpad=\(seenMask.contains(.trackpad)), touchscreen=\(seenMask.contains(.touchscreen)))")
    }
}
