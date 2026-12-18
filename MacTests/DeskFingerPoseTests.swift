import CoreGraphics
import XCTest

final class DeskFingerPoseTests: XCTestCase {
    private let size = CGSize(width: 720, height: 1280)
    private let index = DeskFingerPose(pad: CGPoint(x: 0.4, y: 0.72), dip: CGPoint(x: 0.4, y: 0.68),
                                       pip: CGPoint(x: 0.4, y: 0.63), base: CGPoint(x: 0.4, y: 0.55))

    func testTuckedMiddleFoldsBackTowardKnuckle() {
        let tucked = DeskFingerPose(pad: CGPoint(x: 0.51, y: 0.57), dip: CGPoint(x: 0.52, y: 0.60),
                                    pip: CGPoint(x: 0.50, y: 0.63), base: CGPoint(x: 0.50, y: 0.55))
        XCTAssertTrue(tucked.suppressMiddle(beside: index, in: size))
        XCTAssertTrue(tucked.suppressMiddle(beside: nil, in: size))
    }

    func testBendUsesPixelAspectAndSurvivesRotation() {
        let portrait = DeskFingerPose(pad: CGPoint(x: 0.67, y: 0.538), dip: CGPoint(x: 0.64, y: 0.58),
                                      pip: CGPoint(x: 0.595, y: 0.62), base: CGPoint(x: 0.5, y: 0.55))
        func rotate(_ p: CGPoint) -> CGPoint { CGPoint(x: 1 - p.y, y: p.x) }
        let rotated = DeskFingerPose(pad: rotate(portrait.pad), dip: rotate(portrait.dip),
                                     pip: portrait.pip.map(rotate), base: portrait.base.map(rotate))
        XCTAssertTrue(portrait.suppressMiddle(beside: nil, in: size))
        XCTAssertTrue(rotated.suppressMiddle(beside: nil, in: CGSize(width: size.height, height: size.width)))
    }

    func testDuplicatePadIsSuppressedButAdjacentFingersRemainUsable() {
        let duplicate = DeskFingerPose(pad: CGPoint(x: 0.41, y: 0.72), dip: CGPoint(x: 0.43, y: 0.68),
                                      pip: nil, base: CGPoint(x: 0.5, y: 0.55))
        let adjacent = DeskFingerPose(pad: CGPoint(x: 0.46, y: 0.72), dip: CGPoint(x: 0.47, y: 0.68),
                                     pip: CGPoint(x: 0.49, y: 0.62), base: CGPoint(x: 0.5, y: 0.55))
        XCTAssertTrue(duplicate.suppressMiddle(beside: index, in: size))
        XCTAssertFalse(adjacent.suppressMiddle(beside: index, in: size))
    }

    func testForeshortenedOrUncertainJointsDoNotImplyACurl() {
        let short = DeskFingerPose(pad: CGPoint(x: 0.5, y: 0.552), dip: CGPoint(x: 0.5, y: 0.553),
                                   pip: CGPoint(x: 0.5, y: 0.555), base: CGPoint(x: 0.5, y: 0.55))
        let partial = DeskFingerPose(pad: short.pad, dip: short.dip, pip: nil, base: nil)
        XCTAssertFalse(short.suppressMiddle(beside: index, in: size))
        XCTAssertFalse(partial.suppressMiddle(beside: index, in: size))
    }
}
