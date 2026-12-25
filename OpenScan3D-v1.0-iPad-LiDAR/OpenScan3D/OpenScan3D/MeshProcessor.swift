import Foundation
import simd

/// Pipeline di elaborazione geometrica ad alta precisione:
/// 1. Ritaglio (sfera o scatola) + taglio piano d'appoggio al millimetro
/// 2. Saldatura vertici con MEDIA pesata delle posizioni e dei colori RGB
/// 3. Rimozione triangoli degeneri e isole scollegate (Union-Find)
/// 4. Auto-livellamento del piano d'appoggio (RANSAC)
/// 5. Smoothing di Taubin (λ|μ) per rimuovere il rumore LiDAR senza restringere le quote
/// 6. Chiusura automatica piccoli buchi
/// 7. Decimazione tramite vertex clustering (opzionale per scansioni molto grandi)
/// 8. Calibrazione scala esatta
enum MeshProcessor {

    static func process(_ raw: RawMesh,
                        crop: CropSettings,
                        options: ProcessingOptions = ProcessingOptions()) -> ScanMesh {
        guard !raw.indices.isEmpty else {
            return ScanMesh(positions: [], indices: [], colors: nil)
        }

        let hasColors = raw.colors?.count == raw.positions.count
        let weldTolMeters = max(0.0001, options.weldToleranceMm / 1000.0)
        let invScale = 1.0 / weldTolMeters

        var sumPos: [SIMD3<Float>] = []
        var sumCol: [SIMD3<Float>] = []
        var counts: [Float] = []
        var lookup: [SIMD3<Int32>: UInt32] = [:]
        lookup.reserveCapacity(raw.positions.count / 2)

        func vertexID(_ p: SIMD3<Float>, _ c: SIMD3<Float>) -> UInt32 {
            let key = SIMD3<Int32>(
                Int32((p.x * invScale).rounded()),
                Int32((p.y * invScale).rounded()),
                Int32((p.z * invScale).rounded())
            )
            if let id = lookup[key] {
                let idx = Int(id)
                sumPos[idx] += p
                if hasColors { sumCol[idx] += c }
                counts[idx] += 1
                return id
            }
            let id = UInt32(sumPos.count)
            sumPos.append(p)
            if hasColors { sumCol.append(c) }
            counts.append(1)
            lookup[key] = id
            return id
        }

        let r2 = crop.radius * crop.radius
        let floorY = (crop.center?.y ?? 0) - crop.floorCutMm / 1000.0
        var indices: [UInt32] = []
        indices.reserveCapacity(raw.indices.count)

        for t in 0..<raw.triangleCount {
            let ra = Int(raw.indices[3 * t])
            let rb = Int(raw.indices[3 * t + 1])
            let rc = Int(raw.indices[3 * t + 2])
            let a = raw.positions[ra]
            let b = raw.positions[rb]
            let c = raw.positions[rc]

            if let center = crop.center {
                let centroid = (a + b + c) / 3
                let rel = centroid - center
                if crop.shape == .sphere {
                    if simd_length_squared(rel) > r2 { continue }
                } else {
                    if abs(rel.x) > crop.boxHalfExtents.x ||
                        abs(rel.y) > crop.boxHalfExtents.y ||
                        abs(rel.z) > crop.boxHalfExtents.z {
                        continue
                    }
                }
                if crop.floorCutEnabled && centroid.y < floorY { continue }
            }

            let ca = hasColors ? raw.colors![ra] : .zero
            let cb = hasColors ? raw.colors![rb] : .zero
            let cc = hasColors ? raw.colors![rc] : .zero

            let ia = vertexID(a, ca)
            let ib = vertexID(b, cb)
            let ic = vertexID(c, cc)
            if ia == ib || ib == ic || ia == ic { continue }
            indices.append(ia)
            indices.append(ib)
            indices.append(ic)
        }

        guard !indices.isEmpty else {
            return ScanMesh(positions: [], indices: [], colors: nil)
        }

        var positions = zip(sumPos, counts).map { $0 / $1 }
        var colors: [SIMD3<Float>]? = hasColors ? zip(sumCol, counts).map { $0 / $1 } : nil

        // 3. Rimozione isole scollegate
        if options.removeIslands {
            let filtered = removeSmallIslands(positions: positions, indices: indices, colors: colors, minFraction: options.islandFraction)
            positions = filtered.positions
            indices = filtered.indices
            colors = filtered.colors
        }

        guard !indices.isEmpty else {
            return ScanMesh(positions: [], indices: [], colors: nil)
        }

        // 4. Smoothing di Taubin (preserva il volume e le dimensioni reali)
        if options.taubinIterations > 0 {
            positions = taubinSmooth(positions: positions, indices: indices, iterations: options.taubinIterations)
        }

        // 5. Chiusura piccoli buchi
        if options.fillSmallHoles {
            let filled = fillBoundaryHoles(positions: positions, indices: indices, colors: colors, maxEdges: options.maxHoleEdges)
            positions = filled.positions
            indices = filled.indices
            colors = filled.colors
        }

        // 6. Auto-livellamento del piano d'appoggio (RANSAC)
        if options.autoLevelFloor {
            positions = autoLevel(positions: positions, indices: indices)
        }

        // 7. Decimazione opzionale tramite vertex clustering
        if options.decimateRatio < 0.98 && options.decimateRatio >= 0.1 {
            let dec = decimate(positions: positions, indices: indices, colors: colors, ratio: options.decimateRatio)
            positions = dec.positions
            indices = dec.indices
            colors = dec.colors
        }

        // 8. Applicazione fattore di calibrazione scala
        if abs(options.scaleFactor - 1.0) > 1e-5 {
            let s = options.scaleFactor
            positions = positions.map { $0 * s }
        }

        return ScanMesh(positions: positions, indices: indices, colors: colors)
    }

    // MARK: Isole scollegate (Union-Find)

    private static func removeSmallIslands(positions: [SIMD3<Float>],
                                           indices: [UInt32],
                                           colors: [SIMD3<Float>]?,
                                           minFraction: Float) -> (positions: [SIMD3<Float>], indices: [UInt32], colors: [SIMD3<Float>]?) {
        var parent = [Int](0..<positions.count)

        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x {
                parent[x] = parent[parent[x]]
                x = parent[x]
            }
            return x
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }

        let triCount = indices.count / 3
        for t in 0..<triCount {
            let a = Int(indices[3 * t])
            let b = Int(indices[3 * t + 1])
            let c = Int(indices[3 * t + 2])
            union(a, b)
            union(b, c)
        }

        var counts: [Int: Int] = [:]
        for t in 0..<triCount {
            counts[find(Int(indices[3 * t])), default: 0] += 1
        }
        let maxCount = counts.values.max() ?? 0
        let threshold = max(1, Int(Float(maxCount) * minFraction))

        var remap = [Int32](repeating: -1, count: positions.count)
        var newPos: [SIMD3<Float>] = []
        var newCol: [SIMD3<Float>] = []
        var newIdx: [UInt32] = []
        newIdx.reserveCapacity(indices.count)

        for t in 0..<triCount {
            let a = Int(indices[3 * t])
            let b = Int(indices[3 * t + 1])
            let c = Int(indices[3 * t + 2])
            guard (counts[find(a)] ?? 0) >= threshold else { continue }
            for v in [a, b, c] {
                if remap[v] < 0 {
                    remap[v] = Int32(newPos.count)
                    newPos.append(positions[v])
                    if let colors { newCol.append(colors[v]) }
                }
                newIdx.append(UInt32(remap[v]))
            }
        }
        return (newPos, newIdx, colors != nil ? newCol : nil)
    }

    // MARK: Smoothing di Taubin (λ = 0.50, μ = -0.53)

    private static func taubinSmooth(positions: [SIMD3<Float>],
                                     indices: [UInt32],
                                     iterations: Int) -> [SIMD3<Float>] {
        let count = positions.count
        guard count > 0, !indices.isEmpty else { return positions }

        var neighbors = [Set<Int>](repeating: [], count: count)
        let tris = indices.count / 3
        for t in 0..<tris {
            let a = Int(indices[3 * t])
            let b = Int(indices[3 * t + 1])
            let c = Int(indices[3 * t + 2])
            neighbors[a].insert(b); neighbors[a].insert(c)
            neighbors[b].insert(a); neighbors[b].insert(c)
            neighbors[c].insert(a); neighbors[c].insert(b)
        }

        // Identifica i vertici di bordo e li mantiene fissi per evitare deformazione dei bordi aperti.
        var directedEdges = Set<UInt64>()
        directedEdges.reserveCapacity(indices.count)
        for t in 0..<tris {
            let a = indices[3 * t], b = indices[3 * t + 1], c = indices[3 * t + 2]
            directedEdges.insert((UInt64(a) << 32) | UInt64(b))
            directedEdges.insert((UInt64(b) << 32) | UInt64(c))
            directedEdges.insert((UInt64(c) << 32) | UInt64(a))
        }
        var isBoundary = [Bool](repeating: false, count: count)
        for t in 0..<tris {
            let pairs: [(UInt32, UInt32)] = [
                (indices[3 * t], indices[3 * t + 1]),
                (indices[3 * t + 1], indices[3 * t + 2]),
                (indices[3 * t + 2], indices[3 * t])
            ]
            for (u, v) in pairs {
                let opp = (UInt64(v) << 32) | UInt64(u)
                if !directedEdges.contains(opp) {
                    isBoundary[Int(u)] = true
                    isBoundary[Int(v)] = true
                }
            }
        }

        func pass(_ src: [SIMD3<Float>], factor: Float) -> [SIMD3<Float>] {
            var dst = src
            for i in 0..<count {
                if isBoundary[i] || neighbors[i].isEmpty { continue }
                var avg = SIMD3<Float>.zero
                for n in neighbors[i] { avg += src[n] }
                avg /= Float(neighbors[i].count)
                dst[i] = src[i] + (avg - src[i]) * factor
            }
            return dst
        }

        var current = positions
        for _ in 0..<iterations {
            current = pass(current, factor: 0.50)
            current = pass(current, factor: -0.53)
        }
        return current
    }

    // MARK: Chiusura automatica piccoli buchi

    private static func fillBoundaryHoles(positions: [SIMD3<Float>],
                                          indices: [UInt32],
                                          colors: [SIMD3<Float>]?,
                                          maxEdges: Int) -> (positions: [SIMD3<Float>], indices: [UInt32], colors: [SIMD3<Float>]?) {
        let tris = indices.count / 3
        guard tris > 0 else { return (positions, indices, colors) }

        var directedEdges = Set<UInt64>()
        directedEdges.reserveCapacity(indices.count)
        for t in 0..<tris {
            let a = indices[3 * t], b = indices[3 * t + 1], c = indices[3 * t + 2]
            directedEdges.insert((UInt64(a) << 32) | UInt64(b))
            directedEdges.insert((UInt64(b) << 32) | UInt64(c))
            directedEdges.insert((UInt64(c) << 32) | UInt64(a))
        }

        // Un buco ha half-edge opposti (v -> u) mancanti.
        var nextOnHole: [UInt32: UInt32] = [:]
        for t in 0..<tris {
            let pairs: [(UInt32, UInt32)] = [
                (indices[3 * t], indices[3 * t + 1]),
                (indices[3 * t + 1], indices[3 * t + 2]),
                (indices[3 * t + 2], indices[3 * t])
            ]
            for (u, v) in pairs {
                let opp = (UInt64(v) << 32) | UInt64(u)
                if !directedEdges.contains(opp) {
                    nextOnHole[v] = u
                }
            }
        }

        var outPos = positions
        var outIdx = indices
        var outCol = colors
        var visited = Set<UInt32>()

        for start in nextOnHole.keys {
            if visited.contains(start) { continue }
            var loop: [UInt32] = []
            var cur: UInt32? = start
            while let node = cur, !visited.contains(node), loop.count <= maxEdges + 1 {
                visited.insert(node)
                loop.append(node)
                cur = nextOnHole[node]
                if cur == start { break }
            }
            guard cur == start, loop.count >= 3, loop.count <= maxEdges else { continue }

            var center = SIMD3<Float>.zero
            var centerCol = SIMD3<Float>.zero
            for v in loop {
                center += outPos[Int(v)]
                if let outCol { centerCol += outCol[Int(v)] }
            }
            center /= Float(loop.count)
            let cIdx = UInt32(outPos.count)
            outPos.append(center)
            if outCol != nil { outCol!.append(centerCol / Float(loop.count)) }

            for i in 0..<loop.count {
                let a = loop[i]
                let b = loop[(i + 1) % loop.count]
                outIdx.append(contentsOf: [a, b, cIdx])
            }
        }

        return (outPos, outIdx, outCol)
    }

    // MARK: Auto-livellamento del piano d'appoggio (RANSAC)

    private static func autoLevel(positions: [SIMD3<Float>], indices: [UInt32]) -> [SIMD3<Float>] {
        guard positions.count >= 30 else { return positions }
        let mesh = ScanMesh(positions: positions, indices: indices)
        let norms = mesh.vertexNormals()
        guard let bounds = mesh.bounds else { return positions }
        let yThreshold = bounds.min.y + (bounds.max.y - bounds.min.y) * 0.25

        // Seleziona candidati vicini alla base con normale orientata verso l'alto.
        var candidates: [SIMD3<Float>] = []
        candidates.reserveCapacity(positions.count / 4)
        for i in 0..<positions.count where positions[i].y <= yThreshold && norms[i].y > 0.72 {
            candidates.append(positions[i])
        }
        guard candidates.count >= 20 else { return positions }

        var bestNormal = SIMD3<Float>(0, 1, 0)
        var bestInliers = 0
        let tol: Float = 0.006 // 6 mm

        let step = max(1, candidates.count / 80)
        var rng: UInt64 = 0x5EED1234
        func randIndex(_ maxVal: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(maxVal))
        }

        for _ in 0..<120 {
            let p0 = candidates[randIndex(candidates.count)]
            let p1 = candidates[randIndex(candidates.count)]
            let p2 = candidates[randIndex(candidates.count)]
            var n = simd_cross(p1 - p0, p2 - p0)
            let len = simd_length(n)
            guard len > 1e-5 else { continue }
            n /= len
            if n.y < 0 { n = -n }
            guard n.y > 0.80 else { continue }

            var inliers = 0
            for i in Swift.stride(from: 0, to: candidates.count, by: step) {
                if abs(simd_dot(candidates[i] - p0, n)) < tol {
                    inliers += 1
                }
            }
            if inliers > bestInliers {
                bestInliers = inliers
                bestNormal = n
            }
        }

        let target = SIMD3<Float>(0, 1, 0)
        let q = simd_quatf(from: simd_normalize(bestNormal), to: target)
        return positions.map { q.act($0) }
    }

    // MARK: Decimazione (Vertex Clustering)

    private static func decimate(positions: [SIMD3<Float>],
                                 indices: [UInt32],
                                 colors: [SIMD3<Float>]?,
                                 ratio: Float) -> (positions: [SIMD3<Float>], indices: [UInt32], colors: [SIMD3<Float>]?) {
        guard let b = ScanMesh(positions: positions, indices: indices).bounds else {
            return (positions, indices, colors)
        }
        let diag = max(0.01, simd_length(b.max - b.min))
        let cellCount = max(12.0, pow(Float(positions.count) * ratio, 1.0 / 2.2) * 3.2)
        let cellSize = diag / cellCount
        let invCell = 1.0 / cellSize

        var sumPos: [SIMD3<Float>] = []
        var sumCol: [SIMD3<Float>] = []
        var counts: [Float] = []
        var map: [SIMD3<Int32>: UInt32] = [:]
        var remap = [UInt32](repeating: 0, count: positions.count)

        for i in 0..<positions.count {
            let p = positions[i]
            let key = SIMD3<Int32>(
                Int32((p.x * invCell).rounded()),
                Int32((p.y * invCell).rounded()),
                Int32((p.z * invCell).rounded())
            )
            if let existing = map[key] {
                let idx = Int(existing)
                sumPos[idx] += p
                if let colors { sumCol[idx] += colors[i] }
                counts[idx] += 1
                remap[i] = existing
            } else {
                let id = UInt32(sumPos.count)
                sumPos.append(p)
                if let colors { sumCol.append(colors[i]) }
                counts.append(1)
                map[key] = id
                remap[i] = id
            }
        }

        var outIdx: [UInt32] = []
        outIdx.reserveCapacity(indices.count)
        let tris = indices.count / 3
        for t in 0..<tris {
            let a = remap[Int(indices[3 * t])]
            let b = remap[Int(indices[3 * t + 1])]
            let c = remap[Int(indices[3 * t + 2])]
            if a == b || b == c || a == c { continue }
            outIdx.append(contentsOf: [a, b, c])
        }

        let outPos = zip(sumPos, counts).map { $0 / $1 }
        let outCol: [SIMD3<Float>]? = colors != nil ? zip(sumCol, counts).map { $0 / $1 } : nil
        return (outPos, outIdx, outCol)
    }
}
