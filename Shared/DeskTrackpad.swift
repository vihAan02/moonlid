import CoreGraphics
import Foundation
import simd

// Turns the fingertip contact that DeskTracker reports into trackpad
// gestures. Kept free of UIKit and AVFoundation so the Mac test target
// covers it, like DeskContact.swift.
//
// Pipeline, per camera frame:
// DeskTracker fingers -> DeskTouchSampler (desk plane, millimetres)
// -> DeskTrackpadRecognizer (PointerCommand) -> receiver or preview.

/// Two axes in the desk plane. `right` points to the user's right and
/// `forward` points away from the user, toward the phone.
struct DeskSurfaceAxes {
    let right: SIMD3<Double>
    let forward: SIMD3<Double>

    init?(normal n: SIMD3<Double>) {
        // The front camera faces the user, so its optical axis (+Z) points
        // back at them. Away from the user is -Z flattened onto the desk.
        // With the lens looking straight down, use the top of the image.
        func flattened(_ v: SIMD3<Double>) -> SIMD3<Double>? {
            let flat = v - simd_dot(v, n) * n
            return simd_length(flat) > 0.3 ? simd_normalize(flat) : nil
        }
        guard let away = flattened(SIMD3(0, 0, -1)) ?? flattened(SIMD3(0, -1, 0)) else { return nil }
        forward = away
        // The unmirrored front camera's +X is the user's left.
        right = simd_cross(n, away)
    }

    /// Desk coordinates in millimetres. X grows to the user's right and
    /// Y grows toward the user, matching screen right and screen down.
    func point(_ position: SIMD3<Double>) -> CGPoint {
        CGPoint(x: simd_dot(position, right), y: -simd_dot(position, forward))
    }
}

/// A snapshot of the plane the trackpad maps against. It stays fixed for
/// the whole touch sequence, because the live fit moves by a millimetre
/// or two every frame and that would read as pointer motion.
struct DeskSurface {
    let normal: SIMD3<Double>
    let distance: Double
    let axes: DeskSurfaceAxes

    init?(_ desk: DeskMap) {
        guard let axes = DeskSurfaceAxes(normal: desk.normal) else { return nil }
        normal = desk.normal
        distance = -desk.height
        self.axes = axes
    }

    /// Where the fingertip's ray meets the desk, in desk millimetres.
    /// While the finger rests on the desk its top sits at a near constant
    /// height, so sliding moves this point with the finger.
    func locate(_ point: CGPoint, projection: DeskProjection) -> CGPoint? {
        let ray = projection.ray(point)
        let slope = simd_dot(ray, normal)
        guard slope > 0.05 else { return nil }
        return axes.point(ray * (distance / slope))
    }
}

/// One Euro filter (Casiez et al.): heavy smoothing when the finger is
/// still, light smoothing when it moves fast. Units are millimetres and
/// seconds.
struct DeskPointFilter {
    var minimumCutoff = 1.2
    var speedCoefficient = 0.04
    var derivativeCutoff = 1.0
    private var last: (point: CGPoint, velocity: CGVector, time: TimeInterval)?

    mutating func reset() { last = nil }

    mutating func filter(_ point: CGPoint, time: TimeInterval) -> CGPoint {
        guard let last else {
            self.last = (point, .zero, time)
            return point
        }
        guard time > last.time else { return last.point }
        let dt = time - last.time
        func alpha(_ cutoff: Double) -> Double {
            let tau = 1 / (2 * .pi * cutoff)
            return 1 / (1 + tau / dt)
        }
        let dx = Double(point.x - last.point.x), dy = Double(point.y - last.point.y)
        let a = alpha(derivativeCutoff)
        let vx = Double(last.velocity.dx) + a * (dx / dt - Double(last.velocity.dx))
        let vy = Double(last.velocity.dy) + a * (dy / dt - Double(last.velocity.dy))
        let b = alpha(minimumCutoff + speedCoefficient * hypot(vx, vy))
        let velocity = CGVector(dx: vx, dy: vy)
        let out = CGPoint(x: Double(last.point.x) + b * dx, y: Double(last.point.y) + b * dy)
        self.last = (out, velocity, time)
        return out
    }
}

/// One fingertip as the virtual trackpad sees it on one frame.
struct DeskTouch: Equatable {
    enum Contact: Equatable {
        /// Hovering over the desk, or lifted after a touch.
        case lifted
        /// Resting on the desk.
        case touching
        /// Tracking or depth was lost. Treat a held touch as cancelled.
        case lost
    }

    var contact: Contact
    /// Desk position in millimetres, or nil before the first fix.
    var position: CGPoint?

    static let lifted = DeskTouch(contact: .lifted, position: nil)
}

/// Converts DeskTracker output into desk-plane touches.
struct DeskTouchSampler {
    /// Pointer motion freezes once the raw gap passes this many
    /// millimetres. A rising fingertip moves its ray across the desk, and
    /// at low camera angles that shift is several times the lift.
    static let liftGuard = 2.5

    private var filters = [DeskPointFilter(), DeskPointFilter()]
    private var held: [CGPoint?] = [nil, nil]
    private var surface: DeskSurface?

    mutating func reset() {
        for i in filters.indices { filters[i].reset() }
        held = [nil, nil]
        surface = nil
    }

    mutating func touches(fingers: [DeskFinger], readings: [DeskReading], desk: DeskMap?,
                          projection: DeskProjection?, time: TimeInterval) -> [DeskTouch] {
        // Take the latest fit between touches, then hold it until every
        // finger lifts. A replaced desk drops contact, which also refits.
        if surface == nil || !fingers.contains(where: { $0.state == .touching }) {
            surface = desk.flatMap { DeskSurface($0) }
        }
        var out: [DeskTouch] = []
        for i in fingers.indices where i < filters.count {
            let finger = fingers[i]
            switch finger.state {
            case .unknown, .hover:
                filters[i].reset()
                held[i] = nil
                out.append(DeskTouch(contact: finger.state == .hover ? .lifted : .lost, position: nil))
                continue
            case .touching:
                break
            }
            if let surface, let desk, let projection, let point = finger.point {
                let reading = i < readings.count ? readings[i] : DeskReading()
                let rising = reading.point != nil && (reading.gap(above: desk) ?? 0) > Self.liftGuard
                if !rising, let located = surface.locate(point, projection: projection) {
                    held[i] = filters[i].filter(located, time: time)
                }
            }
            out.append(DeskTouch(contact: .touching, position: held[i]))
        }
        return out
    }
}

/// Recognizes trackpad gestures from desk touches.
///
/// One finger goes through the app's own PointerGestureEngine in Trackpad
/// mode, so pointer motion, tap to click, double click and tap then hold
/// to drag feel the same as on the iPhone screen. Two fingers are handled
/// here: they scroll, or a quick two-finger tap right-clicks. On the phone
/// a separate recognizer owns two-finger scrolling, so the engine has no
/// two-finger scroll of its own.
///
/// Not thread-safe. Drive it from the camera queue.
final class DeskTrackpadRecognizer {
    /// Engine view points per desk millimetre. The engine's tap and drag
    /// thresholds are 10 points, so this sets them to about 3.3 mm, enough
    /// to absorb fingertip jitter during a tap.
    static let pointsPerMillimetre: CGFloat = 3
    /// Applied to pointer and scroll motion after the engine, so speed
    /// doesn't change the tap tolerance. About 6 points per millimetre,
    /// the same as moving a finger on the iPhone screen.
    static let motionGain = 2.0
    /// Two fingers moving together this far, in millimetres, scroll.
    static let scrollSlop: CGFloat = 3
    /// Camera contact detection adds a frame or two at each end of a tap.
    static let rightTapMaxDuration: TimeInterval = 0.4
    static let rightTapMaxMovement: CGFloat = 4

    private struct TwoFinger {
        var start: [CGPoint]
        var startCentroid: CGPoint
        var lastCentroid: CGPoint
        var startTime: TimeInterval
        var travel: CGFloat = 0
        var scrolling = false
    }

    private enum Mode {
        case pointer
        case twoFinger(TwoFinger)
        /// After a two-finger gesture, ignore fingers until all lift.
        case waitingForLift
    }

    private let engine = PointerGestureEngine()
    private var mode = Mode.pointer
    /// Fingers the engine is tracking, with the last position sent to it.
    private var engineTouches: [Int: CGPoint] = [:]

    init() {
        engine.setInputMode(.trackpad)
    }

    var sensitivity: Double {
        get { engine.trackpadSensitivity }
        set { engine.trackpadSensitivity = newValue }
    }

    /// Feed one frame. `touches` holds one entry per tracked finger.
    func update(_ touches: [DeskTouch], time: TimeInterval) -> [PointerCommand] {
        let active = touches.indices.filter { touches[$0].contact == .touching && touches[$0].position != nil }
        var out: [PointerCommand] = []
        switch mode {
        case .pointer:
            out += updatePointer(touches, active: active, time: time)
        case .twoFinger(var gesture):
            if active.count == 2 {
                let positions = active.map { touches[$0].position! }
                let centroid = Self.centroid(positions)
                for (i, p) in positions.enumerated() where i < gesture.start.count {
                    gesture.travel = max(gesture.travel, hypot(p.x - gesture.start[i].x, p.y - gesture.start[i].y))
                }
                if !gesture.scrolling,
                   hypot(centroid.x - gesture.startCentroid.x, centroid.y - gesture.startCentroid.y) > Self.scrollSlop {
                    gesture.scrolling = true
                    gesture.lastCentroid = gesture.startCentroid
                }
                if gesture.scrolling {
                    let dx = Double(centroid.x - gesture.lastCentroid.x)
                    let dy = Double(centroid.y - gesture.lastCentroid.y)
                    gesture.lastCentroid = centroid
                    if dx != 0 || dy != 0 {
                        // Natural direction: the content follows the fingers.
                        let scale = Double(Self.pointsPerMillimetre) * Self.motionGain
                        out.append(.scroll(dx: dx * scale, dy: dy * scale))
                    }
                }
                mode = .twoFinger(gesture)
            } else {
                let lost = touches.contains { $0.contact == .lost }
                if gesture.scrolling {
                    out.append(.scrollEnded(momentum: !lost))
                } else if !lost, time - gesture.startTime <= Self.rightTapMaxDuration,
                          gesture.travel <= Self.rightTapMaxMovement {
                    out += [.mouseDown(button: .right, clickCount: 1), .mouseUp(button: .right, clickCount: 1)]
                }
                mode = active.isEmpty ? .pointer : .waitingForLift
            }
        case .waitingForLift:
            if active.isEmpty { mode = .pointer }
        }
        out += engine.poll(now: time)
        return out.map(Self.scaled)
    }

    /// Releases anything held, for example when the camera stops.
    func reset() -> [PointerCommand] {
        engineTouches.removeAll()
        let wasScrolling: Bool
        if case .twoFinger(let gesture) = mode { wasScrolling = gesture.scrolling } else { wasScrolling = false }
        mode = .pointer
        return (wasScrolling ? [.scrollEnded(momentum: false)] : []) + engine.reset()
    }

    private func updatePointer(_ touches: [DeskTouch], active: [Int], time: TimeInterval) -> [PointerCommand] {
        var out: [PointerCommand] = []
        // Lifts first, from the last position the engine saw. The finger
        // rises before the lift is confirmed, so its current position
        // would add a slip to every tap.
        for (i, last) in engineTouches.sorted(by: { $0.key < $1.key }) where !active.contains(i) {
            let phase: PointerTouchSample.Phase = touches.indices.contains(i) && touches[i].contact == .lifted
                ? .ended : .cancelled
            out += engine.handle(sample(i, phase, last, time))
            engineTouches[i] = nil
        }
        // Trackpad drags hold the button inside a relative session, so ask
        // the engine directly rather than checking its mode.
        if active.count == 2, engine.heldMouseButton == nil {
            // A second finger joined, or both landed together. On a laptop
            // trackpad that's a scroll or a right-click, never a chord drag.
            // A click still waiting out its double-click window goes first.
            if engine.mode == .tapBuffered {
                out += engine.poll(now: time + PointerGestureConfig.tapChainWindow)
            }
            out += engine.reset()
            engineTouches.removeAll()
            let positions = active.map { touches[$0].position! }
            let centroid = Self.centroid(positions)
            mode = .twoFinger(TwoFinger(start: positions, startCentroid: centroid,
                                        lastCentroid: centroid, startTime: time))
            return out
        }
        for i in active {
            let position = touches[i].position!
            if let last = engineTouches[i] {
                guard last != position else { continue }
                engineTouches[i] = position
                out += engine.handle(sample(i, .moved, position, time))
            } else if engineTouches.isEmpty {
                // While a drag holds the button, a second finger is ignored.
                engineTouches[i] = position
                out += engine.handle(sample(i, .began, position, time))
            }
        }
        return out
    }

    private func sample(_ id: Int, _ phase: PointerTouchSample.Phase, _ position: CGPoint,
                        _ time: TimeInterval) -> PointerTouchSample {
        let scale = Self.pointsPerMillimetre
        // No absolute mapping: Trackpad mode never moves to a touch point.
        return PointerTouchSample(id: AnyHashable(id), phase: phase,
                                  viewPoint: CGPoint(x: position.x * scale, y: position.y * scale),
                                  normalized: nil, time: time)
    }

    private static func scaled(_ command: PointerCommand) -> PointerCommand {
        if case .moveRelative(let dx, let dy) = command {
            return .moveRelative(dx: dx * motionGain, dy: dy * motionGain)
        }
        return command
    }

    private static func centroid(_ points: [CGPoint]) -> CGPoint {
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }
}

/// A local stand-in for the Mac screen. Applies pointer commands so the
/// test can show what the trackpad would do, without sending anything.
struct DeskPointerPreview: Equatable {
    enum Action: Equatable {
        case click(count: Int)
        case rightClick
        case dragging
        case dropped
        case scrolling
    }

    static let screen = CGSize(width: 1440, height: 900)

    private(set) var cursor = CGPoint(x: 720, y: 450)
    private(set) var pressed: PointerButton?
    private(set) var lastAction: Action?
    private(set) var actionTime: TimeInterval = 0
    /// Total scroll since the test started, in points.
    private(set) var scrolled = CGVector.zero
    private var pressCount = 0
    private var pressMoved = false

    mutating func apply(_ commands: [PointerCommand], time: TimeInterval) {
        for command in commands {
            switch command {
            case .moveRelative(let dx, let dy):
                cursor.x = min(max(cursor.x + CGFloat(dx), 0), Self.screen.width)
                cursor.y = min(max(cursor.y + CGFloat(dy), 0), Self.screen.height)
                if pressed != nil, !pressMoved {
                    pressMoved = true
                    note(.dragging, time)
                }
            case .moveAbsolute(let x, let y):
                cursor = CGPoint(x: CGFloat(x) * Self.screen.width, y: CGFloat(y) * Self.screen.height)
            case .mouseDown(let button, let count):
                pressed = button
                pressCount = count
                pressMoved = false
            case .mouseUp(let button, _):
                if pressMoved {
                    note(.dropped, time)
                } else {
                    note(button == .right ? .rightClick : .click(count: max(pressCount, 1)), time)
                }
                pressed = nil
                pressMoved = false
            case .scroll(let dx, let dy):
                scrolled.dx += CGFloat(dx)
                scrolled.dy += CGFloat(dy)
                note(.scrolling, time)
            case .scrollEnded, .probeScrollTarget, .smartTouchFeedback:
                break
            }
        }
    }

    private mutating func note(_ action: Action, _ time: TimeInterval) {
        lastAction = action
        actionTime = time
    }
}
