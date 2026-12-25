import ARKit
import CoreVideo
import Foundation
import simd

/// Motore di fusione volumetrica TSDF (Truncated Signed Distance Field) multi-frame
/// ottimizzato per il sensore LiDAR di iPad Pro (iOS 17+).
///
/// Integra centinaia di depth map `smoothedSceneDepth` pesate per confidenza e angolo
/// di incidenza con filtro bilaterale edge-preserving e campionamento colore RGB,
/// poi estrae la superficie isovalore 0 tramite Surface Nets sub-voxel.
final class DepthFusionEngine {

    struct Stats {
        var integratedFrames: Int = 0
        var activeBlocks: Int = 0
        var activeVoxels: Int = 0
    }

    private struct Voxel {
        var tsdf: Float = 1.0
        var weight: Float = 0.0
        var r: Float = 0.78
        var g: Float = 0.80
        var b: Float = 0.83
    }

    private static let blockSize = 8
    private static let blockVolume = 512 // 8 * 8 * 8

    private final class VoxelBlock {
        var voxels = [Voxel](repeating: Voxel(), count: DepthFusionEngine.blockVolume)
    }

    private let lock = NSLock()
    private var blocks: [SIMD3<Int32>: VoxelBlock] = [:]
    private var profile: ScanProfile
    private var voxelSize: Float
    private var truncDist: Float
    private let maxWeight: Float = 48.0
    private let maxBlocks: Int = 48_000 // protezione memoria (~24M voxel attivi max)

    private var lastCameraTransform: simd_float4x4?
    private var integratedFrames = 0

    init(profile: ScanProfile) {
        self.profile = profile
        self.voxelSize = profile.voxelSize
        self.truncDist = profile.voxelSize * 3.0
    }

    func reset(profile: ScanProfile) {
        lock.lock()
        defer { lock.unlock() }
        self.profile = profile
        self.voxelSize = profile.voxelSize
        self.truncDist = profile.voxelSize * 3.0
        self.blocks.removeAll(keepingCapacity: true)
        self.lastCameraTransform = nil
        self.integratedFrames = 0
    }

    func currentStats() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        return Stats(
            integratedFrames: integratedFrames,
            activeBlocks: blocks.count,
            activeVoxels: blocks.count * Self.blockVolume
        )
    }

    /// Determina se il frame merita di essere integrato (evita rumore statico e blur).
    func shouldIntegrate(frame: ARFrame, crop: CropSettings) -> Bool {
        guard profile.usesTSDF else { return false }
        guard case .normal = frame.camera.trackingState else { return false }

        let t = frame.camera.transform
        lock.lock()
        let prev = lastCameraTransform
        let count = integratedFrames
        lock.unlock()

        if count == 0 { return true }
        guard let last = prev else { return true }

        let p0 = SIMD3<Float>(last.columns.3.x, last.columns.3.y, last.columns.3.z)
        let p1 = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let moved = simd_length(p1 - p0)

        let f0 = -SIMD3<Float>(last.columns.2.x, last.columns.2.y, last.columns.2.z)
        let f1 = -SIMD3<Float>(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        let dot = max(-1.0, min(1.0, simd_dot(simd_normalize(f0), simd_normalize(f1))))
        let angle = acos(dot)

        return moved >= profile.keyframeTranslation || angle >= profile.keyframeRotationRad
    }

    /// Integra un frame LiDAR (depth + confidence + RGB) nel volume TSDF.
    func integrate(frame: ARFrame, crop: CropSettings) {
        guard profile.usesTSDF else { return }
        guard let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth else { return }

        let depthBuffer = depthData.depthMap
        let confBuffer = depthData.confidenceMap
        let imageBuffer = frame.capturedImage

        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }
        if let confBuffer {
            CVPixelBufferLockBaseAddress(confBuffer, .readOnly)
        }
        defer {
            if let confBuffer {
                CVPixelBufferUnlockBaseAddress(confBuffer, .readOnly)
            }
        }
        CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }

        let dWidth = CVPixelBufferGetWidth(depthBuffer)
        let dHeight = CVPixelBufferGetHeight(depthBuffer)
        let dBytesPerRow = CVPixelBufferGetBytesPerRow(depthBuffer)
        guard let dBase = CVPixelBufferGetBaseAddress(depthBuffer) else { return }

        let cBytesPerRow = confBuffer.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
        let cBase = confBuffer.flatMap { CVPixelBufferGetBaseAddress($0) }

        // Intrinsics scalate dalla risoluzione immagine alla depth map.
        let imgRes = frame.camera.imageResolution
        let sx = Float(dWidth) / Float(max(1, imgRes.width))
        let sy = Float(dHeight) / Float(max(1, imgRes.height))
        let K = frame.camera.intrinsics
        let fx = K.columns.0.x * sx
        let fy = K.columns.1.y * sy
        let cx = K.columns.2.x * sx
        let cy = K.columns.2.y * sy

        // Trasformazione camera->mondo in coordinate ARKit (Y up, -Z forward).
        let camToWorld = frame.camera.transform
        let stride = profile.pixelStride
        let minD = profile.minDepth
        let maxD = profile.maxDepth
        let minConf = profile.minConfidence
        let vSize = self.voxelSize
        let tDist = self.truncDist

        // Campionamento colore RGB da YCbCr Bi-Planar.
        let yPlane = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 0)
        let uvPlane = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 1)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 0)
        let uvRow = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 1)
        let imgW = CVPixelBufferGetWidth(imageBuffer)
        let imgH = CVPixelBufferGetHeight(imageBuffer)

        func rawDepth(_ x: Int, _ y: Int) -> Float {
            let ptr = dBase.advanced(by: y * dBytesPerRow).assumingMemoryBound(to: Float32.self)
            return ptr[x]
        }

        // Filtro bilaterale 3x3 edge-preserving sulla profondità.
        func bilateralDepth(_ x: Int, _ y: Int, centerD: Float) -> Float {
            guard x > 0, y > 0, x < dWidth - 1, y < dHeight - 1 else { return centerD }
            let sigmaRange = max(0.012, vSize * 3.0)
            let invTwoSigmaR2 = 0.5 / (sigmaRange * sigmaRange)
            var sumW: Float = 1.0
            var sumD: Float = centerD
            for dy in -1...1 {
                for dx in -1...1 where !(dx == 0 && dy == 0) {
                    let nd = rawDepth(x + dx, y + dy)
                    if nd <= minD || nd >= maxD || !nd.isFinite { continue }
                    let diff = nd - centerD
                    let wSpace: Float = (dx == 0 || dy == 0) ? 0.65 : 0.40
                    let wRange = exp(-(diff * diff) * invTwoSigmaR2)
                    let w = wSpace * wRange
                    sumW += w
                    sumD += nd * w
                }
            }
            return sumD / sumW
        }

        func sampleRGB(uNorm: Float, vNorm: Float) -> SIMD3<Float> {
            guard let yPlane, let uvPlane else { return SIMD3<Float>(0.78, 0.80, 0.83) }
            let px = max(0, min(imgW - 1, Int(uNorm * Float(imgW - 1))))
            let py = max(0, min(imgH - 1, Int(vNorm * Float(imgH - 1))))
            let yVal = Float(yPlane.load(fromByteOffset: py * yRow + px, as: UInt8.self)) / 255.0
            let uvOffset = (py / 2) * uvRow + (px / 2) * 2
            let cb = Float(uvPlane.load(fromByteOffset: uvOffset, as: UInt8.self)) / 255.0 - 0.5
            let cr = Float(uvPlane.load(fromByteOffset: uvOffset + 1, as: UInt8.self)) / 255.0 - 0.5
            let r = max(0, min(1, yVal + 1.402 * cr))
            let g = max(0, min(1, yVal - 0.344136 * cb - 0.714136 * cr))
            let b = max(0, min(1, yVal + 1.772 * cb))
            return SIMD3<Float>(r, g, b)
        }

        let cropCenter = crop.center
        let cropR2 = (crop.radius + tDist * 2) * (crop.radius + tDist * 2)
        let cropBox = crop.boxHalfExtents + SIMD3<Float>(repeating: tDist * 2)
        let floorLimitY = crop.center.map { $0.y - crop.floorCutMm / 1000.0 - tDist }

        // Pre-calcola punti da integrare fuori dal lock.
        struct Sample {
            let coord: SIMD3<Int32>
            let tsdf: Float
            let weight: Float
            let color: SIMD3<Float>
        }

        let worldOrigin = SIMD3<Float>(camToWorld.columns.3.x, camToWorld.columns.3.y, camToWorld.columns.3.z)
        var updates: [Sample] = []
        updates.reserveCapacity((dWidth / stride) * (dHeight / stride) * 3)

        for y in Swift.stride(from: 1, to: dHeight - 1, by: stride) {
            let vNorm = Float(y) / Float(max(1, dHeight - 1))
            for x in Swift.stride(from: 1, to: dWidth - 1, by: stride) {
                if let cBase {
                    let conf = cBase.load(fromByteOffset: y * cBytesPerRow + x, as: UInt8.self)
                    if conf < minConf { continue }
                }

                let d0 = rawDepth(x, y)
                if d0 < minD || d0 > maxD || !d0.isFinite { continue }

                let d = bilateralDepth(x, y, centerD: d0)

                // Direzione raggio in camera space (ARKit guarda lungo -Z).
                let rayX = (Float(x) - cx) / fx
                let rayY = -(Float(y) - cy) / fy
                let rayCam = SIMD3<Float>(rayX, rayY, -1.0)
                let rayLen = simd_length(rayCam)
                let dirCam = rayCam / rayLen

                // Profondità lungo il raggio (distanza euclidea camera -> superficie).
                let surfaceDist = d * rayLen
                let dirW4 = camToWorld * SIMD4<Float>(dirCam.x, dirCam.y, dirCam.z, 0)
                let dirW = SIMD3<Float>(dirW4.x, dirW4.y, dirW4.z)

                let hitWorld = worldOrigin + dirW * surfaceDist

                // Scarta subito ciò che è fuori dal volume di ritaglio attivo (enorme risparmio RAM).
                if let c = cropCenter {
                    let rel = hitWorld - c
                    if crop.shape == .sphere {
                        if simd_length_squared(rel) > cropR2 { continue }
                    } else {
                        if abs(rel.x) > cropBox.x || abs(rel.y) > cropBox.y || abs(rel.z) > cropBox.z { continue }
                    }
                    if crop.floorCutEnabled, let fyLim = floorLimitY, hitWorld.y < fyLim { continue }
                }

                // Peso inversamente proporzionale alla distanza (il LiDAR è più preciso vicino).
                let distWeight = max(0.25, min(2.5, 1.0 / (d * d + 0.15)))
                let confBoost: Float = (cBase != nil) ? (cBase!.load(fromByteOffset: y * cBytesPerRow + x, as: UInt8.self) == 2 ? 1.0 : 0.45) : 0.7
                let wSample = distWeight * confBoost

                let uNorm = Float(x) / Float(max(1, dWidth - 1))
                let rgb = sampleRGB(uNorm: uNorm, vNorm: vNorm)

                // Integra la banda troncata [-tDist, +tDist] lungo il raggio.
                let stepCount = 3
                let stepDist = tDist / Float(stepCount)
                for s in -stepCount...stepCount {
                    let signedDist = -Float(s) * stepDist // + davanti alla superficie, - dietro
                    let pWorld = hitWorld + dirW * (Float(s) * stepDist)
                    let gx = Int32((pWorld.x / vSize).rounded(.toNearestOrAwayFromZero))
                    let gy = Int32((pWorld.y / vSize).rounded(.toNearestOrAwayFromZero))
                    let gz = Int32((pWorld.z / vSize).rounded(.toNearestOrAwayFromZero))
                    let tsdfVal = max(-1.0, min(1.0, signedDist / tDist))
                    updates.append(Sample(
                        coord: SIMD3<Int32>(gx, gy, gz),
                        tsdf: tsdfVal,
                        weight: wSample,
                        color: rgb
                    ))
                }
            }
        }

        guard !updates.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }

        for u in updates {
            let bx = floorDiv(u.coord.x, Int32(Self.blockSize))
            let by = floorDiv(u.coord.y, Int32(Self.blockSize))
            let bz = floorDiv(u.coord.z, Int32(Self.blockSize))
            let bKey = SIMD3<Int32>(bx, by, bz)

            let block: VoxelBlock
            if let existing = blocks[bKey] {
                block = existing
            } else {
                guard blocks.count < maxBlocks else { continue }
                let created = VoxelBlock()
                blocks[bKey] = created
                block = created
            }

            let lx = Int(u.coord.x - bx * Int32(Self.blockSize))
            let ly = Int(u.coord.y - by * Int32(Self.blockSize))
            let lz = Int(u.coord.z - bz * Int32(Self.blockSize))
            let idx = (lz * Self.blockSize + ly) * Self.blockSize + lx

            var v = block.voxels[idx]
            let newW = min(maxWeight, v.weight + u.weight)
            if newW > 0 {
                let alpha = u.weight / newW
                v.tsdf = v.tsdf * (1.0 - alpha) + u.tsdf * alpha
                v.r = v.r * (1.0 - alpha) + u.color.x * alpha
                v.g = v.g * (1.0 - alpha) + u.color.y * alpha
                v.b = v.b * (1.0 - alpha) + u.color.z * alpha
                v.weight = newW
                block.voxels[idx] = v
            }
        }

        lastCameraTransform = camToWorld
        integratedFrames += 1
    }

    /// Estrae una mesh pulita tramite Surface Nets duali con interpolazione lineare sub-voxel.
    func extractMesh() -> RawMesh {
        lock.lock()
        let snapshotBlocks = self.blocks
        let vSize = self.voxelSize
        let frames = self.integratedFrames
        let prof = self.profile
        lock.unlock()

        guard !snapshotBlocks.isEmpty else {
            return RawMesh(profile: prof, integratedFrames: frames)
        }

        func voxelAt(_ c: SIMD3<Int32>) -> Voxel? {
            let bx = floorDiv(c.x, Int32(Self.blockSize))
            let by = floorDiv(c.y, Int32(Self.blockSize))
            let bz = floorDiv(c.z, Int32(Self.blockSize))
            guard let block = snapshotBlocks[SIMD3<Int32>(bx, by, bz)] else { return nil }
            let lx = Int(c.x - bx * Int32(Self.blockSize))
            let ly = Int(c.y - by * Int32(Self.blockSize))
            let lz = Int(c.z - bz * Int32(Self.blockSize))
            let v = block.voxels[(lz * Self.blockSize + ly) * Self.blockSize + lx]
            return v.weight >= 0.45 ? v : nil
        }

        // Offset degli 8 vertici di una cella voxel e dei 12 spigoli.
        let cornerOffsets: [SIMD3<Int32>] = [
            SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0),
            SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(1, 1, 1), SIMD3(0, 1, 1)
        ]
        let edges: [(Int, Int)] = [
            (0,1), (1,2), (2,3), (3,0),
            (4,5), (5,6), (6,7), (7,4),
            (0,4), (1,5), (2,6), (3,7)
        ]

        var cellToVertex: [SIMD3<Int32>: UInt32] = [:]
        var positions: [SIMD3<Float>] = []
        var colors: [SIMD3<Float>] = []
        cellToVertex.reserveCapacity(snapshotBlocks.count * 24)
        positions.reserveCapacity(snapshotBlocks.count * 24)
        colors.reserveCapacity(snapshotBlocks.count * 24)

        // 1. Crea un vertice sub-voxel per ogni cella che attraversa lo zero.
        for (bKey, _) in snapshotBlocks {
            let base = bKey &* Int32(Self.blockSize)
            for lz in 0..<Self.blockSize {
                for ly in 0..<Self.blockSize {
                    for lx in 0..<Self.blockSize {
                        let cell = SIMD3<Int32>(base.x + Int32(lx), base.y + Int32(ly), base.z + Int32(lz))
                        var vals = [Float](repeating: 0, count: 8)
                        var cols = [SIMD3<Float>](repeating: .zero, count: 8)
                        var hasPos = false
                        var hasNeg = false
                        var complete = true

                        for ci in 0..<8 {
                            guard let v = voxelAt(cell &+ cornerOffsets[ci]) else {
                                complete = false
                                break
                            }
                            vals[ci] = v.tsdf
                            cols[ci] = SIMD3<Float>(v.r, v.g, v.b)
                            if v.tsdf >= 0 { hasPos = true } else { hasNeg = true }
                        }
                        guard complete, hasPos, hasNeg else { continue }

                        var sumPos = SIMD3<Float>.zero
                        var sumCol = SIMD3<Float>.zero
                        var crossings: Float = 0

                        for (a, b) in edges {
                            let da = vals[a]
                            let db = vals[b]
                            if (da < 0) == (db < 0) { continue }
                            let denom = da - db
                            let t = abs(denom) > 1e-6 ? max(0, min(1, da / denom)) : 0.5
                            let pa = SIMD3<Float>(Float(cornerOffsets[a].x), Float(cornerOffsets[a].y), Float(cornerOffsets[a].z))
                            let pb = SIMD3<Float>(Float(cornerOffsets[b].x), Float(cornerOffsets[b].y), Float(cornerOffsets[b].z))
                            sumPos += pa + (pb - pa) * t
                            sumCol += cols[a] + (cols[b] - cols[a]) * t
                            crossings += 1
                        }

                        guard crossings > 0 else { continue }
                        let localP = sumPos / crossings
                        let worldP = SIMD3<Float>(
                            (Float(cell.x) + localP.x) * vSize,
                            (Float(cell.y) + localP.y) * vSize,
                            (Float(cell.z) + localP.z) * vSize
                        )
                        let vID = UInt32(positions.count)
                        cellToVertex[cell] = vID
                        positions.append(worldP)
                        colors.append(sumCol / crossings)
                    }
                }
            }
        }

        // 2. Emette un quad (2 triangoli) per ogni spigolo con cambio di segno,
        //    orientato lungo il gradiente SDF (verso l'esterno).
        var indices: [UInt32] = []
        indices.reserveCapacity(positions.count * 6)

        func emitQuad(_ a: SIMD3<Int32>, _ b: SIMD3<Int32>, _ c: SIMD3<Int32>, _ d: SIMD3<Int32>, flip: Bool) {
            guard let i0 = cellToVertex[a],
                  let i1 = cellToVertex[b],
                  let i2 = cellToVertex[c],
                  let i3 = cellToVertex[d] else { return }
            if flip {
                indices.append(contentsOf: [i0, i2, i1, i0, i3, i2])
            } else {
                indices.append(contentsOf: [i0, i1, i2, i0, i2, i3])
            }
        }

        for (cell, _) in cellToVertex {
            guard let v0 = voxelAt(cell) else { continue }

            // Spigolo lungo +X
            if let vx = voxelAt(cell &+ SIMD3(1, 0, 0)), (v0.tsdf < 0) != (vx.tsdf < 0) {
                emitQuad(
                    cell &+ SIMD3(0, -1, -1),
                    cell &+ SIMD3(0, 0, -1),
                    cell &+ SIMD3(0, 0, 0),
                    cell &+ SIMD3(0, -1, 0),
                    flip: v0.tsdf > vx.tsdf
                )
            }
            // Spigolo lungo +Y
            if let vy = voxelAt(cell &+ SIMD3(0, 1, 0)), (v0.tsdf < 0) != (vy.tsdf < 0) {
                emitQuad(
                    cell &+ SIMD3(-1, 0, -1),
                    cell &+ SIMD3(-1, 0, 0),
                    cell &+ SIMD3(0, 0, 0),
                    cell &+ SIMD3(0, 0, -1),
                    flip: v0.tsdf > vy.tsdf
                )
            }
            // Spigolo lungo +Z
            if let vz = voxelAt(cell &+ SIMD3(0, 0, 1)), (v0.tsdf < 0) != (vz.tsdf < 0) {
                emitQuad(
                    cell &+ SIMD3(-1, -1, 0),
                    cell &+ SIMD3(0, -1, 0),
                    cell &+ SIMD3(0, 0, 0),
                    cell &+ SIMD3(-1, 0, 0),
                    flip: v0.tsdf > vz.tsdf
                )
            }
        }

        return RawMesh(
            positions: positions,
            indices: indices,
            colors: colors,
            profile: prof,
            integratedFrames: frames
        )
    }

    private func floorDiv(_ a: Int32, _ b: Int32) -> Int32 {
        let q = a / b
        let r = a % b
        return (r != 0 && ((r < 0) != (b < 0))) ? q - 1 : q
    }
}
