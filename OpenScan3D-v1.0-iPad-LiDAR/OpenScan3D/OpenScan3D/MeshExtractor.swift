import ARKit
import simd

/// Estrae la mesh dagli ARMeshAnchor di ARKit (modalità Rapida o fallback)
/// supportando il filtro semantico per classe (pavimento, pareti, soffitto).
enum MeshExtractor {

    static func extract(from anchors: [ARMeshAnchor], crop: CropSettings = CropSettings()) -> RawMesh {
        var out = RawMesh(profile: .fastLiveMesh, integratedFrames: anchors.count)

        for anchor in anchors {
            let g = anchor.geometry
            let t = anchor.transform
            let vCount = g.vertices.count
            guard vCount > 0, g.faces.count > 0 else { continue }

            let vPtr = g.vertices.buffer.contents().advanced(by: g.vertices.offset)
            let vStride = g.vertices.stride
            let nPtr = g.normals.buffer.contents().advanced(by: g.normals.offset)
            let nStride = g.normals.stride

            let classSource = g.classification
            let cPtr = classSource?.buffer.contents().advanced(by: classSource?.offset ?? 0)
            let cStride = classSource?.stride ?? 1

            var worldPos = [SIMD3<Float>]()
            var worldNrm = [SIMD3<Float>]()
            worldPos.reserveCapacity(vCount)
            worldNrm.reserveCapacity(vCount)

            for i in 0..<vCount {
                let p = vPtr.advanced(by: i * vStride).assumingMemoryBound(to: Float.self)
                let w = t * SIMD4<Float>(p[0], p[1], p[2], 1)
                worldPos.append(SIMD3<Float>(w.x, w.y, w.z))

                let n = nPtr.advanced(by: i * nStride).assumingMemoryBound(to: Float.self)
                let wn = t * SIMD4<Float>(n[0], n[1], n[2], 0)
                worldNrm.append(SIMD3<Float>(wn.x, wn.y, wn.z))
            }

            let base = UInt32(out.positions.count)
            out.positions.append(contentsOf: worldPos)

            let fPtr = g.faces.buffer.contents()
            let bpi = g.faces.bytesPerIndex
            let fCount = g.faces.count
            out.indices.reserveCapacity(out.indices.count + fCount * 3)

            func index(_ n: Int) -> Int {
                let off = n * bpi
                if bpi == 2 {
                    return Int(fPtr.load(fromByteOffset: off, as: UInt16.self))
                }
                return Int(fPtr.load(fromByteOffset: off, as: UInt32.self))
            }

            func classification(ofFace f: Int) -> ARMeshClassification {
                guard let cPtr else { return .none }
                let raw = cPtr.load(fromByteOffset: f * cStride, as: UInt8.self)
                return ARMeshClassification(rawValue: Int(raw)) ?? .none
            }

            for f in 0..<fCount {
                let cls = classification(ofFace: f)
                if crop.excludeFloorClass && cls == .floor { continue }
                if crop.excludeWallClass && cls == .wall { continue }
                if crop.excludeCeilingClass && cls == .ceiling { continue }

                let i0 = index(3 * f)
                var i1 = index(3 * f + 1)
                var i2 = index(3 * f + 2)
                guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }

                let fn = simd_cross(worldPos[i1] - worldPos[i0], worldPos[i2] - worldPos[i0])
                let ref = worldNrm[i0] + worldNrm[i1] + worldNrm[i2]
                if simd_dot(fn, ref) < 0 { swap(&i1, &i2) }

                out.indices.append(base + UInt32(i0))
                out.indices.append(base + UInt32(i1))
                out.indices.append(base + UInt32(i2))
            }
        }
        return out
    }
}
