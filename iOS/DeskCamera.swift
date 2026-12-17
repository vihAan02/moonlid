import Accelerate
import AVFoundation
import CoreImage
import CoreMotion
import UIKit
import Vision

struct DeskFrame: Sendable {
    let image: CGImage
    let depthImage: CGImage?
    let tips: [CGPoint?]
    let desk: DeskMap?
    let verticalFOV: Int
    let fingers: [DeskFinger]
    /// What the camera trackpad would have done so far. Local only.
    let pointer: DeskPointerPreview
    /// Capture time of this frame, in the same base as `pointer.actionTime`.
    let captureTime: TimeInterval
    let timestamp: TimeInterval
}

// All mutable state, including the AVCaptureSession and Vision request,
// lives on one queue. Only the newest processed frame crosses to SwiftUI.
final class DeskCamera: NSObject, AVCaptureDataOutputSynchronizerDelegate, @unchecked Sendable {
    enum Failure: Error { case unsupported, unavailable }
    enum Action { case clearCounts }

    private let queue = DispatchQueue(label: "moonlid.desk.camera", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let request = VNDetectHumanHandPoseRequest()
    private let motion = CMMotionManager()
    private var axes = DeskOrientation.portrait
    private var verticalFOV = 0
    private let video = AVCaptureVideoDataOutput()
    private let depth = AVCaptureDepthDataOutput()
    private let session = AVCaptureSession()
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private var tracker = DeskTracker()
    private var sampler = DeskTouchSampler()
    private let trackpad = DeskTrackpadRecognizer()
    private var pointer = DeskPointerPreview()
    private var handlessFrames = 0
    private var depthPreview: (image: CGImage, time: TimeInterval)?
    private var projection: DeskProjection?
    private var fieldOfView: Double = 0
    private var invertedHand = false
    private let stream = AsyncThrowingStream<DeskFrame, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func start(orientation: UIInterfaceOrientation) -> AsyncThrowingStream<DeskFrame, Error> {
        queue.async {
            do {
                try self.configure(orientation: orientation)
                if self.motion.isDeviceMotionAvailable {
                    self.motion.deviceMotionUpdateInterval = 1.0 / 30
                    self.motion.startDeviceMotionUpdates()
                }
                self.session.startRunning()
                if !self.session.isRunning { throw Failure.unavailable }
            } catch {
                self.motion.stopDeviceMotionUpdates()
                self.stream.continuation.finish(throwing: error)
            }
        }
        return stream.stream
    }

    func stop(completion: (@Sendable () -> Void)? = nil) {
        queue.async {
            self.motion.stopDeviceMotionUpdates()
            self.synchronizer?.setDelegate(nil, queue: nil)
            self.session.stopRunning()
            self.stream.continuation.finish()
            completion?()
        }
    }

    func perform(_ action: Action) {
        queue.async {
            switch action {
            case .clearCounts:
                self.tracker.resetCounts()
                _ = self.trackpad.reset()
                self.sampler.reset()
                self.pointer = DeskPointerPreview()
            }
        }
    }

    private func configure(orientation: UIInterfaceOrientation) throws {
        switch orientation {
        case .landscapeLeft: axes = .landscapeLeft
        case .landscapeRight: axes = .landscapeRight
        case .portraitUpsideDown: axes = .upsideDown
        default: axes = .portrait
        }
        guard let device = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) else {
            throw Failure.unsupported
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.automaticallyConfiguresApplicationAudioSession = false
        guard session.canAddInput(input) else { throw Failure.unavailable }
        session.addInput(input)

        // Only compare fields of view where synchronized depth is available.
        // The widest video-only format need not support TrueDepth.
        typealias Format = AVCaptureDevice.Format
        func width(_ f: Format) -> Int32 { f.formatDescription.dimensions.width }
        func minimumZoom(_ f: Format) -> CGFloat {
            if #available(iOS 17.2, *) {
                return f.supportedVideoZoomRangesForDepthDataDelivery.map(\.lowerBound).min() ?? 1
            }
            return f.supportedVideoZoomFactorsForDepthDataDelivery.min() ?? 1
        }
        var choice: (rgb: Format, depth: Format, zoom: CGFloat)?
        var best = (0.0, 0.0, Int32.min, Int32.min)
        for format in device.formats where !format.supportedDepthDataFormats.isEmpty {
            let metric = format.supportedDepthDataFormats.filter {
                let type = CMFormatDescriptionGetMediaSubType($0.formatDescription)
                return type == kCVPixelFormatType_DepthFloat16 || type == kCVPixelFormatType_DepthFloat32
            }
            guard let depth = metric.max(by: { width($0) < width($1) }) else { continue }
            let zoom = minimumZoom(format)
            let size = format.formatDescription.dimensions
            let coverage = axes.coverage(degrees: Double(format.videoFieldOfView),
                                         aspect: Double(size.width) / Double(size.height), zoom: zoom)
            let rank = (coverage.vertical, coverage.horizontal, width(depth), -abs(size.width - 1280))
            if rank > best {
                best = rank
                choice = (format, depth, zoom)
            }
        }
        guard let (format, depthFormat, zoom) = choice else { throw Failure.unsupported }
        try device.lockForConfiguration()
        device.activeFormat = format
        device.activeDepthDataFormat = depthFormat
        if device.isGeometricDistortionCorrectionSupported {
            device.isGeometricDistortionCorrectionEnabled = false
        }
        if zoom >= device.minAvailableVideoZoomFactor, zoom <= device.maxAvailableVideoZoomFactor {
            device.videoZoomFactor = zoom
        }
        let actualZoom = device.videoZoomFactor
        device.unlockForConfiguration()

        let halfAngle = Double(format.videoFieldOfView) * .pi / 360
        fieldOfView = 2 * atan(tan(halfAngle) / actualZoom)
        let size = format.formatDescription.dimensions
        let coverage = axes.coverage(degrees: Double(format.videoFieldOfView),
                                     aspect: Double(size.width) / Double(size.height), zoom: actualZoom)
        verticalFOV = Int((360 * atan(coverage.vertical) / .pi).rounded())

        video.alwaysDiscardsLateVideoFrames = true
        depth.alwaysDiscardsLateDepthData = true
        depth.isFilteringEnabled = false
        for output in [video as AVCaptureOutput, depth] {
            guard session.canAddOutput(output) else { throw Failure.unavailable }
            session.addOutput(output)
        }
        guard let rgb = video.connection(with: .video), let map = depth.connection(with: .depthData) else {
            throw Failure.unavailable
        }
        // Rotate both buffers upstream to give Vision, depth lookup and the
        // preview exactly the same pixel axes. Mirror only the final UI.
        for connection in [rgb, map] {
            connection.isEnabled = true
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            guard connection.isVideoOrientationSupported else { throw Failure.unsupported }
            switch orientation {
            case .landscapeRight: connection.videoOrientation = .landscapeRight
            case .landscapeLeft: connection.videoOrientation = .landscapeLeft
            case .portraitUpsideDown: connection.videoOrientation = .portraitUpsideDown
            default: connection.videoOrientation = .portrait
            }
        }
        if rgb.isVideoStabilizationSupported { rgb.preferredVideoStabilizationMode = .off }
        request.maximumHandCount = 1
        let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [video, depth])
        sync.setDelegate(self, queue: queue)
        synchronizer = sync
    }

    private func projection(for data: AVDepthData, width: Int, height: Int) -> DeskProjection {
        if let projection { return projection }
        if let camera = data.cameraCalibrationData {
            let size = camera.intrinsicMatrixReferenceDimensions
            let k = camera.intrinsicMatrix.columns
            if size.width > 0, size.height > 0, k.0.x > 0, k.1.y > 0,
               abs((size.width / size.height) / (Double(width) / Double(height)) - 1) < 0.02 {
                let table = camera.inverseLensDistortionLookupTable?.withUnsafeBytes {
                    Array($0.bindMemory(to: Float.self))
                }
                return DeskProjection(size: size, focal: CGPoint(x: CGFloat(k.0.x), y: CGFloat(k.1.y)),
                                      principal: CGPoint(x: CGFloat(k.2.x), y: CGFloat(k.2.y)),
                                      distortionCenter: camera.lensDistortionCenter, rectification: table ?? [])
            }
        }
        // Some devices omit calibration or return landscape intrinsics
        // with portrait depth. The format FOV spans the long sensor axis.
        let f = Double(max(width, height)) / (2 * tan(fieldOfView / 2))
        return DeskProjection(size: CGSize(width: width, height: height), focal: CGPoint(x: f, y: f),
                              principal: CGPoint(x: Double(width) / 2, y: Double(height) / 2))
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput collection: AVCaptureSynchronizedDataCollection) {
        autoreleasepool {
            guard let rgb = collection.synchronizedData(for: video) as? AVCaptureSynchronizedSampleBufferData,
                  !rgb.sampleBufferWasDropped,
                  let pixels = CMSampleBufferGetImageBuffer(rgb.sampleBuffer) else { return }
            // Across the desk the fingers can point down in the preview.
            // Remember the working orientation and retry the opposite one
            // only when Vision loses both tips during hand tracking.
            func detect(inverted: Bool) throws -> [Pad] {
                let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: inverted ? .down : .up)
                try handler.perform([request])
                let hand = request.results?.first
                return [pad(hand, .indexTip, .indexDIP, .indexMCP, inverted),
                        pad(hand, .middleTip, .middleDIP, .middleMCP, inverted)]
            }
            var pads = (try? detect(inverted: invertedHand)) ?? [Pad(), Pad()]
            if pads.allSatisfy({ $0.points.isEmpty }) {
                // With no hand in view, a second Vision pass every frame
                // doubles the idle cost. Try the other way up now and then.
                handlessFrames += 1
                if handlessFrames % 5 == 1,
                   let other = try? detect(inverted: !invertedHand), other.contains(where: { !$0.points.isEmpty }) {
                    invertedHand.toggle()
                    pads = other
                    handlessFrames = 0
                }
            } else {
                handlessFrames = 0
            }
            let time = CMTimeGetSeconds(rgb.sampleBuffer.presentationTimeStamp)
            let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
            let gravity = motion.deviceMotion.map {
                axes.orientedGravity(SIMD3($0.gravity.x, $0.gravity.y, $0.gravity.z))
            }
            var readings = pads.map { DeskReading(point: $0.points.isEmpty ? nil : $0.points[1]) }
            // Video and depth can run at different rates. Hold the last
            // preview briefly, but never pass old measurements to the tracker.
            var desk: DeskMap?
            if let map = collection.synchronizedData(for: depth) as? AVCaptureSynchronizedDepthData,
               !map.depthDataWasDropped {
                desk = processDepth(map.depthData, pads: pads, readings: &readings, gravity: gravity, time: time)
            }
            if let preview = depthPreview, !(0...0.12).contains(time - preview.time) {
                depthPreview = nil
            }
            tracker.process(map: desk, readings: readings, gravity: gravity, time: time)
            let touches = sampler.touches(fingers: tracker.fingers, readings: readings, desk: tracker.desk,
                                          projection: projection, time: time)
            pointer.apply(trackpad.update(touches, time: time), time: time)
            // Wide formats may be several megapixels. Keep the full view
            // but avoid rendering more pixels than the preview can show.
            let scale = min(1, 960 / max(size.width, size.height))
            let source = CIImage(cvPixelBuffer: pixels).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let image = context.createCGImage(source, from: source.extent) else { return }
            stream.continuation.yield(DeskFrame(image: image, depthImage: depthPreview?.image,
                                               tips: tracker.fingers.map(\.point), desk: tracker.desk,
                                               verticalFOV: verticalFOV, fingers: tracker.fingers,
                                               pointer: pointer, captureTime: time,
                                               timestamp: CACurrentMediaTime()))
        }
    }

    private func processDepth(_ data: AVDepthData, pads: [Pad], readings: inout [DeskReading],
                              gravity: SIMD3<Double>?, time: TimeInterval) -> DeskMap? {
        let buffer = data.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let values = base.assumingMemoryBound(to: Float.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let stride = rowBytes / MemoryLayout<Float>.stride
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        if let image = Self.renderDepth(base, width: width, height: height, rowBytes: rowBytes) {
            depthPreview = (image, time)
        }
        guard let gravity else { return nil }
        // A median patch rejects depth holes. Use the four nearest pixel
        // centers for fingertips to avoid washing narrow edges into the desk.
        func depthMM(_ point: CGPoint, side: Int) -> Double? {
            guard (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
            let offset = CGFloat(side - 1) * 0.5
            let x = Int(floor(point.x * CGFloat(width) - offset))
            let y = Int(floor(point.y * CGFloat(height) - offset))
            guard x >= 0, x + side <= width, y >= 0, y + side <= height else { return nil }
            var samples = [Float]()
            for row in y..<(y + side) {
                for col in x..<(x + side) {
                    let value = values[row * stride + col]
                    if value.isFinite && value > 0 { samples.append(value) }
                }
            }
            guard samples.count * 2 >= side * side else { return nil }
            samples.sort()
            return Double(samples[(samples.count - 1) / 2]) * 1000
        }
        let geometry = projection(for: data, width: width, height: height)
        projection = geometry
        var hand = CGRect.null
        for pad in pads {
            for p in pad.points { hand = hand.union(CGRect(origin: p, size: .zero)) }
            if let base = pad.base { hand = hand.union(CGRect(origin: base, size: .zero)) }
        }
        let desk = DeskMap(projection: geometry, gravity: gravity,
                           excluding: hand.insetBy(dx: -0.08, dy: -0.05)) { depthMM($0, side: 3) }
        for i in pads.indices {
            readings[i].measure(pad: pads[i].points, projection: geometry, gravity: gravity) {
                depthMM($0, side: 2)
            }
        }
        return desk
    }

    // Fixed distances keep the same object the same color as hands move.
    // TrueDepth holes and points outside the test range are black.
    private static let depthPalette: CGColorSpace? = {
        let near = SIMD3<Double>(255, 215, 92)  // 15 cm
        let mid = SIMD3<Double>(38, 204, 208)   // 45 cm
        let far = SIMD3<Double>(51, 59, 144)    // 100 cm
        var table = [UInt8](repeating: 0, count: 256 * 3)
        for index in 1..<255 {
            let cm = Double(index) * 150 / 255
            let color = cm < 45
                ? near + (mid - near) * max(0, (cm - 15) / 30)
                : mid + (far - mid) * min(1, (cm - 45) / 55)
            for channel in 0..<3 { table[index * 3 + channel] = UInt8(color[channel].rounded()) }
        }
        return CGColorSpace(indexedBaseSpace: CGColorSpaceCreateDeviceRGB(), last: 255, colorTable: table)
    }()

    private static func renderDepth(_ base: UnsafeMutableRawPointer, width: Int, height: Int,
                                    rowBytes: Int) -> CGImage? {
        guard let depthPalette else { return nil }
        var input = vImage_Buffer(data: base, height: vImagePixelCount(height),
                                  width: vImagePixelCount(width), rowBytes: rowBytes)
        var pixels = Data(count: width * height)
        let valid = pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
            var output = vImage_Buffer(data: bytes.baseAddress, height: input.height,
                                       width: input.width, rowBytes: width)
            let flags = vImage_Flags(kvImageNoFlags)
            guard vImageConvert_PlanarFtoPlanar8(&input, &output, 1.5, 0, flags) == kvImageNoError else { return false }
            var histogram = [vImagePixelCount](repeating: 0, count: 256)
            guard vImageHistogramCalculation_Planar8(&output, &histogram, flags) == kvImageNoError else { return false }
            return histogram[0] + histogram[255] < input.width * input.height
        }
        guard valid, let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                       space: depthPalette, bitmapInfo: [], provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    private struct Pad {
        var points: [CGPoint] = []
        var base: CGPoint?
    }

    private func pad(_ hand: VNHumanHandPoseObservation?, _ tip: VNHumanHandPoseObservation.JointName,
                     _ joint: VNHumanHandPoseObservation.JointName, _ base: VNHumanHandPoseObservation.JointName,
                     _ inverted: Bool) -> Pad {
        guard let hand, let p = try? hand.recognizedPoint(tip), p.confidence >= 0.5,
              let q = try? hand.recognizedPoint(joint), q.confidence >= 0.4 else { return Pad() }
        func oriented(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            inverted ? CGPoint(x: 1 - x, y: y) : CGPoint(x: x, y: 1 - y)
        }
        var pad = Pad(points: [CGFloat(0.12), 0.25, 0.38].map { t in
            oriented(p.x + t * (q.x - p.x), p.y + t * (q.y - p.y))
        })
        if let knuckle = try? hand.recognizedPoint(base), knuckle.confidence >= 0.35 {
            pad.base = oriented(knuckle.x, knuckle.y)
        }
        return pad
    }
}
