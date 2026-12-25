import SwiftUI
import SceneKit
import simd

/// Anteprima 3D da studio con illuminazione a 3 punti, griglia CAD,
/// modalità di rendering (Argilla, Colore, Normali, Rete) e strumento calibro 2 punti.
struct MeshViewer: UIViewRepresentable {
    let mesh: ScanMesh
    var mode: RenderMode
    var measureEnabled: Bool
    var measurePoints: [SIMD3<Float>]
    var onPickPoint: ((SIMD3<Float>) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = Theme.uiBackground
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling4X

        let scene = SCNScene()

        // Illuminazione da studio a 3 punti
        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 1050
        keyLight.light?.color = UIColor(red: 1.0, green: 0.98, blue: 0.95, alpha: 1)
        keyLight.eulerAngles = SCNVector3(-Float.pi / 4, Float.pi / 5, 0)
        scene.rootNode.addChildNode(keyLight)

        let fillLight = SCNNode()
        fillLight.light = SCNLight()
        fillLight.light?.type = .directional
        fillLight.light?.intensity = 420
        fillLight.light?.color = UIColor(red: 0.80, green: 0.87, blue: 1.0, alpha: 1)
        fillLight.eulerAngles = SCNVector3(-Float.pi / 8, -Float.pi * 0.65, 0)
        scene.rootNode.addChildNode(fillLight)

        let rimLight = SCNNode()
        rimLight.light = SCNLight()
        rimLight.light?.type = .directional
        rimLight.light?.intensity = 520
        rimLight.light?.color = UIColor.white
        rimLight.eulerAngles = SCNVector3(Float.pi / 6, Float.pi, 0)
        scene.rootNode.addChildNode(rimLight)

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 220
        scene.rootNode.addChildNode(ambient)

        let meshNode = SCNNode()
        meshNode.name = "scanMesh"
        scene.rootNode.addChildNode(meshNode)

        let markerRoot = SCNNode()
        markerRoot.name = "measureMarkers"
        scene.rootNode.addChildNode(markerRoot)

        // Griglia di riferimento sul piano base
        let gridNode = makeGridNode()
        gridNode.name = "floorGrid"
        scene.rootNode.addChildNode(gridNode)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)

        view.scene = scene
        context.coordinator.updateGeometry(in: view, mesh: mesh, mode: mode, repositionCamera: true)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.parent = self
        let needsGeoUpdate = context.coordinator.lastMeshCount != mesh.vertexCount
            || context.coordinator.lastIndexCount != mesh.indices.count
            || context.coordinator.lastMode != mode
            || context.coordinator.lastBoundsMin != mesh.bounds?.min
            || context.coordinator.lastBoundsMax != mesh.bounds?.max

        if needsGeoUpdate {
            context.coordinator.updateGeometry(in: view, mesh: mesh, mode: mode, repositionCamera: false)
        }
        view.debugOptions = (mode == .wireframe) ? [.renderAsWireframe] : []
        context.coordinator.updateMarkers(in: view, points: measurePoints)
    }

    private func makeGridNode() -> SCNNode {
        let node = SCNNode()
        let lineCount = 12
        let spacing: Float = 0.1
        let half = Float(lineCount) * spacing * 0.5
        var vertices: [SCNVector3] = []
        var indices: [UInt32] = []
        for i in 0...lineCount {
            let offset = -half + Float(i) * spacing
            let base1 = UInt32(vertices.count)
            vertices.append(SCNVector3(offset, 0, -half))
            vertices.append(SCNVector3(offset, 0, half))
            indices.append(contentsOf: [base1, base1 + 1])

            let base2 = UInt32(vertices.count)
            vertices.append(SCNVector3(-half, 0, offset))
            vertices.append(SCNVector3(half, 0, offset))
            indices.append(contentsOf: [base2, base2 + 1])
        }
        let vSrc = SCNGeometrySource(vertices: vertices)
        let iData = indices.withUnsafeBufferPointer { Data(buffer: $0) }
        let elem = SCNGeometryElement(data: iData, primitiveType: .line, primitiveCount: indices.count / 2, bytesPerIndex: 4)
        let geo = SCNGeometry(sources: [vSrc], elements: [elem])
        let mat = SCNMaterial()
        mat.diffuse.contents = UIColor.white.withAlphaComponent(0.11)
        mat.lightingModel = .constant
        geo.materials = [mat]
        node.geometry = geo
        return node
    }

    final class Coordinator: NSObject {
        var parent: MeshViewer
        var lastMeshCount = -1
        var lastIndexCount = -1
        var lastMode: RenderMode?
        var lastBoundsMin: SIMD3<Float>?
        var lastBoundsMax: SIMD3<Float>?
        var meshOffset = SIMD3<Float>.zero

        init(_ parent: MeshViewer) {
            self.parent = parent
        }

        func updateGeometry(in view: SCNView, mesh: ScanMesh, mode: RenderMode, repositionCamera: Bool) {
            guard let scene = view.scene, let node = scene.rootNode.childNode(withName: "scanMesh", recursively: false) else { return }
            node.geometry = mesh.makeSCNGeometry(mode: mode)

            if let b = mesh.bounds {
                let offset = SIMD3<Float>((b.min.x + b.max.x) / 2, b.min.y, (b.min.z + b.max.z) / 2)
                meshOffset = offset
                node.position = SCNVector3(-offset.x, -offset.y, -offset.z)

                let radius = max(simd_length(b.max - b.min) / 2, 0.02)
                if let grid = scene.rootNode.childNode(withName: "floorGrid", recursively: false) {
                    let s = max(0.3, radius * 2.2)
                    grid.scale = SCNVector3(s, 1, s)
                }

                if repositionCamera {
                    let cam = SCNCamera()
                    cam.zNear = Double(radius) * 0.01
                    cam.zFar = Double(radius) * 60
                    cam.fieldOfView = 42
                    let camNode = SCNNode()
                    camNode.camera = cam
                    camNode.position = SCNVector3(radius * 1.4, radius * 1.15, radius * 2.1)
                    camNode.look(at: SCNVector3(0, (b.max.y - b.min.y) * 0.45, 0))
                    scene.rootNode.addChildNode(camNode)
                    view.pointOfView = camNode
                }
            }

            lastMeshCount = mesh.vertexCount
            lastIndexCount = mesh.indices.count
            lastMode = mode
            lastBoundsMin = mesh.bounds?.min
            lastBoundsMax = mesh.bounds?.max
        }

        func updateMarkers(in view: SCNView, points: [SIMD3<Float>]) {
            guard let root = view.scene?.rootNode.childNode(withName: "measureMarkers", recursively: false) else { return }
            root.childNodes.forEach { $0.removeFromParentNode() }
            guard !points.isEmpty else { return }

            let dotRadius: CGFloat = max(0.0025, CGFloat(simd_length(parent.mesh.size)) * 0.012)
            for p in points {
                let sphere = SCNSphere(radius: dotRadius)
                let mat = SCNMaterial()
                mat.diffuse.contents = UIColor(red: 0.23, green: 0.51, blue: 0.96, alpha: 1)
                mat.lightingModel = .constant
                sphere.materials = [mat]
                let n = SCNNode(geometry: sphere)
                let local = p - meshOffset
                n.position = SCNVector3(local.x, local.y, local.z)
                root.addChildNode(n)
            }

            if points.count == 2 {
                let p0 = points[0] - meshOffset
                let p1 = points[1] - meshOffset
                let verts = [SCNVector3(p0.x, p0.y, p0.z), SCNVector3(p1.x, p1.y, p1.z)]
                let vSrc = SCNGeometrySource(vertices: verts)
                let idxs: [UInt32] = [0, 1]
                let iData = idxs.withUnsafeBufferPointer { Data(buffer: $0) }
                let elem = SCNGeometryElement(data: iData, primitiveType: .line, primitiveCount: 1, bytesPerIndex: 4)
                let lineGeo = SCNGeometry(sources: [vSrc], elements: [elem])
                let mat = SCNMaterial()
                mat.diffuse.contents = UIColor(red: 0.23, green: 0.51, blue: 0.96, alpha: 1)
                mat.lightingModel = .constant
                lineGeo.materials = [mat]
                root.addChildNode(SCNNode(geometry: lineGeo))
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard parent.measureEnabled, let view = gesture.view as? SCNView else { return }
            let loc = gesture.location(in: view)
            guard let hit = view.hitTest(loc, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue]).first else { return }
            if hit.node.name == "scanMesh" {
                let w = hit.worldCoordinates
                let worldMeshPt = SIMD3<Float>(w.x, w.y, w.z) + meshOffset
                parent.onPickPoint?(worldMeshPt)
            }
        }
    }
}
