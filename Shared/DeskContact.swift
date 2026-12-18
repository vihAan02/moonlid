import CoreGraphics
import Foundation
import simd

// Normalized coordinates in the oriented, unmirrored image (top left
// origin). The depth map gives camera Z, so each ray has a Z of one.
struct DeskProjection {
    let size: CGSize
    let focal: CGPoint
    let principal: CGPoint
    var distortionCenter: CGPoint = .zero
    var rectification: [Float] = []

    func ray(_ point: CGPoint) -> SIMD3<Double> {
        var x = point.x * size.width, y = point.y * size.height
        if rectification.count > 1 {
            let dx = x - distortionCenter.x, dy = y - distortionCenter.y
            let radius = hypot(max(distortionCenter.x, size.width - distortionCenter.x),
                               max(distortionCenter.y, size.height - distortionCenter.y))
            let t = min(hypot(dx, dy) / radius, 1) * Double(rectification.count - 1)
            let i = min(Int(t), rectification.count - 2)
            let adjustment = Double(rectification[i]) +
                (t - Double(i)) * Double(rectification[i + 1] - rectification[i])
            x += dx * adjustment
            y += dy * adjustment
        }
        return SIMD3((x - principal.x) / focal.x, (y - principal.y) / focal.y, 1)
    }
}

// Camera buffers are rotated into the interface orientation before Vision
// runs. Rotate the device axes to match, then account for the unmirrored
// front camera's image right and down being opposite screen right and up.
enum DeskOrientation {
    case portrait, upsideDown, landscapeLeft, landscapeRight

    func orientedGravity(_ g: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .portrait: g
        case .upsideDown: SIMD3(-g.x, -g.y, g.z)
        case .landscapeLeft: SIMD3(g.y, -g.x, g.z)
        case .landscapeRight: SIMD3(-g.y, g.x, g.z)
        }
    }

    // The sensor reports its field of view along the native horizontal
    // axis. Maximize the downward reach first, then the width across the desk.
    func coverage(degrees: Double, aspect: Double, zoom: Double) -> (vertical: Double, horizontal: Double) {
        let long = tan(degrees * .pi / 360) / zoom
        let short = long / aspect
        switch self {
        case .portrait, .upsideDown: return (long, short)
        case .landscapeLeft, .landscapeRight: return (short, long)
        }
    }
}

// Positions and distances below are in camera space, in millimetres.
// The plane normal points from the camera toward the tabletop.
struct DeskMap {
    private(set) var height: Double
    private(set) var normal: SIMD3<Double>
    let points: [CGPoint]
    let isPartial: Bool

    private struct Sample {
        let image: CGPoint
        let position: SIMD3<Double>
        let distance: Double
    }

    init?(projection: DeskProjection, gravity: SIMD3<Double>, excluding hand: CGRect,
          confirming previous: DeskMap? = nil,
          depth: (CGPoint) -> Double?) {
        guard (0.95...1.05).contains(simd_length(gravity)) else { return nil }
        let down = simd_normalize(SIMD3(-gravity.x, -gravity.y, gravity.z))
        var samples: [Sample] = []
        samples.reserveCapacity(513)
        func sampleGrid(offset: Double) {
            for row in 1...27 {
                for column in 1...19 {
                    let p = CGPoint(x: (Double(column) + offset) / 20, y: (Double(row) + offset) / 28)
                    guard !hand.contains(p), let z = depth(p), (50...1500).contains(z) else { continue }
                    let position = z * projection.ray(p)
                    let distance = simd_dot(position, down)
                    guard (10...1000).contains(distance) else { continue }
                    samples.append(Sample(image: p, position: position, distance: distance))
                }
            }
        }
        sampleGrid(offset: 0)
        if let previous {
            // A hand can hide most of the desk. A smaller patch may verify
            // an existing plane, but must never move it or establish a new one.
            let matching = samples.filter { abs(previous.clearance($0.position)) <= 4 }
            if Self.spansDesk(matching), let surface = Self.refine(matching, samples: samples, down: down) {
                self = surface
                return
            }
            if Self.spansDesk(matching, partial: true),
               abs(matching.reduce(0.0) { $0 + previous.clearance($1.position) }) <= 2 * Double(matching.count),
               let check = Self.fit(matching, down: down), simd_distance(check.normal, previous.normal) < 0.08 {
                self.init(height: previous.height, normal: previous.normal, patch: matching, partial: true)
                return
            }
        }
        if let surface = Self.findSurface(samples, down: down) {
            self = surface
            return
        }
        // Look between the original grid points for a narrow or patchy
        // surface. Keep the same area and geometry requirements on both passes.
        sampleGrid(offset: 0.5)
        guard let surface = Self.findSurface(samples, down: down) else { return nil }
        self = surface
    }

    private init(height: Double, normal: SIMD3<Double>, patch: [Sample], partial: Bool = false) {
        self.height = height
        self.normal = normal
        points = patch.map(\.image)
        isPartial = partial
    }

    private static func spansDesk(_ patch: [Sample], partial: Bool = false) -> Bool {
        guard patch.count >= (partial ? 8 : 16) else { return false }
        let bounds = patch.reduce(CGRect.null) { $0.union(CGRect(origin: $1.image, size: .zero)) }
        return bounds.width >= (partial ? 0.10 : 0.24) && bounds.height >= (partial ? 0.03 : 0.07)
    }

    private static func findSurface(_ samples: [Sample], down: SIMD3<Double>) -> DeskMap? {
        guard samples.count >= 16 else { return nil }
        var remaining = samples.sorted { $0.distance < $1.distance }
        // A strip of wall can have more points at the same height than the
        // visible desk. Try other height bands if the strongest one fails.
        for _ in 0..<3 {
            var start = 0
            var best = 0..<0
            for end in remaining.indices {
                while remaining[end].distance - remaining[start].distance > 14 { start += 1 }
                if end - start + 1 > best.count { best = start..<(end + 1) }
            }
            guard best.count >= 16 else { return nil }
            if let desk = refine(Array(remaining[best]), samples: samples, down: down) { return desk }
            remaining.removeSubrange(best)
        }
        return nil
    }

    private static func refine(_ seed: [Sample], samples: [Sample], down: SIMD3<Double>) -> DeskMap? {
        var patch = seed
        var n = down
        var distance = 0.0
        for _ in 0..<2 {
            guard let fit = Self.fit(patch, down: down) else { return nil }
            n = fit.normal
            distance = fit.distance
            patch = samples.filter { abs(simd_dot(n, $0.position) - distance) <= 5 }
            guard patch.count >= 16 else { return nil }
        }
        guard spansDesk(patch) else { return nil }
        return DeskMap(height: -distance, normal: n, patch: patch)
    }

    // Regress height against two orthogonal axes in the horizontal plane.
    // A line or a vertical wall cannot establish a support surface.
    private static func fit(_ patch: [Sample], down: SIMD3<Double>) -> (normal: SIMD3<Double>, distance: Double)? {
        let center = patch.reduce(SIMD3<Double>.zero) { $0 + $1.position } / Double(patch.count)
        let axis = abs(down.x) < 0.8 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 1, 0)
        let u = simd_normalize(simd_cross(down, axis))
        let v = simd_cross(down, u)
        var xx = 0.0, xy = 0.0, yy = 0.0, xh = 0.0, yh = 0.0
        for sample in patch {
            let p = sample.position - center
            let x = simd_dot(p, u), y = simd_dot(p, v), h = simd_dot(p, down)
            xx += x * x
            xy += x * y
            yy += y * y
            xh += x * h
            yh += y * h
        }
        let det = xx * yy - xy * xy
        guard det > 0, det > 16 * Double(patch.count) * (xx + yy) else { return nil }
        let a = (xh * yy - yh * xy) / det
        let b = (yh * xx - xh * xy) / det
        let n = simd_normalize(down - a * u - b * v)
        let distance = simd_dot(n, center)
        guard simd_dot(n, down) >= 0.98, (15...1000).contains(distance) else { return nil }
        return (n, distance)
    }

    func clearance(_ position: SIMD3<Double>) -> Double {
        -height - simd_dot(position, normal)
    }

    func agrees(with previous: DeskMap) -> Bool {
        abs(height - previous.height) < 8 && simd_distance(normal, previous.normal) < 0.05
    }

    // Only smooth small depth fluctuations. Larger changes need to follow
    // the phone immediately, and the dots must always reflect real samples.
    func smoothed(from previous: DeskMap) -> DeskMap {
        guard !isPartial, abs(height - previous.height) < 4,
              simd_distance(normal, previous.normal) < 0.01 else { return self }
        var result = self
        result.height = previous.height * 0.65 + height * 0.35
        result.normal = simd_normalize(previous.normal * 0.65 + normal * 0.35)
        return result
    }
}

private func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    let mid = sorted.count / 2
    return (sorted[mid] + sorted[sorted.count - 1 - mid]) / 2
}

struct DeskReading {
    let point: CGPoint?
    let suppressed: Bool
    private var samples: [SIMD3<Double>] = []
    private var radii: [Double] = []

    init(point: CGPoint? = nil, suppressed: Bool = false) {
        self.point = suppressed ? nil : point
        self.suppressed = suppressed
    }

    mutating func measure(pad: [CGPoint], projection: DeskProjection,
                          gravity: SIMD3<Double>, depth: (CGPoint) -> Double?) {
        guard !suppressed, let first = pad.first, let last = pad.last,
              (0.95...1.05).contains(simd_length(gravity)) else { return }
        let axis = projection.ray(last) - projection.ray(first)
        let length = simd_length(axis)
        let scale = SIMD2(projection.focal.x / projection.size.width, projection.focal.y / projection.size.height)
        for p in pad {
            guard let z = depth(p), (50...1500).contains(z) else { continue }
            samples.append(projection.ray(p) * z)
            guard length > 0.001 else { continue }
            // Probe across the pad in physical units. Only use a width
            // when both edges have a measurable depth discontinuity.
            let step = SIMD2(-axis.y, axis.x) / length * scale / z
            func edge(_ side: Double) -> Double? {
                for offset in stride(from: 2.0, through: 14, by: 2) {
                    let q = CGPoint(x: p.x + step.x * offset * side, y: p.y + step.y * offset * side)
                    guard let sample = depth(q), (50...1500).contains(sample) else { return nil }
                    if sample - z > 9 { return offset - 1 }
                    if sample - z < -9 { return nil }
                }
                return nil
            }
            if let left = edge(-1), let right = edge(1) {
                let radius = (left + right) / 2
                if (5...10).contains(radius) { radii.append(radius) }
            }
        }
    }

    func gap(above desk: DeskMap) -> Double? {
        // TrueDepth sees the top or front of a rounded finger, not its
        // underside. Approximate the pad by a spherical cap. Moving from
        // the visible surface to its center then down to its bottom costs
        // r * (ray · normal + 1). Use a nominal radius for unresolved edges.
        let radius = radii.count >= 2 ? median(radii) : 7.0
        let estimates = samples.compactMap { position -> Double? in
            let height = desk.clearance(position)
            guard (3...120).contains(height) else { return nil }
            let facing = simd_dot(simd_normalize(position), desk.normal)
            return height - radius * (1 + facing)
        }
        guard estimates.count >= 2 else { return nil }
        let center = median(estimates)
        guard center >= -7, estimates.filter({ abs($0 - center) <= 5 }).count >= 2 else { return nil }
        return max(0, center)
    }
}

struct DeskFinger {
    enum State { case unknown, hover, touching }
    private(set) var state: State = .unknown
    private(set) var point: CGPoint?
    private(set) var gap: Double?
    private(set) var count = 0
    private var candidate: State = .unknown
    private var confirmations = 0
    private var lastSeen: TimeInterval?
    private var lastDepth: TimeInterval?
    private var armed = false

    mutating func resetCount() { count = 0 }

    mutating func loseContact() {
        state = .unknown
        candidate = .unknown
        confirmations = 0
        gap = nil
        armed = false
        lastDepth = nil
    }

    mutating func update(_ reading: DeskReading, desk: DeskMap?, time: TimeInterval) {
        // A folded finger is positive evidence to stop, unlike a missed frame.
        if reading.suppressed {
            loseContact()
            point = nil
            lastSeen = nil
            return
        }
        if let p = reading.point {
            if let prior = point, let lastSeen, time - lastSeen < 0.1,
               hypot(prior.x - p.x, prior.y - p.y) < 0.12 {
                point = CGPoint(x: prior.x + (p.x - prior.x) * 0.7, y: prior.y + (p.y - prior.y) * 0.7)
            } else {
                if let previous = point, hypot(p.x - previous.x, p.y - previous.y) >= 0.20 {
                    loseContact()
                }
                point = p
            }
            lastSeen = time
        } else {
            armed = false
            confirmations = 0
            if let lastSeen, time - lastSeen > 0.12 { point = nil }
        }

        // Keep the last label across brief holes. Never turn a stale frame
        // into a hit or count an initial touch as a hover-to-touch edge.
        if let lastDepth, time - lastDepth > 0.15 || time <= lastDepth { loseContact() }
        guard reading.point != nil, let desk, let delta = reading.gap(above: desk) else { return }
        lastDepth = time
        gap = gap.map { $0 * 0.4 + delta * 0.6 } ?? delta
        let next: State
        if delta <= 3 { next = .touching }
        else if delta >= 7 { next = .hover }
        else { next = state }
        confirmations = candidate == next ? confirmations + 1 : 1
        candidate = next
        guard confirmations >= 2 else { return }
        if next == .hover {
            armed = true
        } else if next == .touching {
            if armed && state == .hover { count += 1 }
            armed = false
        }
        state = next
    }
}

struct DeskTracker {
    private(set) var desk: DeskMap?
    private(set) var fingers = [DeskFinger(), DeskFinger()]
    private var pending: (map: DeskMap, gravity: SIMD3<Double>, time: TimeInterval)?
    private var lastMapTime: TimeInterval?
    private var lastGravity: SIMD3<Double>?
    private static let timeout = 0.22

    func reference(gravity: SIMD3<Double>, time: TimeInterval) -> DeskMap? {
        guard let lastMapTime, time > lastMapTime, time - lastMapTime <= Self.timeout,
              let lastGravity, simd_distance(lastGravity, gravity) < 0.005 else { return nil }
        return desk
    }

    mutating func resetCounts() {
        for i in fingers.indices { fingers[i].resetCount() }
    }

    // Acquire a new plane automatically at any phone angle. Require two
    // agreeing maps after movement, preserving the session's hit counts.
    mutating func process(map: DeskMap?, readings: [DeskReading], gravity: SIMD3<Double>?, time: TimeInterval) {
        let expired = lastMapTime.map { time - $0 > Self.timeout || time <= $0 } ?? false
        let moved: Bool
        if let previous = lastGravity, let gravity {
            moved = simd_distance(previous, gravity) > 0.05
        } else {
            moved = false
        }
        if moved || expired {
            desk = nil
            lastGravity = nil
            lastMapTime = nil
            for i in fingers.indices { fingers[i].loseContact() }
        }
        var current: DeskMap?
        if let map, let gravity {
            let steady = reference(gravity: gravity, time: time)
            if let previous = desk, map.agrees(with: previous), !map.isPartial || steady != nil {
                current = steady == nil ? map : map.smoothed(from: previous)
            } else if !map.isPartial, let pending, time > pending.time, time - pending.time <= Self.timeout,
                      simd_distance(gravity, pending.gravity) <= 0.05, map.agrees(with: pending.map) {
                for i in fingers.indices { fingers[i].loseContact() }
                current = map
            }
            if let current {
                desk = current
                self.pending = nil
                lastMapTime = time
                // Compare tilt against the last full fit so gradual movement
                // cannot keep an old reference alive on partial patches.
                if !current.isPartial { lastGravity = gravity }
            } else if !map.isPartial {
                pending = (map, gravity, time)
            }
        }
        for i in fingers.indices {
            let reading = readings.count == 2 ? readings[i] : DeskReading()
            fingers[i].update(reading, desk: current, time: time)
        }
    }
}
