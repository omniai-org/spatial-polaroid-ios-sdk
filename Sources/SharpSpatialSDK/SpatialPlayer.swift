import CoreMotion
import MetalKit
import SwiftUI

public struct SpatialPlayer: UIViewRepresentable {
    public let scene: SharpScene
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let playIntroduction: Bool
    private let interactionReady: () -> Void
    private let presentation: (Double, Double?) -> Void

    /// The callback receives the first presentation uptime and subsequent FPS samples.
    public init(scene: SharpScene, playIntroduction: Bool = false, onInteractionReady: @escaping () -> Void = {},
                onPresentation: @escaping (Double, Double?) -> Void = { _, _ in }) {
        self.scene = scene
        self.playIntroduction = playIntroduction
        interactionReady = onInteractionReady
        presentation = onPresentation
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(scene: scene, playIntroduction: playIntroduction && !reduceMotion,
                    interactionReady: interactionReady, report: presentation)
    }

    public func makeUIView(context: Context) -> MTKView {
        let view = DisplayView(frame: .zero, device: scene.metal.device)
        view.delegate = context.coordinator
        view.autoResizeDrawable = false
        view.colorPixelFormat = .bgra8Unorm_srgb
        (view.layer as? CAMetalLayer)?.colorspace = SharpPhoto.sRGB
        view.preferredFramesPerSecond = 60
        view.isOpaque = true
        view.isAccessibilityElement = true
        view.accessibilityLabel = "空间照片"
        view.accessibilityIdentifier = "sharp.spatialPlayer"
        let drag = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        drag.maximumNumberOfTouches = 1
        view.addGestureRecognizer(drag)
        context.coordinator.attach(drag: drag)
        return view
    }

    public func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.update(scene: scene, playIntroduction: playIntroduction && !reduceMotion,
                                   interactionReady: interactionReady, report: presentation)
    }

    public static func dismantleUIView(_ view: MTKView, coordinator: Coordinator) {
        view.delegate = nil
        coordinator.motion.stopDeviceMotionUpdates()
    }

    private final class DisplayView: MTKView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            preferredFramesPerSecond = window?.screen.maximumFramesPerSecond ?? 60
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0 else { return }
            let scale = min(contentScaleFactor, 1280/max(bounds.width, bounds.height))
            drawableSize = CGSize(width: max(1, (bounds.width*scale).rounded()),
                                  height: max(1, (bounds.height*scale).rounded()))
        }
    }

    public final class Coordinator: NSObject, MTKViewDelegate {
        let motion = CMMotionManager()
        private var scene: SharpScene
        private var report: (Double, Double?) -> Void
        private var interactionReady: () -> Void
        private weak var dragGesture: UIPanGestureRecognizer?
        private var interactionLocked: Bool
        private var introductionStart: Double?
        private static let cameraDuration = 1.45
        private static let introductionDuration = 2.65
        private var reference: CMAttitude?
        private var position = SIMD2<Float>.zero
        private var drag = SIMD2<Float>.zero
        private var previousFrame = 0.0
        private var lastReport = 0.0
        private var frames = 0
        private var generation = UUID()

        init(scene: SharpScene, playIntroduction: Bool, interactionReady: @escaping () -> Void,
             report: @escaping (Double, Double?) -> Void) {
            self.scene = scene
            self.interactionReady = interactionReady
            interactionLocked = playIntroduction
            self.report = report
        }

        func update(scene: SharpScene, playIntroduction: Bool, interactionReady: @escaping () -> Void,
                    report: @escaping (Double, Double?) -> Void) {
            self.report = report
            self.interactionReady = interactionReady
            guard self.scene !== scene else {
                if interactionLocked && !playIntroduction { unlockInteraction() }
                return
            }
            self.scene = scene
            generation = UUID()
            reference = nil
            previousFrame = 0
            lastReport = 0
            frames = 0
            position = .zero
            drag = .zero
            introductionStart = nil
            interactionLocked = playIntroduction
            dragGesture?.isEnabled = !interactionLocked
            if interactionLocked { motion.stopDeviceMotionUpdates() } else { startMotion() }
        }

        func attach(drag: UIPanGestureRecognizer) {
            dragGesture = drag
            drag.isEnabled = !interactionLocked
            if !interactionLocked { startMotion() }
        }

        private func unlockInteraction() {
            interactionLocked = false
            dragGesture?.isEnabled = true
            reference = nil
            drag = .zero
            position = .zero
            startMotion()
            DispatchQueue.main.async { [weak self] in self?.interactionReady() }
        }

        private func startMotion() {
            guard motion.isDeviceMotionAvailable else { return }
            motion.deviceMotionUpdateInterval = 1.0/100
            motion.startDeviceMotionUpdates(using: .xArbitraryZVertical)
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard !interactionLocked, let view = gesture.view else { return }
            switch gesture.state {
            case .began, .changed:
                let offset = gesture.translation(in: view)
                drag = simd_clamp(SIMD2(Float(offset.x)/Float(max(1, view.bounds.width)),
                                        Float(offset.y)/Float(max(1, view.bounds.height)))*0.16,
                                  SIMD2(repeating: -0.08), SIMD2(repeating: 0.08))
            default: drag = .zero
            }
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        public func draw(in view: MTKView) {
            guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let command = scene.metal.queue.makeCommandBuffer() else { return }
            let now = CACurrentMediaTime()
            let dt = previousFrame > 0 ? min(0.1, now-previousFrame) : 0
            previousFrame = now
            var sweep = SIMD2<Float>.zero
            if interactionLocked {
                let elapsed = max(0, now - (introductionStart ?? now))
                if elapsed >= Self.introductionDuration {
                    unlockInteraction()
                } else {
                    let t = min(1, elapsed / Self.cameraDuration)
                    let envelope = sin(.pi * t)
                    position = SIMD2(Float(sin(2 * .pi * t) * envelope * 0.082),
                                     Float(sin(2 * .pi * t) * envelope * 0.036))
                    let scan = min(1, elapsed / 1.95)
                    sweep = SIMD2(Float(0.12 + scan * 1.6), Float(sin(.pi * scan)))
                }
            } else {
                var tilt = SIMD2<Float>.zero
                if let attitude = motion.deviceMotion?.attitude {
                    if reference == nil { reference = attitude }
                    if let reference, let relative = attitude.copy() as? CMAttitude {
                        relative.multiply(byInverseOf: reference)
                        tilt = simd_clamp(SIMD2(Float(relative.roll), Float(relative.pitch))*0.17,
                                          SIMD2(repeating: -0.065), SIMD2(repeating: 0.065))
                    }
                }
                position += (tilt+drag-position)*Float(1-exp(-dt*14))
            }
            guard (try? scene.metal.encode(scene, in: command, pass: pass, move: position, sweep: sweep)) != nil
            else { return }
            let frameGeneration = generation
            #if targetEnvironment(simulator)
            command.addCompletedHandler { [weak self] command in
                guard command.status == .completed else { return }
                let timestamp = CACurrentMediaTime()
                DispatchQueue.main.async { self?.presented(timestamp, generation: frameGeneration) }
            }
            #else
            drawable.addPresentedHandler { [weak self] drawable in
                let timestamp = drawable.presentedTime
                guard timestamp > 0 else { return }
                DispatchQueue.main.async { self?.presented(timestamp, generation: frameGeneration) }
            }
            #endif
            command.present(drawable)
            command.commit()
        }

        private func presented(_ timestamp: Double, generation: UUID) {
            guard generation == self.generation, timestamp > lastReport else { return }
            guard lastReport > 0 else {
                lastReport = timestamp
                if interactionLocked { introductionStart = timestamp }
                report(timestamp, nil)
                return
            }
            frames += 1
            let interval = timestamp-lastReport
            guard interval >= 1 else { return }
            report(timestamp, Double(frames)/interval)
            frames = 0
            lastReport = timestamp
        }
    }
}

public struct ThreeFingerMetricsGesture: UIViewRepresentable {
    private let action: () -> Void

    public init(action: @escaping () -> Void) { self.action = action }
    public func makeUIView(context: Context) -> GestureHost { GestureHost(action: action) }
    public func updateUIView(_ view: GestureHost, context: Context) { view.action = action }

    public final class GestureHost: UIView {
        var action: () -> Void
        private weak var attachedWindow: UIWindow?
        private lazy var tap: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(activate))
            tap.numberOfTouchesRequired = 3
            tap.cancelsTouchesInView = false
            return tap
        }()

        init(action: @escaping () -> Void) {
            self.action = action
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { nil }

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            attachedWindow?.removeGestureRecognizer(tap)
            window?.addGestureRecognizer(tap)
            attachedWindow = window
        }

        @objc private func activate() { action() }
    }
}
