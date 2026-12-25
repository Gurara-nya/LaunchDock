import Foundation

// Only geometry is retained for the duration of the current four-finger gesture.
struct PinchTracker {
    enum Action:Equatable {
        case progress(open:Bool,fraction:Double)
        case ended(open:Bool,commit:Bool)
    }
    enum Sensitivity:Int,CaseIterable {
        case normal=1, sensitive, verySensitive
        var title:String {
            switch self {case .normal:return "标准";case .sensitive:return "灵敏";case .verySensitive:return "更灵敏"}
        }
        var threshold:Double {
            switch self {case .normal:return 0.15;case .sensitive:return 0.085;case .verySensitive:return 0.06}
        }
    }
    var sensitivity:Sensitivity = .sensitive
    private var start:(radius:Double,x:Double,y:Double)?
    private var previousTime=0.0
    private var opening:Bool?
    private var rejected=false
    private var peak=0.0
    private var distance=0.0

    private mutating func finish()->Action? {
        defer {
            let level=sensitivity
            self=PinchTracker()
            sensitivity=level
        }
        guard let open=opening,let initial=start else {return nil}
        let threshold=max(0.009,initial.radius*sensitivity.threshold)
        // A finger can roll back slightly as it comes off the surface.
        let commit = !rejected && peak>=threshold && distance>=max(0.55*threshold,0.42*peak)
        return .ended(open:open,commit:commit)
    }
    mutating func frame(radius:Double,x:Double,y:Double,time:Double)->Action? {
        if radius<=0 || !radius.isFinite || !x.isFinite || !y.isFinite {return finish()}
        let firstAfterGap=start != nil && time-previousTime>0.45
        let previous=firstAfterGap ? finish() : nil
        previousTime=time
        if rejected {return nil}
        guard let first=start else {
            guard (0.035...0.60).contains(radius) else {rejected=true;return previous}
            start=(radius,x,y)
            return previous
        }
        let shift=hypot(x-first.x,y-first.y)
        let change=first.radius-radius
        if opening==nil {
            if shift>0.033 && shift>abs(change)*1.9 {
                rejected=true
                return nil
            }
            let noise=max(0.005,min(first.radius*0.034,first.radius*sensitivity.threshold*0.45))
            guard abs(change)>noise else {return nil}
            opening=change>0
        }
        guard let open=opening else {return nil}
        distance=open ? change : -change
        peak=max(peak,distance)
        if shift>0.07 && shift>peak*2.25 {
            rejected=true
            opening=nil
            return .ended(open:open,commit:false)
        }
        let span=max(0.009,first.radius*sensitivity.threshold)
        let fraction=max(0,min(1,(distance/span-0.22)/1.42))
        return .progress(open:open,fraction:fraction)
    }
}
