import Foundation
import simd

struct ProjectMeta: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var folderName: String
    var date: Date
    var vertexCount: Int
    var triangleCount: Int
    var sizeX: Float
    var sizeY: Float
    var sizeZ: Float
    var profile: ScanProfile?
    var voxelSizeMm: Float?
    var isWatertight: Bool?
}

enum StoreError: LocalizedError {
    case corruptFile
    var errorDescription: String? { "Il file della scansione è danneggiato." }
}

@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var projects: [ProjectMeta] = []

    let root: URL
    private let meshFileName = "mesh.osm"
    private let metaFileName = "meta.json"

    private var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted]
        return e
    }
    private var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    init() {
        root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        reload()
    }

    func folderURL(_ meta: ProjectMeta) -> URL {
        root.appendingPathComponent(meta.folderName, isDirectory: true)
    }

    func reload() {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var list: [ProjectMeta] = []
        for d in dirs {
            let metaURL = d.appendingPathComponent(metaFileName)
            if let data = try? Data(contentsOf: metaURL),
               let meta = try? decoder.decode(ProjectMeta.self, from: data) {
                list.append(meta)
            }
        }
        projects = list.sorted { $0.date > $1.date }
    }

    func save(mesh: ScanMesh, name: String, profile: ScanProfile? = nil) throws -> ProjectMeta {
        let id = UUID()
        let folderName = "\(sanitizedFileName(name))-\(id.uuidString.prefix(6))"
        let size = mesh.size
        let topo = mesh.topologyStats()
        let meta = ProjectMeta(
            id: id,
            name: name,
            folderName: folderName,
            date: Date(),
            vertexCount: mesh.vertexCount,
            triangleCount: mesh.triangleCount,
            sizeX: size.x,
            sizeY: size.y,
            sizeZ: size.z,
            profile: profile,
            voxelSizeMm: profile.map { $0.voxelSize * 1000 },
            isWatertight: topo.isWatertight
        )

        let folder = folderURL(meta)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encodeMesh(mesh).write(to: folder.appendingPathComponent(meshFileName), options: .atomic)
        try encoder.encode(meta).write(to: folder.appendingPathComponent(metaFileName), options: .atomic)

        reload()
        return meta
    }

    func update(meta: ProjectMeta, mesh: ScanMesh) throws -> ProjectMeta {
        var m = meta
        let size = mesh.size
        let topo = mesh.topologyStats()
        m.vertexCount = mesh.vertexCount
        m.triangleCount = mesh.triangleCount
        m.sizeX = size.x
        m.sizeY = size.y
        m.sizeZ = size.z
        m.isWatertight = topo.isWatertight
        let folder = folderURL(m)
        try encodeMesh(mesh).write(to: folder.appendingPathComponent(meshFileName), options: .atomic)
        try encoder.encode(m).write(to: folder.appendingPathComponent(metaFileName), options: .atomic)
        reload()
        return m
    }

    func rename(_ meta: ProjectMeta, to newName: String) throws -> ProjectMeta {
        var m = meta
        m.name = newName
        try encoder.encode(m).write(to: folderURL(m).appendingPathComponent(metaFileName), options: .atomic)
        reload()
        return m
    }

    func delete(_ meta: ProjectMeta) {
        try? FileManager.default.removeItem(at: folderURL(meta))
        reload()
    }

    func loadMesh(_ meta: ProjectMeta) throws -> ScanMesh {
        let data = try Data(contentsOf: folderURL(meta).appendingPathComponent(meshFileName))
        return try decodeMesh(data)
    }

    // MARK: Formato binario OSM2 (compatibile in lettura con OSM1)
    // OSM2: "OSM2" | u32 vertici | u32 indici | u8 hasColors | pos f32x3 | idx u32 | optional col f32x3

    private func encodeMesh(_ mesh: ScanMesh) -> Data {
        let hasColors = mesh.hasColors
        var data = Data("OSM2".utf8)
        data.reserveCapacity(13 + mesh.vertexCount * (hasColors ? 24 : 12) + mesh.indices.count * 4)

        var vc = UInt32(mesh.vertexCount).littleEndian
        var ic = UInt32(mesh.indices.count).littleEndian
        var flag: UInt8 = hasColors ? 1 : 0
        withUnsafeBytes(of: &vc) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &ic) { data.append(contentsOf: $0) }
        data.append(flag)

        var flatPos = [Float]()
        flatPos.reserveCapacity(mesh.vertexCount * 3)
        for p in mesh.positions { flatPos.append(p.x); flatPos.append(p.y); flatPos.append(p.z) }
        flatPos.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        mesh.indices.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }

        if hasColors, let colors = mesh.colors {
            var flatCol = [Float]()
            flatCol.reserveCapacity(colors.count * 3)
            for c in colors { flatCol.append(c.x); flatCol.append(c.y); flatCol.append(c.z) }
            flatCol.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        }
        return data
    }

    private func decodeMesh(_ data: Data) throws -> ScanMesh {
        guard data.count >= 12 else { throw StoreError.corruptFile }
        let magic = String(data: data.prefix(4), encoding: .utf8)

        if magic == "OSM1" {
            let vCount = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
            let iCount = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) })
            let vBytes = vCount * 12
            let iBytes = iCount * 4
            guard data.count >= 12 + vBytes + iBytes else { throw StoreError.corruptFile }

            var flat = [Float](repeating: 0, count: vCount * 3)
            flat.withUnsafeMutableBytes { _ = data.copyBytes(to: $0, from: 12..<(12 + vBytes)) }
            var indices = [UInt32](repeating: 0, count: iCount)
            indices.withUnsafeMutableBytes { _ = data.copyBytes(to: $0, from: (12 + vBytes)..<(12 + vBytes + iBytes)) }

            var positions = [SIMD3<Float>]()
            positions.reserveCapacity(vCount)
            for i in 0..<vCount {
                positions.append(SIMD3<Float>(flat[3 * i], flat[3 * i + 1], flat[3 * i + 2]))
            }
            return ScanMesh(positions: positions, indices: indices, colors: nil)
        }

        guard magic == "OSM2", data.count >= 13 else { throw StoreError.corruptFile }
        let vCount = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
        let iCount = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) })
        let hasColors = data[12] == 1
        let vBytes = vCount * 12
        let iBytes = iCount * 4
        let cBytes = hasColors ? vCount * 12 : 0
        guard data.count >= 13 + vBytes + iBytes + cBytes else { throw StoreError.corruptFile }

        var flatPos = [Float](repeating: 0, count: vCount * 3)
        flatPos.withUnsafeMutableBytes { _ = data.copyBytes(to: $0, from: 13..<(13 + vBytes)) }
        var indices = [UInt32](repeating: 0, count: iCount)
        indices.withUnsafeMutableBytes { _ = data.copyBytes(to: $0, from: (13 + vBytes)..<(13 + vBytes + iBytes)) }

        var positions = [SIMD3<Float>]()
        positions.reserveCapacity(vCount)
        for i in 0..<vCount {
            positions.append(SIMD3<Float>(flatPos[3 * i], flatPos[3 * i + 1], flatPos[3 * i + 2]))
        }

        var colors: [SIMD3<Float>]? = nil
        if hasColors {
            let start = 13 + vBytes + iBytes
            var flatCol = [Float](repeating: 0, count: vCount * 3)
            flatCol.withUnsafeMutableBytes { _ = data.copyBytes(to: $0, from: start..<(start + cBytes)) }
            var cols = [SIMD3<Float>]()
            cols.reserveCapacity(vCount)
            for i in 0..<vCount {
                cols.append(SIMD3<Float>(flatCol[3 * i], flatCol[3 * i + 1], flatCol[3 * i + 2]))
            }
            colors = cols
        }

        return ScanMesh(positions: positions, indices: indices, colors: colors)
    }
}
