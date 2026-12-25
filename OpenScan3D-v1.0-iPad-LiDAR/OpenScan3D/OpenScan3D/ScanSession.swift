import ARKit
import RealityKit
import SwiftUI
import Combine

/// Sessione ARKit + LiDAR con doppia pipeline:
/// - TSDF Multi-Frame (fused `smoothedSceneDepth` + `confidenceMap` + RGB)
/// - Live ARMeshAnchor (fallback rapido per spazi molto grandi)
@MainActor
final class ScanSession: NSObject, ObservableObject, ARSessionDelegate {

    enum State { case idle, scanning, paused }

    @Published var state: State = .idle
    @Published var profile: ScanProfile = .precisionObject
    @Published var integratedFrames = 0
    @Published var activeVoxels = 0
    @Published var vertexCount = 0
    @Published var triangleCount = 0
    @Published var centerDistanceCm: Int?
    @Published var trackingWarning = ""
    @Published var thermalWarning = false

    @Published var cropShape: CropShape = .sphere {
        didSet { rebuildCropEntity() }
    }
    @Published var cropCenter: SIMD3<Float>?
    @Published var cropRadius: Float = 0.40 {
        didSet { rebuildCropEntity() }
    }
    @Published var cropBoxHalf: Float = 0.35 {
        didSet { rebuildCropEntity() }
    }
    @Published var floorCutEnabled = false
    @Published var floorCutMm: Float = 20
    @Published var excludeFloorClass = false
    @Published var excludeWallClass = false
    @Published var excludeCeilingClass = false

    @Published var showMeshOverlay = true {
        didSet { applyDebugOptions() }
    }

    let supportsLiDAR: Bool = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    let supportsDepth: Bool = ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth)
    let arView: ARView

    private let fusionEngine: DepthFusionEngine
    private let fusionQueue = DispatchQueue(label: "com.openscan3d.tsdf", qos: .userInitiated)
    private var isIntegratingFrame = false
    private var timer: Timer?
    private var cachedAnchors: [ARMeshAnchor] = []
    private var cropAnchor: AnchorEntity?

    override init() {
        self.arView = ARView(frame: .zero)
        self.fusionEngine = DepthFusionEngine(profile: .precisionObject)
        super.init()
        arView.automaticallyConfigureSession = false
        arView.renderOptions.insert(.disableMotionBlur)
        arView.session.delegate = self
        arView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap(_:))))
    }

    // MARK: Configurazione ARKit ottimizzata per iPad Pro

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        config.sceneReconstruction = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
            ? .meshWithClassification
            : .mesh
        config.environmentTexturing = .none
        config.planeDetection = [.horizontal, .vertical]
        config.isAutoFocusEnabled = true
        config.isLightEstimationEnabled = true

        // Seleziona il formato video ad alta risoluzione più stabile (60fps preferito).
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        if let best = formats.sorted(by: { a, b in
            if a.framesPerSecond != b.framesPerSecond {
                return a.framesPerSecond > b.framesPerSecond
            }
            return a.imageResolution.width > b.imageResolution.width
        }).first {
            config.videoFormat = best
        }

        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        return config
    }

    func setProfile(_ newProfile: ScanProfile) {
        guard profile != newProfile else { return }
        profile = newProfile
        fusionEngine.reset(profile: newProfile)
        integratedFrames = 0
        activeVoxels = 0
        if state != .idle {
            reset()
        }
    }

    func start() {
        guard supportsLiDAR else { return }
        fusionEngine.reset(profile: profile)
        arView.session.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors, .resetSceneReconstruction])
        applyDebugOptions()
        state = .scanning
        startTimer()
    }

    func pause() {
        cacheAnchors()
        arView.session.pause()
        state = .paused
    }

    func resume() {
        arView.session.run(makeConfiguration(), options: [])
        state = .scanning
        startTimer()
    }

    func reset() {
        clearCrop()
        cachedAnchors = []
        vertexCount = 0
        triangleCount = 0
        integratedFrames = 0
        activeVoxels = 0
        fusionEngine.reset(profile: profile)
        arView.session.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors, .resetSceneReconstruction])
        state = .scanning
        startTimer()
    }

    func shutdown() {
        timer?.invalidate()
        timer = nil
        arView.session.pause()
    }

    private func applyDebugOptions() {
        arView.debugOptions = showMeshOverlay ? [.showSceneUnderstanding] : []
    }

    // MARK: ARSessionDelegate (integrazione TSDF su coda dedicata)

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        Task { @MainActor [weak self] in
            self?.processIncomingFrame(frame)
        }
    }

    private func processIncomingFrame(_ frame: ARFrame) {
        guard state == .scanning, profile.usesTSDF else { return }
        guard !isIntegratingFrame else { return }

        // Throttling termico automatico se l'iPad è molto caldo.
        let thermal = ProcessInfo.processInfo.thermalState
        thermalWarning = (thermal == .serious || thermal == .critical)
        if thermal == .critical { return }

        let crop = cropSettings()
        guard fusionEngine.shouldIntegrate(frame: frame, crop: crop) else { return }

        isIntegratingFrame = true
        let engine = self.fusionEngine
        fusionQueue.async { [weak self] in
            engine.integrate(frame: frame, crop: crop)
            Task { @MainActor [weak self] in
                self?.isIntegratingFrame = false
            }
        }
    }

    // MARK: Statistiche periodiche

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func cacheAnchors() {
        if let frame = arView.session.currentFrame {
            cachedAnchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        }
    }

    private func tick() {
        guard let frame = arView.session.currentFrame else { return }
        let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        cachedAnchors = anchors

        var v = 0, t = 0
        for a in anchors {
            v += a.geometry.vertices.count
            t += a.geometry.faces.count
        }
        vertexCount = v
        triangleCount = t

        let stats = fusionEngine.currentStats()
        integratedFrames = stats.integratedFrames
        activeVoxels = stats.activeVoxels

        // Distanza centrale LiDAR per guidare lo "sweet spot" (30–120 cm).
        if let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth {
            let buf = depthData.depthMap
            CVPixelBufferLockBaseAddress(buf, .readOnly)
            let w = CVPixelBufferGetWidth(buf)
            let h = CVPixelBufferGetHeight(buf)
            let row = CVPixelBufferGetBytesPerRow(buf)
            if let base = CVPixelBufferGetBaseAddress(buf) {
                let d = base.advanced(by: (h / 2) * row).assumingMemoryBound(to: Float32.self)[w / 2]
                centerDistanceCm = (d.isFinite && d > 0.05 && d < 8.0) ? Int((d * 100).rounded()) : nil
            }
            CVPixelBufferUnlockBaseAddress(buf, .readOnly)
        }

        switch frame.camera.trackingState {
        case .normal:
            trackingWarning = ""
        case .notAvailable:
            trackingWarning = "Tracciamento non disponibile"
        case .limited(let reason):
            switch reason {
            case .initializing: trackingWarning = "Inizializzazione sensori…"
            case .excessiveMotion: trackingWarning = "Muoviti più lentamente"
            case .insufficientFeatures: trackingWarning = "Poca luce o superficie troppo uniforme"
            case .relocalizing: trackingWarning = "Riconoscimento ambiente…"
            @unknown default: trackingWarning = ""
            }
        }
    }

    // MARK: Estrazione mesh finale

    func captureRaw() async -> RawMesh {
        let crop = cropSettings()
        if profile.usesTSDF && integratedFrames >= 3 {
            let engine = self.fusionEngine
            let fused = await Task.detached(priority: .userInitiated) {
                engine.extractMesh()
            }.value
            if !fused.indices.isEmpty {
                return fused
            }
        }
        let live = arView.session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor }
        let anchors = (live?.isEmpty == false) ? live! : cachedAnchors
        return MeshExtractor.extract(from: anchors, crop: crop)
    }

    func cropSettings() -> CropSettings {
        CropSettings(
            center: cropCenter,
            shape: cropShape,
            radius: cropRadius,
            boxHalfExtents: SIMD3<Float>(cropBoxHalf, cropBoxHalf, cropBoxHalf),
            floorCutEnabled: floorCutEnabled,
            floorCutMm: floorCutMm,
            excludeFloorClass: excludeFloorClass,
            excludeWallClass: excludeWallClass,
            excludeCeilingClass: excludeCeilingClass
        )
    }

    // MARK: Ritaglio interattivo (sfera o scatola)

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: arView)
        guard let hit = arView.raycast(from: point, allowing: .estimatedPlane, alignment: .any).first else { return }
        let c = hit.worldTransform.columns.3
        cropCenter = SIMD3<Float>(c.x, c.y, c.z)
        rebuildCropEntity()
    }

    func clearCrop() {
        cropCenter = nil
        floorCutEnabled = false
        rebuildCropEntity()
    }

    private func rebuildCropEntity() {
        cropAnchor?.removeFromParent()
        cropAnchor = nil
        guard let center = cropCenter else { return }

        let mesh: MeshResource
        if cropShape == .sphere {
            mesh = MeshResource.generateSphere(radius: cropRadius)
        } else {
            let d = cropBoxHalf * 2
            mesh = MeshResource.generateBox(size: SIMD3<Float>(d, d, d))
        }
        var material = UnlitMaterial(color: UIColor(red: 0.23, green: 0.51, blue: 0.96, alpha: 1))
        material.blending = .transparent(opacity: 0.16)
        let entity = ModelEntity(mesh: mesh, materials: [material])
        let anchor = AnchorEntity(world: center)
        anchor.addChild(entity)
        arView.scene.addAnchor(anchor)
        cropAnchor = anchor
    }
}

struct ARViewContainer: UIViewRepresentable {
    let session: ScanSession
    func makeUIView(context: Context) -> ARView { session.arView }
    func updateUIView(_ uiView: ARView, context: Context) {}
}
