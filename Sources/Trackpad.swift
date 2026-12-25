import AppKit

/// Only the centroid and spread of a four-touch frame leave the native callback.
@MainActor final class TrackpadController {
    private var tracker=PinchTracker()
    private var generation=0
    private var active=false
    private var release:Task<Void,Never>?
    private weak var window:WindowHost?

    func start(host:WindowHost)->Bool {
        window=host
        let token=generation
        active=LDStartPinch { [weak self] radius,x,y in
            let time=ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self, generation==token, active else {return}
                release?.cancel()
                if radius<=0 {
                    // Bridge an isolated missing contact instead of resetting
                    // the gesture each time the thumb rolls across the pad.
                    release=Task { [weak self] in
                        try? await Task.sleep(for:.milliseconds(58))
                        guard let self,!Task.isCancelled,generation==token,active else {return}
                        deliver(radius:0,x:0,y:0,time:time)
                    }
                } else {
                    release=nil
                    deliver(radius:radius,x:x,y:y,time:time)
                }
            }
        }
        return active
    }
    private func deliver(radius:Double,x:Double,y:Double,time:Double) {
        tracker.sensitivity=window?.model.pinchSensitivity ?? .sensitive
        if let action=tracker.frame(radius:radius,x:x,y:y,time:time) {window?.trackPinch(action)}
    }

    func stop() {
        generation+=1
        release?.cancel()
        release=nil
        if active { LDStopPinch() }
        active=false
        tracker=PinchTracker()
        window?.trackPinch(.ended(open:true,commit:false))
        window?.trackPinch(.ended(open:false,commit:false))
        window=nil
    }
}
