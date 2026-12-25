import Foundation

@main enum PinchChecks {
    static func main() {
        func check(_ flag:Bool,_ label:String) {
            guard flag else {print("FAIL",label);exit(1)}
            print("PASS",label)
        }
        func sequence(_ radii:[Double],_ x:Double=0)->[PinchTracker.Action] {
            var tracker=PinchTracker()
            return (radii+[0]).enumerated().compactMap { i,r in
                tracker.frame(radius:r,x:0.5+Double(i)*x,y:0.5,time:Double(i)*0.015)
            }
        }
        let inward=sequence([0.24,0.238,0.215,0.190,0.167,0.135,0.11])
        check(sequence([0.20,0.198,0.188,0.18]).last == .ended(open:true,commit:true),"short ten percent pinch opens")
        check(sequence([0.18,0.184,0.19,0.2]).last == .ended(open:false,commit:true),"short spread closes")
        check(sequence([0.21,0.208,0.199,0.19,0.195]).last == .ended(open:true,commit:true),"ignore small release rebound")
        check(sequence([0.19,0.189,0.18,0.19]).last == .ended(open:true,commit:false),"small deliberate reversal cancels")
        check(sequence([0.21,0.209,0.2,0.19],0.022).allSatisfy {if case .ended(_,true)=$0 {return false};return true},"moving-space swipe resists accidental activation")
        check(inward.last == .ended(open:true,commit:true),"four-finger contraction opens")
        check(inward.contains { if case .progress(true,let p)=$0 {return p>0 && p<1};return false },"continuous progress")
        check(sequence([0.14,0.144,0.17,0.20,0.215]).last == .ended(open:false,commit:true),"spread closes")
        check(sequence([0.21,0.207,0.205,0.196,0.196],0.08).isEmpty,"parallel swipe ignored")
        check(sequence([0.20,0.20,0.199,0.196,0.194]).isEmpty,"resting fingers ignored")
        check(sequence([0.20,0.19,0.165,0.16,0.18,0.20]).last == .ended(open:true,commit:false),"reversal cancels")
        check(sequence([0.14,0.18,0.23,0.22,0.15]).last == .ended(open:false,commit:false),"cancelled spread stays open")
        check(sequence([0.24,0.23,0.226,0.205,0.16,0.139],0.077).isEmpty,"space swipe with changing radius ignored")
    }
}
