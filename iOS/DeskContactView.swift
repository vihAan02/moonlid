import AVFoundation
import SwiftUI

/// Deliberately independent of the receiver, pairing and remote input.
struct DeskContactView: View {
    @Environment(\.scenePhase) private var scene
    // Store the reference here, but observe it only in DeskStream.
    @State private var feed = DeskFeed()
    @State private var runID: UUID?
    @State private var camera: DeskCamera?
    @State private var failure: String?
    @State private var orientation = UIInterfaceOrientation.unknown

    var body: some View {
        GeometryReader { geometry in
            Group {
                if runID != nil {
                    DeskStream(feed: feed) {
                        feed.carriedHits = [0, 0]
                        camera?.perform(.clearCounts)
                    }
                } else {
                    ScrollView {
                        introduction
                            .frame(maxWidth: 530, alignment: .leading)
                            .padding()
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .onChange(of: geometry.size) { _ in updateOrientation() }
        }
        .navigationTitle("Camera Trackpad Test")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if runID != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button("Stop") { stop() }
                }
            }
        }
        .onChange(of: scene) { phase in
            if phase == .background || (phase == .inactive && camera != nil) { stop() }
        }
        .onDisappear { stop() }
        .task(id: runID) { if let runID { await run(runID) } }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Front camera test", systemImage: "hand.point.down")
                .font(.title3.bold())
            Text("Prop your phone at a comfortable angle. Keep your fingertips and some clear, level desk in view. If your fingers are hidden near the base, move your hand farther away or turn the phone sideways.")
            Text("Touch detection starts automatically. Tap, hover or slide your index and middle fingers. Green dots mark the desk. Switch views to compare the video and depth map.")
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Button("Start Camera") {
                orientation = ActiveScene.windowScene?.interfaceOrientation ?? .portrait
                runID = UUID()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("deskCameraStart")
            Text("Contact is estimated from depth. Video, depth and phone tilt stay on this device. Nothing is saved or sent to the Mac.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    // The widest depth format and the sensor axes can change on rotation.
    private func updateOrientation() {
        guard runID != nil, let next = ActiveScene.windowScene?.interfaceOrientation,
              next != .unknown, next != orientation else { return }
        feed.rotating = true
        orientation = next
        runID = UUID()
    }

    private func stop() {
        runID = nil
        camera?.stop()
        camera = nil
        feed.frame = nil
        feed.rotating = false
        feed.carriedHits = [0, 0]
        failure = nil
    }

    private func run(_ id: UUID) async {
        if let previous = camera {
            // Release the previous capture session before the next one takes
            // the camera. Keep the selected view and counters through rotation.
            await withCheckedContinuation { continuation in
                previous.stop { continuation.resume() }
            }
            guard runID == id, !Task.isCancelled else { return }
            camera = nil
        }
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        guard runID == id, !Task.isCancelled else { return }
        guard allowed else {
            stop()
            failure = String(localized: "Allow camera access for Moonlid in iPhone or iPad Settings to run this test.")
            return
        }
        let capture = DeskCamera()
        camera = capture
        let startTime = CACurrentMediaTime()
        let watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard runID == id, !Task.isCancelled else { return }
                // A 180° turn does not change the view's dimensions.
                updateOrientation()
                guard runID == id else { return }
                let latest = feed.frame?.timestamp ?? 0
                let started = latest >= startTime
                if CACurrentMediaTime() - max(latest, startTime) > (started ? 1.5 : 8) {
                    stop()
                    failure = String(localized: "The front camera stopped. Check the lens and try again.")
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        do {
            for try await next in capture.start(orientation: orientation) {
                guard runID == id, !Task.isCancelled else { return }
                if let last = feed.frame, last.timestamp < startTime {
                    for i in last.fingers.indices { feed.carriedHits[i] += last.fingers[i].count }
                }
                feed.frame = next
                if feed.rotating { feed.rotating = false }
            }
        } catch {
            guard runID == id, !Task.isCancelled else { return }
            stop()
            if case DeskCamera.Failure.unsupported = error {
                failure = String(localized: "This test requires a compatible front TrueDepth camera.")
            } else {
                failure = String(localized: "Couldn’t start the front camera. Close other camera apps and retry.")
            }
        }
    }
}

// Only the stream observes every frame. The navigation bar, session task
// and permission UI stay outside the camera's update cycle.
private final class DeskFeed: ObservableObject {
    @Published var frame: DeskFrame?
    @Published var rotating = false
    var carriedHits = [0, 0]
}

private struct DeskStream: View {
    @ObservedObject var feed: DeskFeed
    let clearHits: () -> Void

    var body: some View {
        if let frame = feed.frame {
            DeskLiveView(frame: frame, clearHits: clearHits, carriedHits: feed.carriedHits)
                .disabled(feed.rotating)
                .transaction { $0.animation = nil }
        } else {
            ProgressView("Starting front camera…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct DeskLiveView: View {
    enum Mode { case video, depth, overlay, both, pointer }
    private enum Guide { case desk, hand, depth, tracking }

    let frame: DeskFrame
    let clearHits: () -> Void
    var carriedHits = [0, 0]
    @State var mode: Mode = .video
    @State private var showDesk = true
    @State private var guide: Guide?
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .subheadline) private var statusHeight: CGFloat = 24
    @ScaledMetric(relativeTo: .footnote) private var hintHeight: CGFloat = 36

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > geometry.size.height
            if textSize.isAccessibilitySize || geometry.size.height < 250 {
                ScrollView {
                    VStack(spacing: 12) {
                        picker
                        previews(wide: wide).frame(height: max(220, geometry.size.height * 0.5))
                        details
                    }
                }
            } else if wide {
                HStack(spacing: 16) {
                    previews(wide: true)
                    VStack(spacing: 10) {
                        picker
                        details
                    }
                    .frame(width: min(390, geometry.size.width * 0.49))
                }
            } else {
                VStack(spacing: 12) {
                    picker
                    previews(wide: false)
                    details
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .task(id: detectedGuide) {
            // A dropped depth frame mustn't replace the instructions.
            if guide != nil { try? await Task.sleep(for: .milliseconds(300)) }
            if !Task.isCancelled { guide = detectedGuide }
        }
    }

    private var picker: some View {
        Picker("Camera view", selection: $mode) {
            Text("Video").tag(Mode.video)
            Text("Depth").tag(Mode.depth)
            Text("Overlay").tag(Mode.overlay)
            Text("Both").tag(Mode.both)
            Text("Pointer").tag(Mode.pointer)
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder
    private func previews(wide: Bool) -> some View {
        if mode == .pointer {
            pointerScreen
        } else if mode == .both {
            let layout = wide ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
            layout {
                preview(.video)
                preview(.depth)
            }
        } else {
            preview(mode)
        }
    }

    private func preview(_ kind: Mode) -> some View {
        GeometryReader { geo in
            // Fit one rectangle for video, depth and every marker. Native
            // depth resolution can differ from the scaled video preview.
            let size = CGSize(width: frame.image.width, height: frame.image.height)
            let rect = AVMakeRect(aspectRatio: size, insideRect: CGRect(origin: .zero, size: geo.size))
            ZStack {
                if kind != .depth {
                    Image(decorative: frame.image, scale: 1)
                        .resizable()
                        .scaleEffect(x: -1, y: 1)
                }
                if kind != .video, let depth = frame.depthImage {
                    Image(decorative: depth, scale: 1)
                        .resizable()
                        .interpolation(.none)
                        .scaleEffect(x: -1, y: 1)
                        .opacity(kind == .overlay ? 0.52 : 1)
                }
                markers
                if kind != .video && frame.depthImage == nil {
                    Text("Waiting for depth")
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.65), in: Capsule())
                }
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
        }
        .background(Color(white: 0.055))
        .overlay(alignment: .topLeading) {
            if mode == .both {
                Text(kind == .video ? "Video" : "Depth")
                    .font(.caption.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(7)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind == .video ? "Camera preview" : kind == .depth ? "Depth map" : "Video with depth overlay")
    }

    // A stand-in for the Mac screen, driven by the same pointer commands
    // the receiver would send. The grid moves with scrolling.
    private var pointerScreen: some View {
        GeometryReader { geo in
            let screen = DeskPointerPreview.screen
            let rect = AVMakeRect(aspectRatio: screen, insideRect: CGRect(origin: .zero, size: geo.size))
            let pointer = frame.pointer
            Canvas { context, size in
                let scale = size.width / screen.width
                let step = 90 * scale
                var grid = Path()
                let offset = CGPoint(x: (pointer.scrolled.dx * scale).truncatingRemainder(dividingBy: step),
                                     y: (pointer.scrolled.dy * scale).truncatingRemainder(dividingBy: step))
                var x = offset.x < 0 ? offset.x + step : offset.x
                while x < size.width {
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                    x += step
                }
                var y = offset.y < 0 ? offset.y + step : offset.y
                while y < size.height {
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                    y += step
                }
                context.stroke(grid, with: .color(.white.opacity(0.12)), lineWidth: 1)
                let tip = CGPoint(x: pointer.cursor.x * scale, y: pointer.cursor.y * scale)
                var arrow = Path()
                arrow.move(to: tip)
                arrow.addLine(to: CGPoint(x: tip.x, y: tip.y + 18))
                arrow.addLine(to: CGPoint(x: tip.x + 5, y: tip.y + 14))
                arrow.addLine(to: CGPoint(x: tip.x + 12, y: tip.y + 13))
                arrow.closeSubpath()
                let fill: Color = pointer.pressed == .left ? .green : pointer.pressed == .right ? .orange : .white
                context.fill(arrow, with: .color(fill))
                context.stroke(arrow, with: .color(.black.opacity(0.7)), lineWidth: 1)
            }
            .frame(width: rect.width, height: rect.height)
            .overlay(alignment: .topLeading) {
                if let label = pointerLabel {
                    Text(label)
                        .font(.caption.weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(7)
                }
            }
            .position(x: rect.midX, y: rect.midY)
        }
        .background(Color(white: 0.055))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pointer preview")
        .accessibilityValue(pointerLabel ?? "")
    }

    // The most recent gesture, shown for a moment after it happens.
    private var pointerLabel: String? {
        let pointer = frame.pointer
        guard let action = pointer.lastAction,
              pointer.pressed != nil || frame.captureTime - pointer.actionTime < 1.2 else { return nil }
        switch action {
        case .click(let count):
            return count >= 3 ? String(localized: "Triple-click")
                : count == 2 ? String(localized: "Double-click") : String(localized: "Click")
        case .rightClick: return String(localized: "Right-click")
        case .dragging: return String(localized: "Dragging")
        case .dropped: return String(localized: "Dropped")
        case .scrolling: return String(localized: "Scrolling")
        }
    }

    private var markers: some View {
        Canvas { context, size in
            if showDesk, let desk = frame.desk {
                var dots = Path()
                for point in desk.points {
                    let x = (1 - point.x) * size.width, y = point.y * size.height
                    dots.addEllipse(in: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3))
                }
                context.stroke(dots, with: .color(.black.opacity(0.55)), lineWidth: 1)
                context.fill(dots, with: .color(.mint))
            }
            for i in frame.tips.indices {
                guard let point = frame.tips[i] else { continue }
                let center = CGPoint(x: (1 - point.x) * size.width, y: point.y * size.height)
                let ring = Path(ellipseIn: CGRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20))
                let state = frame.fingers[i].state
                let fill: Color = state == .touching ? .green : state == .hover ? .cyan : .white
                context.fill(ring, with: .color(fill))
                context.stroke(ring, with: .color(.black.opacity(0.6)), lineWidth: 1)
                context.draw(Text(i == 0 ? "I" : "M").font(.caption.bold()).foregroundColor(.black), at: center)
            }
        }
        .allowsHitTesting(false)
    }

    private var detectedGuide: Guide {
        if frame.desk == nil { return .desk }
        if frame.tips.allSatisfy({ $0 == nil }) { return .hand }
        if frame.fingers.allSatisfy({ $0.state == .unknown }) { return .depth }
        return .tracking
    }

    private var hint: LocalizedStringKey {
        switch guide ?? detectedGuide {
        case .desk: "Keep a clear patch of level desk in view while the phone settles."
        case .hand: "Move your hand away from the phone until you see your fingertips."
        case .depth: "Separate your fingers so the camera can read their depth."
        case .tracking:
            mode == .pointer
                ? "Slide one finger to move, tap to click. Slide two to scroll, or tap both to right-click."
                : "Gap estimates distance above the desk. A hit counts when hover changes to touch."
        }
    }

    private var details: some View {
        VStack(spacing: 10) {
            HStack {
                Toggle("Desk dots", isOn: $showDesk)
                    .toggleStyle(.button).controlSize(.small)
                Spacer()
                if mode == .video {
                    Text("≈ \(frame.verticalFOV)° vertical view").monospacedDigit().foregroundStyle(.secondary)
                } else if mode == .pointer {
                    Text("Local preview, not sent to the Mac").foregroundStyle(.secondary)
                } else {
                    depthScale
                }
            }
            .font(.caption)
            HStack(spacing: 10) {
                fingerCard(0)
                fingerCard(1)
            }
            // Reserve the same line boxes regardless of the current
            // symbol or hint so a status change never resizes the preview.
            HStack {
                let looking = (guide ?? detectedGuide) == .desk
                Label(looking ? "Finding desk" : "Desk detected", systemImage: looking ? "viewfinder" : "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button("Clear Hits", action: clearHits).font(.subheadline)
            }
            .frame(height: statusHeight)
            Text(hint)
                .font(.footnote).foregroundStyle(.secondary)
                .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                .minimumScaleFactor(0.8)
                .frame(height: textSize.isAccessibilitySize ? nil : hintHeight, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var depthScale: some View {
        HStack(spacing: 5) {
            Text("15 cm")
            LinearGradient(colors: [
                Color(red: 1, green: 0.84, blue: 0.36),
                Color(red: 0.15, green: 0.8, blue: 0.82),
                Color(red: 0.20, green: 0.23, blue: 0.56)
            ], startPoint: .leading, endPoint: .trailing)
            .frame(width: 65, height: 8)
            .clipShape(Capsule())
            Text("1 m+")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Depth ranges from amber at 15 centimetres to indigo at one metre. Black indicates missing depth.")
    }

    private func fingerCard(_ i: Int) -> some View {
        let finger = frame.fingers[i]
        let state = finger.state
        let hits = finger.count + carriedHits[i]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text(i == 0 ? "Index" : "Middle").fontWeight(.medium)
                Spacer(minLength: 0)
                Circle().fill(state == .touching ? Color.green : state == .hover ? .cyan : .secondary)
                    .frame(width: 8, height: 8)
                Text(state == .touching ? "Touch" : state == .hover ? "Hover" : "Unknown")
            }
            HStack(spacing: 4) {
                if let gap = finger.gap {
                    Text("Gap \(Int(gap.rounded())) mm")
                } else {
                    Text("Gap —")
                }
                Spacer(minLength: 0)
                Text("\(hits) hits")
            }
            .font(.caption).monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
}
