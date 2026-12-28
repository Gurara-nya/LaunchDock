import Foundation

@main enum PinchChecks {
    static func main() {
        func check(_ flag: Bool, _ label: String) {
            guard flag else { print("FAIL", label); exit(1) }
            print("PASS", label)
        }
        func sequence(_ radii: [Double], _ x: Double = 0) -> [PinchTracker.Action] {
            var tracker = PinchTracker()
            return (radii + [0]).enumerated().compactMap { i, r in
                tracker.frame(radius: r, x: 0.5 + Double(i) * x, y: 0.5, time: Double(i) * 0.015)
            }
        }

        // 1. Original trackpad PinchTracker checks
        let inward = sequence([0.24, 0.238, 0.215, 0.190, 0.167, 0.135, 0.11])
        check(sequence([0.20, 0.198, 0.188, 0.18]).last == .ended(open: true, commit: true), "short ten percent pinch opens")
        check(sequence([0.18, 0.184, 0.19, 0.2]).last == .ended(open: false, commit: true), "short spread closes")
        check(sequence([0.21, 0.208, 0.199, 0.19, 0.195]).last == .ended(open: true, commit: true), "ignore small release rebound")
        check(sequence([0.19, 0.189, 0.18, 0.19]).last == .ended(open: true, commit: false), "small deliberate reversal cancels")
        check(sequence([0.21, 0.209, 0.2, 0.19], 0.022).allSatisfy { if case .ended(_, true) = $0 { return false }; return true }, "moving-space swipe resists accidental activation")
        check(inward.last == .ended(open: true, commit: true), "four-finger contraction opens")
        check(inward.contains { if case .progress(true, let p) = $0 { return p > 0 && p < 1 }; return false }, "continuous progress")
        check(sequence([0.14, 0.144, 0.17, 0.20, 0.215]).last == .ended(open: false, commit: true), "spread closes")
        check(sequence([0.21, 0.207, 0.205, 0.196, 0.196], 0.08).isEmpty, "parallel swipe ignored")
        check(sequence([0.20, 0.20, 0.199, 0.196, 0.194]).isEmpty, "resting fingers ignored")
        check(sequence([0.20, 0.19, 0.165, 0.16, 0.18, 0.20]).last == .ended(open: true, commit: false), "reversal cancels")
        check(sequence([0.14, 0.18, 0.23, 0.22, 0.15]).last == .ended(open: false, commit: false), "cancelled spread stays open")
        check(sequence([0.24, 0.23, 0.226, 0.205, 0.16, 0.139], 0.077).isEmpty, "space swipe with changing radius ignored")

        // 2. HID Touchscreen descriptor & report decoder checks (NT36536 parallel 8-finger layout)
        func buildParallelDescriptor(slots: Int = 8) -> [UInt8] {
            var d: [UInt8] = [
                0x05, 0x0D, // Usage Page (Digitizer)
                0x09, 0x04, // Usage (Touch Screen)
                0xA1, 0x01, // Collection (Application)
                0x85, 0x01, //   Report ID (1)
            ]
            for _ in 0..<slots {
                d += [
                    0x05, 0x0D,             // Usage Page (Digitizer)
                    0x09, 0x22,             // Usage (Finger)
                    0xA1, 0x02,             // Collection (Logical)
                    0x65, 0x00, 0x55, 0x00, //   Unit(None), UnitExp(0)
                    0x35, 0x00, 0x45, 0x00, //   PhysMin(0), PhysMax(0)
                    0x09, 0x42,             //   Tip Switch
                    0x09, 0x32,             //   In Range
                    0x09, 0x47,             //   Confidence
                    0x09, 0x34,             //   Untouch
                    0x15, 0x00, 0x25, 0x01, //   LogMin(0), LogMax(1)
                    0x75, 0x01, 0x95, 0x04, //   ReportSize(1), ReportCount(4)
                    0x81, 0x02,             //   Input(Data,Var,Abs)
                    0x95, 0x04, 0x81, 0x03, //   4-bit padding
                    0x09, 0x51,             //   Contact ID
                    0x26, 0xFF, 0x00,       //   LogMax(255)
                    0x75, 0x08, 0x95, 0x01, //   8-bit x 1
                    0x81, 0x02,             //   Input
                    0x05, 0x01,             //   Usage Page (Generic Desktop)
                    0x26, 0xFF, 0x7F,       //   LogMax(32767)
                    0x65, 0x11, 0x55, 0x0E, //   Unit(cm), UnitExp(-2) -> 0.1 mm
                    0x75, 0x10, 0x95, 0x01, //   16-bit x 1
                    0x46, 0xB4, 0x0A,       //   PhysMax(2740 -> 274.0 mm)
                    0x09, 0x30, 0x81, 0x02, //   X
                    0x46, 0x8A, 0x07,       //   PhysMax(1930 -> 193.0 mm)
                    0x09, 0x31, 0x81, 0x02, //   Y
                    0xC0,                   // End Collection (Finger)
                ]
            }
            d.append(0xC0) // End Collection (Application)
            return d
        }

        func makeParallelReport(_ fingers: [(id: UInt8, tip: Bool, conf: Bool, nx: Double, ny: Double)]) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: 49)
            buf[0] = 1 // Report ID
            for (idx, f) in fingers.prefix(8).enumerated() {
                let off = 1 + idx * 6
                let flags: UInt8 = (f.tip ? 0x01 : 0) | (f.tip ? 0x02 : 0) | (f.conf ? 0x04 : 0)
                let rx = UInt16(max(0, min(32767, Int((f.nx * 32767.0).rounded()))))
                let ry = UInt16(max(0, min(32767, Int((f.ny * 32767.0).rounded()))))
                buf[off] = flags
                buf[off + 1] = f.id
                buf[off + 2] = UInt8(rx & 0xFF)
                buf[off + 3] = UInt8((rx >> 8) & 0xFF)
                buf[off + 4] = UInt8(ry & 0xFF)
                buf[off + 5] = UInt8((ry >> 8) & 0xFF)
            }
            return buf
        }

        let parallelDesc = buildParallelDescriptor(slots: 8)
        guard let dec = parallelDesc.withUnsafeBufferPointer({ LDTouchDecoderCreate($0.baseAddress!, $0.count) }) else {
            check(false, "parse NT36536 parallel HID descriptor")
            return
        }
        defer { LDTouchDecoderDestroy(dec) }

        func feed(_ decoder: UnsafeMutableRawPointer, _ repID: UInt32, _ bytes: [UInt8]) -> LDTouchDecodeResult {
            bytes.withUnsafeBufferPointer { LDTouchDecoderFeed(decoder, repID, $0.baseAddress!, $0.count) }
        }

        // Verify physical dimensions & 4->5->4 continuous pinch without radius jump!
        let f4Open = makeParallelReport([
            (1, true, true, 0.35, 0.35),
            (2, true, true, 0.65, 0.35),
            (3, true, true, 0.35, 0.65),
            (4, true, true, 0.65, 0.65),
        ])
        let r0 = feed(dec, 1, f4Open)
        check(r0.valid && r0.slotCount == 8 && r0.reportID == 1, "parse 8-slot HID descriptor metadata")
        check(abs(r0.widthMM - 274.0) < 0.2 && abs(r0.heightMM - 193.0) < 0.2, "decode physical screen dimensions in mm")
        check(r0.emitted && r0.activeCount == 4 && r0.radius > 0.2 && r0.radius < 0.5, "normalize 4-finger touchscreen cluster to trackpad scale")

        // 5th finger lands far off to the side while 4 fingers slightly contract -> virtual radius must NOT jump upward!
        let f5Mid = makeParallelReport([
            (1, true, true, 0.37, 0.37),
            (2, true, true, 0.63, 0.37),
            (3, true, true, 0.37, 0.63),
            (4, true, true, 0.63, 0.63),
            (5, true, true, 0.88, 0.88),
        ])
        let r1 = feed(dec, 1, f5Mid)
        check(r1.emitted && r1.activeCount == 5 && r1.radius < r0.radius, "4->5 finger transition bridges smoothly without upward spike")

        // Continue pinching with all 5 fingers inward, plus a low-confidence palm (must be rejected!)
        let f5Contract = makeParallelReport([
            (1, true, true, 0.42, 0.42),
            (2, true, true, 0.58, 0.42),
            (3, true, true, 0.42, 0.58),
            (4, true, true, 0.58, 0.58),
            (5, true, true, 0.72, 0.72),
            (6, true, false, 0.10, 0.90), // palm (confidence = 0)
        ])
        let r2 = feed(dec, 1, f5Contract)
        check(r2.emitted && r2.activeCount == 5 && r2.radius < r1.radius, "palm rejected via Confidence while 5-finger pinch continues")

        // Lift 5th finger first (5->4 transition) -> remains smooth and finishes on lift!
        let f4End = makeParallelReport([
            (1, true, true, 0.44, 0.44),
            (2, true, true, 0.56, 0.44),
            (3, true, true, 0.44, 0.56),
            (4, true, true, 0.56, 0.56),
        ])
        let r3 = feed(dec, 1, f4End)
        let rRelease = feed(dec, 1, makeParallelReport([]))
        check(r3.emitted && r3.activeCount == 4 && r3.radius <= r2.radius, "5->4 finger lift stays monotonic")
        check(rRelease.emitted && rRelease.radius == 0, "lift below 4 fingers emits gesture end")

        var touchTracker = PinchTracker()
        var actions: [PinchTracker.Action] = []
        for (idx, r) in [r0, r1, r2, r3, rRelease].enumerated() {
            if let a = touchTracker.frame(radius: r.radius, x: r.x, y: r.y, time: Double(idx) * 0.016) {
                actions.append(a)
            }
        }
        check(actions.last == .ended(open: true, commit: true), "4->5->4 touchscreen pinch commits open")

        // 3. Five-finger outward spread closes LaunchDock
        var spreadTracker = PinchTracker()
        let spreadSteps: [Double] = [0.06, 0.08, 0.11, 0.15, 0.19]
        var spreadActions: [PinchTracker.Action] = []
        for (i, d) in spreadSteps.enumerated() {
            let rep = makeParallelReport([
                (10, true, true, 0.5 - d, 0.5 - d),
                (11, true, true, 0.5 + d, 0.5 - d),
                (12, true, true, 0.5 - d, 0.5 + d),
                (13, true, true, 0.5 + d, 0.5 + d),
                (14, true, true, 0.5, 0.5 - d * 1.1),
            ])
            let res = feed(dec, 1, rep)
            if let a = spreadTracker.frame(radius: res.radius, x: res.x, y: res.y, time: 1.0 + Double(i) * 0.016) {
                spreadActions.append(a)
            }
        }
        let endSpread = feed(dec, 1, makeParallelReport([]))
        if let a = spreadTracker.frame(radius: endSpread.radius, x: endSpread.x, y: endSpread.y, time: 1.2) {
            spreadActions.append(a)
        }
        check(spreadActions.last == .ended(open: false, commit: true), "five-finger touchscreen spread commits close")

        // 4. Hybrid multi-report touchscreen descriptor (2 slots/report + ContactCount = 5 across 3 reports)
        var hybridDesc: [UInt8] = [
            0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01, 0x85, 0x02,
        ]
        for _ in 0..<2 {
            hybridDesc += [
                0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02,
                0x09, 0x42, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02,
                0x75, 0x07, 0x95, 0x01, 0x81, 0x03,
                0x09, 0x51, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02,
                0x05, 0x01, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x01,
                0x09, 0x30, 0x81, 0x02,
                0x09, 0x31, 0x81, 0x02,
                0xC0,
            ]
        }
        // Top-level Contact Count (0x0D:0x54)
        hybridDesc += [0x05, 0x0D, 0x09, 0x54, 0x15, 0x00, 0x25, 0x10, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02, 0xC0]

        guard let hdec = hybridDesc.withUnsafeBufferPointer({ LDTouchDecoderCreate($0.baseAddress!, $0.count) }) else {
            check(false, "parse hybrid HID descriptor")
            return
        }
        defer { LDTouchDecoderDestroy(hdec) }

        func makeHybridPacket(count: UInt8, _ pair: [(UInt8, Double, Double)]) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: 14)
            buf[0] = 2
            for (idx, p) in pair.prefix(2).enumerated() {
                let off = 1 + idx * 6
                buf[off] = 1
                buf[off + 1] = p.0
                let rx = UInt16(p.1 * 32767.0)
                let ry = UInt16(p.2 * 32767.0)
                buf[off + 2] = UInt8(rx & 0xFF); buf[off + 3] = UInt8(rx >> 8)
                buf[off + 4] = UInt8(ry & 0xFF); buf[off + 5] = UInt8(ry >> 8)
            }
            buf[13] = count
            return buf
        }
        let hp1 = feed(hdec, 2, makeHybridPacket(count: 5, [(1, 0.3, 0.3), (2, 0.7, 0.3)]))
        let hp2 = feed(hdec, 2, makeHybridPacket(count: 0, [(3, 0.3, 0.7), (4, 0.7, 0.7)]))
        let hp3 = feed(hdec, 2, makeHybridPacket(count: 0, [(5, 0.5, 0.5)]))
        check(!hp1.emitted && !hp2.emitted && hp3.emitted && hp3.activeCount == 5 && hp3.radius > 0.1, "hybrid multi-report frames assemble all 5 contacts")

        // 5. Direct-touch drag / swipe classifier checks
        check(TouchDragClassifier.classify(dx: 4, dy: 5) == .pending, "small touch jitter stays tap")
        check(TouchDragClassifier.classify(dx: 4, dy: 24) == .verticalScroll, "vertical finger drag scrolls list")
        check(TouchDragClassifier.classify(dx: -32, dy: 6) == .horizontalSwipe, "horizontal finger drag swipes view")
        check(TouchDragClassifier.shouldCommitSwipe(dx: -60, velocityX: -50), "long horizontal swipe commits")
        check(TouchDragClassifier.shouldCommitSwipe(dx: 38, velocityX: 340), "short fast horizontal flick commits")
        check(!TouchDragClassifier.shouldCommitSwipe(dx: 25, velocityX: 100), "short slow drag cancels swipe")
        let rbSmall = TouchDragClassifier.rubberBand(20)
        let rbLarge = TouchDragClassifier.rubberBand(400)
        check(rbSmall > 0 && rbSmall < 20 && rbLarge > rbSmall && rbLarge < 68, "rubber-band overscroll damps smoothly within limit")
        check(abs(TouchDragClassifier.rubberBand(-80) + TouchDragClassifier.rubberBand(80)) < 1e-6, "rubber-band overscroll is symmetric")
    }
}
