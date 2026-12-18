import CoreGraphics
import simd

/// Vision landmarks in the same normalized image space as the depth map.
struct DeskFingerPose {
    let pad: CGPoint
    let dip: CGPoint
    let pip: CGPoint?
    let base: CGPoint?

    /// Vision can put the hidden middle fingertip on the visible index or
    /// follow it back toward the palm. Leave the index independent of this check.
    func suppressMiddle(beside index: DeskFingerPose?, in size: CGSize) -> Bool {
        // Work in pixels so portrait and landscape produce the same angles.
        func vector(_ from: CGPoint, _ to: CGPoint) -> SIMD2<Double> {
            SIMD2((to.x - from.x) * size.width, (to.y - from.y) * size.height)
        }

        var spacing = 0.0
        if let index {
            spacing = simd_length(vector(index.dip, dip))
            if let base, let other = index.base {
                spacing = max(spacing, simd_length(vector(other, base)))
            }
            // Two markers on essentially the same pad share the same depth.
            if simd_length(vector(index.pad, pad)) <= 0.30 * spacing { return true }
        }

        guard let base, let pip else { return false }
        let proximal = vector(base, pip)
        let distal = vector(pip, pad)
        let a = simd_length(proximal), b = simd_length(distal)
        // A finger pointing into the lens can look very short. Require both
        // directions to be resolved and a clear bend back toward the knuckle.
        guard min(a, b) > max(0.2 * spacing, 0.005 * min(size.width, size.height)) else { return false }
        return simd_dot(proximal, distal) < -0.20 * a * b &&
            simd_length(proximal + distal) < 0.65 * (a + b)
    }
}
