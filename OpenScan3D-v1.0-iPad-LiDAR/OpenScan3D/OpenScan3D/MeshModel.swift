import Foundation
import UIKit
import simd
import SceneKit

/// Profili di acquisizione calibrati per iPad Pro 11" con sensore LiDAR.
enum ScanProfile: String, CaseIterable, Identifiable, Codable {
    case precisionObject
    case balancedObject
    case roomEnvironment
    case fastLiveMesh

    var id: String { rawValue }

    var label: String {
        switch self {
        case .precisionObject: return "Oggetto HD"
        case .balancedObject: return "Oggetto"
        case .roomEnvironment: return "Ambiente"
        case .fastLiveMesh: return "Rapido"
        }
    }

    var subtitle: String {
        switch self {
        case .precisionObject: return "Voxel 3 mm · TSDF multi-frame · confidenza alta"
        case .balancedObject: return "Voxel 5 mm · TSDF multi-frame · bilanciato"
        case .roomEnvironment: return "Voxel 12 mm · TSDF multi-frame · fino a 4.5 m"
        case .fastLiveMesh: return "Mesh ARKit istantanea · nessuna fusione TSDF"
        }
    }

    var usesTSDF: Bool { self != .fastLiveMesh }

    /// Dimensione voxel TSDF in metri.
    var voxelSize: Float {
        switch self {
        case .precisionObject: return 0.003   // 3 mm
        case .balancedObject: return 0.005    // 5 mm
        case .roomEnvironment: return 0.012   // 12 mm
        case .fastLiveMesh: return 0.015
        }
    }

    var minDepth: Float {
        switch self {
        case .precisionObject: return 0.20
        case .balancedObject: return 0.25
        case .roomEnvironment: return 0.30
        case .fastLiveMesh: return 0.25
        }
    }

    var maxDepth: Float {
        switch self {
        case .precisionObject: return 1.50
        case .balancedObject: return 2.40
        case .roomEnvironment: return 4.50
        case .fastLiveMesh: return 5.00
        }
    }

    /// Confidenza minima ARKit (0 = bassa, 1 = media, 2 = alta).
    var minConfidence: UInt8 {
        switch self {
        case .precisionObject: return 2
        case .balancedObject: return 1
        case .roomEnvironment: return 1
        case .fastLiveMesh: return 0
        }
    }

    /// Spostamento minimo tra keyframe per evitare rumore statico.
    var keyframeTranslation: Float {
        switch self {
        case .precisionObject: return 0.025
        case .balancedObject: return 0.045
        case .roomEnvironment: return 0.10
        case .fastLiveMesh: return 0.10
        }
    }

    /// Rotazione minima tra keyframe (radianti).
    var keyframeRotationRad: Float {
        switch self {
        case .precisionObject: return 0.05  // ~3°
        case .balancedObject: return 0.08   // ~4.5°
        case .roomEnvironment: return 0.12  // ~7°
        case .fastLiveMesh: return 0.15
        }
    }

    /// Passo campionamento pixel sulla depth map (1 = massima densità).
    var pixelStride: Int {
        switch self {
        case .precisionObject: return 1
        case .balancedObject: return 1
        case .roomEnvironment: return 2
        case .fastLiveMesh: return 2
        }
    }

    var estimatedToleranceLabel: String {
        switch self {
        case .precisionObject: return "±2–4 mm"
        case .balancedObject: return "±4–6 mm"
        case .roomEnvironment: return "±8–15 mm"
        case .fastLiveMesh: return "±10–20 mm"
        }
    }
}

enum RenderMode: String, CaseIterable, Identifiable {
    case clay
    case color
    case normals
    case wireframe

    var id: String { rawValue }
    var label: String {
        switch self {
        case .clay: return "Argilla"
        case .color: return "Colore"
        case .normals: return "Normali"
        case .wireframe: return "Rete"
        }
    }
}

enum CropShape: String, CaseIterable, Identifiable {
    case sphere
    case box

    var id: String { rawValue }
    var label: String {
        switch self {
        case .sphere: return "Sfera"
        case .box: return "Scatola"
        }
    }
}

/// Mesh grezza estratta da TSDF o da ARMeshAnchor (coordinate mondo, metri, Y in alto).
struct RawMesh {
    var positions: [SIMD3<Float>] = []
    var indices: [UInt32] = []
    var colors: [SIMD3<Float>]?
    var profile: ScanProfile = .precisionObject
    var integratedFrames: Int = 0
    var triangleCount: Int { indices.count / 3 }
}

struct TopologyStats {
    var boundaryEdges: Int = 0
    var nonManifoldEdges: Int = 0
    var surfaceAreaCm2: Float = 0
    var volumeCm3: Float = 0
    var isWatertight: Bool { boundaryEdges == 0 && nonManifoldEdges == 0 }
}

/// Mesh pulita e calibrata, pronta per anteprima, misura, salvataggio ed esportazione.
struct ScanMesh {
    var positions: [SIMD3<Float>]
    var indices: [UInt32]
    var colors: [SIMD3<Float>]?

    var vertexCount: Int { positions.count }
    var triangleCount: Int { indices.count / 3 }
    var isEmpty: Bool { indices.isEmpty }
    var hasColors: Bool { colors?.count == positions.count }

    var bounds: (min: SIMD3<Float>, max: SIMD3<Float>)? {
        guard var lo = positions.first else { return nil }
        var hi = lo
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }

    /// Dimensioni in metri lungo X, Y (altezza), Z.
    var size: SIMD3<Float> {
        guard let b = bounds else { return .zero }
        return b.max - b.min
    }

    /// Normali per vertice pesate sull'area delle facce.
    func vertexNormals() -> [SIMD3<Float>] {
        var n = [SIMD3<Float>](repeating: .zero, count: positions.count)
        let tris = triangleCount
        for t in 0..<tris {
            let i0 = Int(indices[3 * t])
            let i1 = Int(indices[3 * t + 1])
            let i2 = Int(indices[3 * t + 2])
            let fn = simd_cross(positions[i1] - positions[i0], positions[i2] - positions[i0])
            n[i0] += fn
            n[i1] += fn
            n[i2] += fn
        }
        return n.map {
            let l = simd_length($0)
            return l > 1e-12 ? $0 / l : SIMD3<Float>(0, 1, 0)
        }
    }

    func topologyStats() -> TopologyStats {
        guard !isEmpty else { return TopologyStats() }
        var edgeCounts: [UInt64: Int] = [:]
        edgeCounts.reserveCapacity(indices.count)
        var area: Float = 0
        var signedVol: Float = 0

        for t in 0..<triangleCount {
            let aIdx = indices[3 * t]
            let bIdx = indices[3 * t + 1]
            let cIdx = indices[3 * t + 2]
            let a = positions[Int(aIdx)]
            let b = positions[Int(bIdx)]
            let c = positions[Int(cIdx)]

            area += 0.5 * simd_length(simd_cross(b - a, c - a))
            signedVol += simd_dot(a, simd_cross(b, c)) / 6.0

            let pairs: [(UInt32, UInt32)] = [(aIdx, bIdx), (bIdx, cIdx), (cIdx, aIdx)]
            for (u, v) in pairs {
                let lo = min(u, v)
                let hi = max(u, v)
                let key = (UInt64(lo) << 32) | UInt64(hi)
                edgeCounts[key, default: 0] += 1
            }
        }

        var boundary = 0
        var nonManifold = 0
        for count in edgeCounts.values {
            if count == 1 { boundary += 1 }
            else if count > 2 { nonManifold += 1 }
        }

        return TopologyStats(
            boundaryEdges: boundary,
            nonManifoldEdges: nonManifold,
            surfaceAreaCm2: area * 10_000,
            volumeCm3: abs(signedVol) * 1_000_000
        )
    }

    func makeSCNGeometry(mode: RenderMode = .clay) -> SCNGeometry {
        let verts = positions.map { SCNVector3($0.x, $0.y, $0.z) }
        let norms = vertexNormals()
        let scnNorms = norms.map { SCNVector3($0.x, $0.y, $0.z) }

        var sources = [
            SCNGeometrySource(vertices: verts),
            SCNGeometrySource(normals: scnNorms)
        ]

        if mode == .color, let colors, colors.count == positions.count {
            let rgba = colors.flatMap { [max(0, min(1, $0.x)), max(0, min(1, $0.y)), max(0, min(1, $0.z)), 1.0] }
            let cData = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
            let cSource = SCNGeometrySource(
                data: cData,
                semantic: .color,
                vectorCount: positions.count,
                usesFloatComponents: true,
                componentsPerVector: 4,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<Float>.size * 4
            )
            sources.append(cSource)
        } else if mode == .normals {
            let rgba = norms.flatMap { [0.5 + 0.5 * $0.x, 0.5 + 0.5 * $0.y, 0.5 + 0.5 * $0.z, 1.0] }
            let cData = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
            let cSource = SCNGeometrySource(
                data: cData,
                semantic: .color,
                vectorCount: positions.count,
                usesFloatComponents: true,
                componentsPerVector: 4,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<Float>.size * 4
            )
            sources.append(cSource)
        }

        let iData = indices.withUnsafeBufferPointer { Data(buffer: $0) }
        let element = SCNGeometryElement(
            data: iData,
            primitiveType: .triangles,
            primitiveCount: triangleCount,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: sources, elements: [element])
        let material = SCNMaterial()
        material.isDoubleSided = true

        switch mode {
        case .clay:
            material.lightingModel = .physicallyBased
            material.diffuse.contents = UIColor(red: 0.78, green: 0.80, blue: 0.83, alpha: 1)
            material.roughness.contents = 0.62
            material.metalness.contents = 0.04
        case .color:
            material.lightingModel = .physicallyBased
            material.diffuse.contents = hasColors ? UIColor.white : UIColor(white: 0.78, alpha: 1)
            material.roughness.contents = 0.72
            material.metalness.contents = 0.0
        case .normals:
            material.lightingModel = .constant
            material.diffuse.contents = UIColor.white
        case .wireframe:
            material.lightingModel = .physicallyBased
            material.diffuse.contents = UIColor(red: 0.25, green: 0.45, blue: 0.72, alpha: 1)
            material.roughness.contents = 0.5
        }

        geometry.materials = [material]
        return geometry
    }
}

/// Impostazioni di ritaglio geometrico e semantico (ARKit classification).
struct CropSettings {
    var center: SIMD3<Float>?
    var shape: CropShape = .sphere
    var radius: Float = 0.40
    var boxHalfExtents: SIMD3<Float> = SIMD3<Float>(0.35, 0.35, 0.35)
    var floorCutEnabled: Bool = false
    var floorCutMm: Float = 20
    var excludeFloorClass: Bool = false
    var excludeWallClass: Bool = false
    var excludeCeilingClass: Bool = false
}

/// Parametri di post-elaborazione ad alta precisione per CAD / stampa 3D.
struct ProcessingOptions: Equatable {
    var weldToleranceMm: Float = 0.4
    var taubinIterations: Int = 6
    var removeIslands: Bool = true
    var islandFraction: Float = 0.04
    var fillSmallHoles: Bool = true
    var maxHoleEdges: Int = 18
    var autoLevelFloor: Bool = false
    var decimateRatio: Float = 1.0
    var scaleFactor: Float = 1.0
}
