import XCTest
import CoreGraphics
import simd

final class DeskContactTests: XCTestCase {
    private let projection = DeskProjection(size: CGSize(width: 720, height: 1280),
                                            focal: CGPoint(x: 950, y: 950),
                                            principal: CGPoint(x: 360, y: 640))
    // Render a pinhole view of a tabletop and spherical fingertip.
    // Depth is the first ray intersection, independent of the detector.
    private struct Scene {
        let normal: SIMD3<Double>
        let height: Double
        let gravity: SIMD3<Double>

        init(angle: Double, height: Double = 145, roll: Double = 0, slope: Double = 0) {
            func down(_ degrees: Double) -> SIMD3<Double> {
                let tilt = degrees * .pi / 180
                let bank = roll * .pi / 180
                return SIMD3(sin(tilt) * sin(bank), sin(tilt) * cos(bank), cos(tilt))
            }
            normal = down(angle + slope)
            gravity = down(angle) * SIMD3(-1, -1, 1)
            self.height = height
        }

        func depth(_ p: CGPoint, center: SIMD3<Double>? = nil, radius: Double = 7) -> Double? {
            let ray = SIMD3((p.x * 720 - 360) / 950, (p.y * 1280 - 640) / 950, 1)
            if let center {
                let a = simd_length_squared(ray)
                let b = simd_dot(ray, center)
                let discriminant = b*b - a * (simd_length_squared(center) - radius*radius)
                if discriminant >= 0 { return (b - sqrt(discriminant)) / a }
            }
            let slope = simd_dot(normal, ray)
            guard slope > 0 else { return nil }
            let z = height / slope
            return (90...1000).contains(z) ? z : nil
        }
    }

    private func map(_ scene: Scene) throws -> DeskMap {
        let hand = CGRect(x: 0.4, y: 0.3, width: 0.2, height: 0.6)
        return try XCTUnwrap(DeskMap(projection: projection, gravity: scene.gravity, excluding: hand) { point in
            XCTAssertFalse(hand.contains(point))
            if point.x < 0.12 { return 650 } // Background
            if point.x > 0.91 { return nil } // Depth holes
            return scene.depth(point).map { $0 + sin(point.x * 74) * 1.5 }
        })
    }

    private func reading(_ scene: Scene, gap: Double, x: Double = 0.5, y: Double = 0.78,
                         radius: Double = 7) -> DeskReading {
        let tip = CGPoint(x: x, y: y)
        let ray = SIMD3((x * 720 - 360) / 950, (y * 1280 - 640) / 950, 1)
        let z = (scene.height - radius - gap) / simd_dot(scene.normal, ray)
        let center = ray * z
        let pad = [-1.0, 0, 1].map { CGPoint(x: x, y: y + $0 * 950 / (z * 1280)) }
        var reading = DeskReading(point: tip)
        reading.measure(pad: pad, projection: projection, gravity: scene.gravity) { p in
            scene.depth(p, center: center, radius: radius)
        }
        return reading
    }

    func testWideCameraCoverageAndOrientation() {
        let normal = DeskOrientation.portrait.coverage(degrees: 65, aspect: 16/9, zoom: 1)
        let wide = DeskOrientation.portrait.coverage(degrees: 78, aspect: 4/3, zoom: 1)
        let zoomed = DeskOrientation.portrait.coverage(degrees: 78, aspect: 4/3, zoom: 1.5)
        let landscape = DeskOrientation.landscapeLeft.coverage(degrees: 78, aspect: 4/3, zoom: 1)
        XCTAssertGreaterThan(wide.vertical, normal.vertical)
        XCTAssertGreaterThan(normal.vertical, zoomed.vertical)
        XCTAssertEqual(landscape.vertical, wide.horizontal)
        XCTAssertEqual(landscape.horizontal, wide.vertical)
        let upright = SIMD3<Double>(0,-1,0)
        XCTAssertEqual(DeskOrientation.landscapeRight.orientedGravity(SIMD3(-1,0,0)), upright)
        XCTAssertEqual(DeskOrientation.landscapeLeft.orientedGravity(SIMD3(1,0,0)), upright)
        XCTAssertEqual(DeskOrientation.upsideDown.orientedGravity(SIMD3(0,1,0)), upright)
    }

    func testAutomaticTouchAndHoverAtDifferentAngles() throws {
        for angle in [0.0, 30, 45, 60, 75, 90, 102] {
            let scene = Scene(angle: angle)
            let desk = try map(scene)
            XCTAssertEqual(desk.height, -scene.height, accuracy: 2, "tilt \(angle)")
            var tracker = DeskTracker()
            var time = 0.0
            for gap in [0.0, 16, 0, 16] {
                for _ in 0..<5 {
                    time += 0.04
                    let tip = reading(scene, gap: gap, y: 0.86)
                    XCTAssertEqual(try XCTUnwrap(tip.gap(above: desk)), gap, accuracy: 2.5, "tilt \(angle)")
                    tracker.process(map: desk, readings: [tip, DeskReading()], gravity: scene.gravity, time: time)
                }
                XCTAssertEqual(tracker.fingers[0].state, gap == 0 ? .touching : .hover)
                XCTAssertEqual(tracker.fingers[1].state, .unknown)
            }
            XCTAssertEqual(tracker.fingers[0].count, 1)
        }
    }

    func testSlightlySlopingDeskAndCameraRoll() throws {
        let scene = Scene(angle: 75, roll: 10, slope: 3)
        let desk = try map(scene)
        XCTAssertLessThan(simd_distance(desk.normal, scene.normal), 0.02)
        for x in [0.2, 0.4, 0.6, 0.8] {
            let tip = reading(scene, gap: 0, x: x)
            XCTAssertLessThan(try XCTUnwrap(tip.gap(above: desk)), 3)
        }
    }

    func testAutomaticPadWidthCompensation() throws {
        let scene = Scene(angle: 35, height: 310)
        let desk = try map(scene)
        for radius in [5.5, 7.0, 9.0] {
            for gap in [0.0, 12.0] {
                let tip = reading(scene, gap: gap, radius: radius)
                XCTAssertEqual(try XCTUnwrap(tip.gap(above: desk)), gap, accuracy: 2.5)
            }
        }
    }

    func testSweepAngleDuringSessionDoesNotResetCounts() throws {
        var tracker = DeskTracker()
        var time = 0.0
        func feed(_ angle: Double, _ height: Double, _ gap: Double, frames: Int) throws {
            let scene = Scene(angle: angle, height: height)
            let desk = try map(scene)
            let tip = reading(scene, gap: gap)
            for _ in 0..<frames {
                time += 0.04
                tracker.process(map: desk, readings: [tip,tip], gravity: scene.gravity, time: time)
            }
        }
        try feed(65, 145, 15, frames: 4)
        try feed(65, 145, 0, frames: 4)
        for angle in 66...94 {
            try feed(Double(angle), 145, 0, frames: 1)
            XCTAssertEqual(tracker.fingers[0].state, .touching)
        }
        try feed(94, 145, 15, frames: 4)
        try feed(40, 220, 0, frames: 5)
        XCTAssertEqual(tracker.fingers.map(\.state), [.touching, .touching])
        XCTAssertEqual(tracker.fingers.map(\.count), [1,1])
        try feed(40, 220, 15, frames: 3)
        try feed(40, 220, 0, frames: 3)
        XCTAssertEqual(tracker.fingers.map(\.count), [2,2])
        tracker.resetCounts()
        XCTAssertEqual(tracker.fingers.map(\.count), [0,0])
    }

    func testLowLandscapeLensAndNarrowDeskPatch() throws {
        let scene = Scene(angle: 90, height: 36)
        let desk = try map(scene)
        XCTAssertEqual(desk.height, -36, accuracy: 1.5)
        XCTAssertLessThan(try XCTUnwrap(reading(scene, gap: 0, y: 0.56).gap(above: desk)), 3)
        XCTAssertGreaterThan(try XCTUnwrap(reading(scene, gap: 14, y: 0.56).gap(above: desk)), 7)
    }

    func testWallHolesAndInvalidMotionDoNotProduceADesk() {
        let gravity = SIMD3<Double>(0,-1,0)
        for z in [480.0, .nan, .infinity, -1] {
            XCTAssertNil(DeskMap(projection: projection, gravity: gravity, excluding: .null) { _ in z })
        }
        XCTAssertNil(DeskMap(projection: projection, gravity: .zero, excluding: .null) { _ in 250 })
        XCTAssertNil(DeskMap(projection: projection, gravity: gravity, excluding: .null) { _ in nil })
        XCTAssertNil(DeskMap(projection: projection, gravity: gravity, excluding: .null) { p in
            p.y > 0.92 ? Scene(angle: 90).depth(p) : nil
        })
    }

    func testDeskBehindLargerInvalidHeightBand() throws {
        let scene = Scene(angle: 90)
        let desk = try XCTUnwrap(DeskMap(projection: projection, gravity: scene.gravity, excluding: .null) { p in
            // A wall contributes 38 points to the busiest height band.
            if (0.56...0.61).contains(p.y) { return 200 }
            if (0.76...0.88).contains(p.y), (0.11...0.41).contains(p.x) { return scene.depth(p) }
            return nil
        })
        XCTAssertEqual(desk.height, -145, accuracy: 0.1)
        XCTAssertTrue(desk.points.allSatisfy { $0.y > 0.76 })
    }

    func testSecondGridFindsNarrowDeskAtStartup() throws {
        let scene = Scene(angle: 90)
        // Only two rows of the first grid land in the visible patch.
        let desk = try XCTUnwrap(DeskMap(projection: projection, gravity: scene.gravity, excluding: .null) { p in
            guard (0.225...0.5).contains(p.x), (0.727...0.817).contains(p.y) else { return nil }
            return scene.depth(p)
        })
        XCTAssertEqual(desk.height, -145, accuracy: 0.1)
        XCTAssertFalse(desk.isPartial)
    }

    func testPartialDeskMustMatchLiveDepthAndCannotStartTracking() throws {
        let scene = Scene(angle: 90)
        let full = try map(scene)
        func smallPatch(_ prior: DeskMap?, shift: Double = 0) -> DeskMap? {
            let surface = Scene(angle: 90, height: scene.height + shift)
            return DeskMap(projection: projection, gravity: scene.gravity, excluding: .null, confirming: prior) { p in
                guard (0.12...0.32).contains(p.x), (0.78...0.835).contains(p.y) else { return nil }
                return surface.depth(p)
            }
        }
        XCTAssertNil(smallPatch(nil))
        XCTAssertNil(smallPatch(full, shift: 12))
        let partial = try XCTUnwrap(smallPatch(full))
        XCTAssertTrue(partial.isPartial)
        XCTAssertEqual(partial.height, full.height)
        XCTAssertEqual(partial.normal, full.normal)
        XCTAssertEqual(partial.points.count, 8)

        var tracker = DeskTracker()
        var time = 0.0
        func feed(_ source: DeskMap?, gap: Double, frames: Int) {
            for _ in 0..<frames {
                time += 0.04
                tracker.process(map: source, readings: [reading(scene, gap: gap), DeskReading()],
                                gravity: scene.gravity, time: time)
            }
        }
        feed(partial, gap: 0, frames: 4)
        XCTAssertNil(tracker.desk)
        feed(full, gap: 14, frames: 4)
        XCTAssertNotNil(tracker.reference(gravity: scene.gravity, time: time + 0.04))
        XCTAssertNil(tracker.reference(gravity: Scene(angle: 91).gravity, time: time + 0.04))
        feed(partial, gap: 0, frames: 8)
        XCTAssertEqual(tracker.fingers[0].count, 1)
        XCTAssertEqual(tracker.fingers[0].state, .touching)
        feed(partial, gap: 14, frames: 3)
        feed(nil, gap: 0, frames: 3)
        XCTAssertEqual(tracker.fingers[0].state, .hover)
        XCTAssertEqual(tracker.fingers[0].count, 1)
        feed(nil, gap: 0, frames: 4)
        XCTAssertNil(tracker.desk)
        XCTAssertNil(tracker.reference(gravity: scene.gravity, time: time + 0.04))
    }

    func testSmallDepthJitterIsDampedAndCompetingFitCannotExtendLock() throws {
        let scene = Scene(angle: 90)
        let surface = try map(scene)
        var tracker = DeskTracker()
        func feed(_ desk: DeskMap?, time: Double) {
            tracker.process(map: desk, readings: [], gravity: scene.gravity, time: time)
        }
        feed(surface, time: 0)
        feed(surface, time: 0.04)
        let noisy = try map(Scene(angle: 90, height: 147))
        feed(noisy, time: 0.08)
        let smoothed = try XCTUnwrap(tracker.desk)
        XCTAssertLessThan(abs(smoothed.height - surface.height), 1)
        XCTAssertGreaterThan(abs(smoothed.height - surface.height), 0.1)
        let competing = try map(Scene(angle: 90, height: 210))
        feed(competing, time: 0.24)
        XCTAssertNotNil(tracker.desk)
        feed(nil, time: 0.32)
        XCTAssertNil(tracker.desk)
        feed(competing, time: 0.36)
        XCTAssertEqual(tracker.desk?.height, competing.height)
    }

    func testSuppressedMiddleClearsImmediatelyAndRequiresNewHover() throws {
        let scene = Scene(angle: 70)
        let desk = try map(scene)
        var tracker = DeskTracker()
        let touch = reading(scene, gap: 0)
        var time = 0.0
        func feed(_ middle: DeskReading, frames: Int) {
            for _ in 0..<frames {
                time += 0.04
                tracker.process(map: desk, readings: [touch, middle], gravity: scene.gravity, time: time)
            }
        }
        let raised = reading(scene, gap: 14)
        feed(raised, frames: 4)
        feed(DeskReading(point: touch.point, suppressed: true), frames: 1)
        XCTAssertEqual(tracker.fingers.map(\.state), [.touching, .unknown])
        XCTAssertNil(tracker.fingers[1].point)
        XCTAssertNil(tracker.fingers[1].gap)
        feed(touch, frames: 3)
        XCTAssertEqual(tracker.fingers[1].count, 0)
        feed(raised, frames: 3)
        feed(touch, frames: 3)
        XCTAssertEqual(tracker.fingers.map(\.count), [0, 1])
    }

    func testDeskSpillAndMissingFingerDepthAreUnknown() throws {
        let scene = Scene(angle: 90)
        let desk = try map(scene)
        let tip = CGPoint(x: 0.5, y: 0.8)
        var spill = DeskReading(point: tip)
        spill.measure(pad: [tip, tip, tip], projection: projection, gravity: scene.gravity) { scene.depth($0) }
        XCTAssertNil(spill.gap(above: desk))
        var tracker = DeskTracker()
        for i in 0..<6 {
            tracker.process(map: desk, readings: [spill, DeskReading(point: tip)],
                            gravity: scene.gravity, time: Double(i) * 0.04)
        }
        XCTAssertEqual(tracker.fingers.map(\.state), [.unknown, .unknown])
        for finger in tracker.fingers {
            let marker = try XCTUnwrap(finger.point)
            XCTAssertEqual(marker.x, tip.x, accuracy: 0.00001)
            XCTAssertEqual(marker.y, tip.y, accuracy: 0.00001)
        }
        XCTAssertNil(tracker.fingers[0].gap)
    }

    func testHysteresisAndIndependentFingers() throws {
        let scene = Scene(angle: 90)
        let desk = try map(scene)
        var tracker = DeskTracker()
        var time = 0.0
        func feed(_ index: Double, _ middle: Double) {
            time += 0.04
            let fingers = [reading(scene, gap: index), reading(scene, gap: middle, x: 0.65)]
            tracker.process(map: desk, readings: fingers, gravity: scene.gravity, time: time)
        }
        for _ in 0..<4 { feed(12, 0) }
        for gap in [0.0, 12, 4.5, 5, 4, 5, 3.8] { feed(gap, gap) }
        XCTAssertEqual(tracker.fingers.map(\.state), [.hover, .touching])
        feed(0, 12)
        feed(0, 12)
        XCTAssertEqual(tracker.fingers.map(\.state), [.touching, .hover])
        feed(0, 0)
        feed(0, 0)
        XCTAssertEqual(tracker.fingers.map(\.count), [1,1])
    }

    func testShortLossDoesNotFlickerAndLongLossDoesNotInventHits() throws {
        let scene = Scene(angle: 90)
        let desk = try map(scene)
        var tracker = DeskTracker()
        var time = 0.0
        func feed(_ source: DeskMap?, _ finger: DeskReading, count: Int = 1) {
            for _ in 0..<count {
                time += 0.04
                tracker.process(map: source, readings: [finger, finger], gravity: scene.gravity, time: time)
            }
        }
        let raised = reading(scene, gap: 14)
        let touch = reading(scene, gap: 0)
        feed(nil, raised, count: 5)
        XCTAssertEqual(tracker.fingers[0].state, .unknown)
        feed(desk, raised, count: 4)
        feed(nil, DeskReading())
        XCTAssertEqual(tracker.fingers[0].state, .hover)
        XCTAssertNotNil(tracker.fingers[0].point)
        XCTAssertNotNil(tracker.desk)
        feed(desk, touch, count: 3)
        XCTAssertEqual(tracker.fingers[0].count, 0)
        feed(desk, raised, count: 3)
        feed(try map(Scene(angle: 90, height: 275)), touch)
        XCTAssertEqual(tracker.fingers[0].state, .hover)
        feed(nil, raised, count: 6)
        XCTAssertNil(tracker.desk)
        XCTAssertNil(tracker.fingers[0].gap)
        XCTAssertEqual(tracker.fingers[0].state, .unknown)
        feed(desk, touch, count: 4)
        feed(desk, raised, count: 3)
        time += 0.30
        feed(desk, touch, count: 4)
        XCTAssertEqual(tracker.fingers.map(\.count), [0,0])
    }
}
