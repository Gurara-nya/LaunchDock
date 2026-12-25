import Foundation
@main enum HardwareCheck {
    static func main() {
        for _ in 0..<2 {
            guard LDStartPinch({ _,_,_ in }) else {print("No built-in touch stream");exit(1)}
            Thread.sleep(forTimeInterval:0.15)
            LDStopPinch()
        }
        print("PASS built-in trackpad registration and stop/restart")
    }
}
