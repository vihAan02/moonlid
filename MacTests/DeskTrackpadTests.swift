import XCTest
import CoreGraphics
import simd

/// Gesture coverage for the camera trackpad (`Shared/DeskTrackpad.swift`).
/// Touches are given directly in desk millimetres. Camera geometry is
/// covered in DeskContactTests.
final class DeskTrackpadTests: XCTestCase {
    private var time = 0.0

    private func touch(_ x: CGFloat, _ y: CGFloat) -> DeskTouch {
        DeskTouch(contact: .touching, position: CGPoint(x: x, y: y))
    }

    private func feed(_ recognizer: DeskTrackpadRecognizer, _ touches: [DeskTouch],
                      frames: Int = 1) -> [PointerCommand] {
        var out: [PointerCommand] = []
        for _ in 0..<frames {
            time += 1.0 / 30
            out += recognizer.update(touches, time: time)
        }
        return out
    }

    private func settle(_ recognizer: DeskTrackpadRecognizer) -> [PointerCommand] {
        feed(recognizer, [.lifted, .lifted], frames: 12)
    }

    private func motion(_ commands: [PointerCommand]) -> CGVector {
        commands.reduce(CGVector.zero) {
            guard case .moveRelative(let dx, let dy) = $1 else { return $0 }
            return CGVector(dx: $0.dx + CGFloat(dx), dy: $0.dy + CGFloat(dy))
        }
    }

    private func scrolled(_ commands: [PointerCommand]) -> CGVector {
        commands.reduce(CGVector.zero) {
            guard case .scroll(let dx, let dy) = $1 else { return $0 }
            return CGVector(dx: $0.dx + CGFloat(dx), dy: $0.dy + CGFloat(dy))
        }
    }

    private func presses(_ commands: [PointerCommand]) -> [PointerCommand] {
        commands.filter {
            switch $0 {
            case .mouseDown, .mouseUp: return true
            default: return false
            }
        }
    }

    func testOneFingerSlideMovesThePointer() {
        let recognizer = DeskTrackpadRecognizer()
        var out = feed(recognizer, [touch(0, 0), .lifted])
        for step in 1...30 {
            out += feed(recognizer, [touch(CGFloat(step), -CGFloat(step) / 2), .lifted])
        }
        out += settle(recognizer)
        let moved = motion(out)
        XCTAssertGreaterThan(moved.dx, 100)
        XCTAssertLessThan(moved.dy, -50)
        XCTAssertTrue(presses(out).isEmpty)
        XCTAssertEqual(scrolled(out), .zero)
    }

    func testTapAndDoubleTapClick() {
        let recognizer = DeskTrackpadRecognizer()
        var out = feed(recognizer, [touch(10, 10), .lifted], frames: 3)
        out += settle(recognizer)
        XCTAssertEqual(presses(out), [.mouseDown(button: .left, clickCount: 1),
                                      .mouseUp(button: .left, clickCount: 1)])
        XCTAssertEqual(motion(out), .zero)

        out = feed(recognizer, [touch(10, 10), .lifted], frames: 3)
        out += feed(recognizer, [.lifted, .lifted], frames: 2)
        out += feed(recognizer, [touch(11, 10), .lifted], frames: 3)
        out += settle(recognizer)
        XCTAssertEqual(presses(out).last, .mouseUp(button: .left, clickCount: 2))
    }

    func testTapThenHoldDrags() {
        let recognizer = DeskTrackpadRecognizer()
        var out = feed(recognizer, [touch(0, 0), .lifted], frames: 3)
        out += feed(recognizer, [.lifted, .lifted], frames: 2)
        out += feed(recognizer, [touch(0, 0), .lifted], frames: 6)
        XCTAssertEqual(presses(out), [.mouseDown(button: .left, clickCount: 1)])
        for step in 1...10 { out += feed(recognizer, [touch(CGFloat(step) * 2, 0), .lifted]) }
        // A second finger during a drag is ignored.
        out += feed(recognizer, [touch(20, 0), touch(40, 0)], frames: 3)
        out += settle(recognizer)
        XCTAssertGreaterThan(motion(out).dx, 0)
        // Releasing a held button carries no click count.
        XCTAssertEqual(presses(out).last, .mouseUp(button: .left, clickCount: 0))
        XCTAssertEqual(scrolled(out), .zero)
    }

    func testTwoFingerSlideScrollsInsteadOfMoving() {
        let recognizer = DeskTrackpadRecognizer()
        var out = feed(recognizer, [touch(0, 0), touch(20, 0)], frames: 2)
        for step in 1...10 {
            let y = CGFloat(step) * 2
            out += feed(recognizer, [touch(0, y), touch(20, y)])
        }
        out += feed(recognizer, [.lifted, .lifted])
        XCTAssertEqual(out.last, .scrollEnded(momentum: true))
        out += settle(recognizer)
        let scroll = scrolled(out)
        // The whole 20 mm counts, including the slop that started it.
        let expected = 20 * Double(DeskTrackpadRecognizer.pointsPerMillimetre) * DeskTrackpadRecognizer.motionGain
        XCTAssertEqual(Double(scroll.dy), expected, accuracy: 0.001)
        XCTAssertEqual(Double(scroll.dx), 0, accuracy: 0.001)
        XCTAssertEqual(motion(out), .zero)
        XCTAssertTrue(presses(out).isEmpty)
    }

    func testTwoFingerTapRightClicksEvenWhenStaggered() {
        let recognizer = DeskTrackpadRecognizer()
        var out = feed(recognizer, [touch(0, 0), .lifted], frames: 2)
        out += feed(recognizer, [touch(0, 0), touch(18, 1)], frames: 5)
        out += feed(recognizer, [.lifted, touch(18, 1)])
        out += feed(recognizer, [.lifted, .lifted])
        out += settle(recognizer)
        XCTAssertEqual(presses(out), [.mouseDown(button: .right, clickCount: 1),
                                      .mouseUp(button: .right, clickCount: 1)])
    }

    func testSlowTwoFingerRestDoesNotRightClick() {
        let recognizer = DeskTrackpadRecognizer()
        var out = feed(recognizer, [touch(0, 0), touch(18, 0)], frames: 20)
        out += settle(recognizer)
        XCTAssertTrue(presses(out).isEmpty)
    }

    func testLostTrackingCancelsWithoutClicking() {
        let recognizer = DeskTrackpadRecognizer()
        let lost = DeskTouch(contact: .lost, position: nil)
        var out = feed(recognizer, [touch(0, 0), .lifted], frames: 3)
        out += feed(recognizer, [lost, lost])
        out += settle(recognizer)
        XCTAssertTrue(presses(out).isEmpty)

        // A drag released by a reset never leaves the button down.
        out = feed(recognizer, [touch(0, 0), .lifted], frames: 3)
        out += feed(recognizer, [.lifted, .lifted], frames: 2)
        out += feed(recognizer, [touch(0, 0), .lifted], frames: 6)
        out += recognizer.reset()
        XCTAssertEqual(presses(out), [.mouseDown(button: .left, clickCount: 1),
                                      .mouseUp(button: .left, clickCount: 0)])
    }

    func testPreviewFollowsCommands() {
        var preview = DeskPointerPreview()
        preview.apply([.moveRelative(dx: 5000, dy: -40)], time: 1)
        XCTAssertEqual(preview.cursor, CGPoint(x: DeskPointerPreview.screen.width, y: 410))
        preview.apply([.mouseDown(button: .left, clickCount: 2), .mouseUp(button: .left, clickCount: 2)], time: 2)
        XCTAssertEqual(preview.lastAction, .click(count: 2))
        preview.apply([.mouseDown(button: .left, clickCount: 1), .moveRelative(dx: -10, dy: 0)], time: 3)
        XCTAssertEqual(preview.lastAction, .dragging)
        XCTAssertEqual(preview.pressed, .left)
        preview.apply([.mouseUp(button: .left, clickCount: 1)], time: 4)
        XCTAssertEqual(preview.lastAction, .dropped)
        XCTAssertNil(preview.pressed)
        preview.apply([.mouseDown(button: .right, clickCount: 1), .mouseUp(button: .right, clickCount: 1)], time: 5)
        XCTAssertEqual(preview.lastAction, .rightClick)
        preview.apply([.scroll(dx: 0, dy: 12)], time: 6)
        XCTAssertEqual(preview.scrolled, CGVector(dx: 0, dy: 12))
    }

    func testSurfaceAxesFollowTheUser() throws {
        // Phone upright, lens level: the desk is below the camera.
        let upright = try XCTUnwrap(DeskSurfaceAxes(normal: SIMD3(0, 1, 0)))
        XCTAssertEqual(upright.point(SIMD3(10, 0, 0)).x, -10, accuracy: 1e-9)
        XCTAssertEqual(upright.point(SIMD3(0, 0, 10)).y, 10, accuracy: 1e-9)
        // Looking straight down still gives an orthonormal pair.
        let down = try XCTUnwrap(DeskSurfaceAxes(normal: SIMD3(0, 0, 1)))
        XCTAssertEqual(simd_dot(down.right, down.forward), 0, accuracy: 1e-9)
        XCTAssertEqual(simd_length(down.right), 1, accuracy: 1e-9)
    }

    func testFilterSettlesAndFollowsFastMotion() {
        var filter = DeskPointFilter()
        var t = 0.0
        var last = CGPoint.zero
        for i in 0..<60 {
            t += 1.0 / 30
            let jitter = i.isMultiple(of: 2) ? 0.6 : -0.6
            last = filter.filter(CGPoint(x: 50 + jitter, y: 20), time: t)
        }
        XCTAssertEqual(last.x, 50, accuracy: 0.3)
        for i in 1...10 {
            t += 1.0 / 30
            last = filter.filter(CGPoint(x: 50 + Double(i) * 10, y: 20), time: t)
        }
        XCTAssertGreaterThan(last.x, 125)
        XCTAssertEqual(filter.filter(CGPoint(x: 999, y: 0), time: t), last)
    }
}
