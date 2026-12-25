import Foundation
import simd
import ModelIO
import SceneKit

enum ExportFormat: String, CaseIterable, Identifiable {
    case stl, threemf, obj, ply, usdz
    var id: String { rawValue }
    var label: String {
        switch self {
        case .threemf: return "3MF"
        default: return rawValue.uppercased()
        }
    }
    var fileExtension: String {
        switch self {
        case .threemf: return "3mf"
        default: return rawValue
        }
    }
}

enum ExportUnit: String, CaseIterable, Identifiable {
    case mm, cm, m
    var id: String { rawValue }
    var label: String { rawValue }
    var scale: Float {
        switch self {
        case .mm: return 1000
        case .cm: return 100
        case .m: return 1
        }
    }
    var threeMFUnit: String {
        switch self {
        case .mm: return "millimeter"
        case .cm: return "centimeter"
        case .m: return "meter"
        }
    }
}

enum UpAxis: String, CaseIterable, Identifiable {
    case auto, z, y
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Automatico"
        case .z: return "Z alto (CAD / Stampa)"
        case .y: return "Y alto (Blender / AR)"
        }
    }
    func resolved(for format: ExportFormat) -> UpAxis {
        guard self == .auto else { return self }
        switch format {
        case .stl, .ply, .threemf: return .z
        case .obj, .usdz: return .y
        }
    }
}

enum ExportError: LocalizedError {
    case emptyMesh
    case usdzUnsupported
    var errorDescription: String? {
        switch self {
        case .emptyMesh: return "La mesh è vuota."
        case .usdzUnsupported: return "Esportazione USDZ non supportata su questo dispositivo."
        }
    }
}

private struct ByteWriter {
    var data = Data()
    init(capacity: Int = 256) { data.reserveCapacity(capacity) }

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) {
        var x = v.littleEndian
        withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
    }
    mutating func u32(_ v: UInt32) {
        var x = v.littleEndian
        withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
    }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
    mutating func vec(_ v: SIMD3<Float>) { f32(v.x); f32(v.y); f32(v.z) }
    mutating func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }
    mutating func dataBlock(_ d: Data) { data.append(d) }
}

/// Archiviatore ZIP minimale STORE (zero dipendenze) per generare file .3mf nativi.
private enum SimpleZip {
    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1 != 0) ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        for byte in data {
            c = crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFFFFFF
    }

    static func archive(entries: [(name: String, content: Data)]) -> Data {
        var out = ByteWriter()
        var central = ByteWriter()
        var offset: UInt32 = 0

        for entry in entries {
            let nameBytes = Array(entry.name.utf8)
            let crc = crc32(entry.content)
            let size = UInt32(entry.content.count)

            // Local file header
            out.u32(0x04034B50)
            out.u16(20) // version needed
            out.u16(0)  // flags
            out.u16(0)  // method STORE
            out.u16(0)  // mod time
            out.u16(0)  // mod date
            out.u32(crc)
            out.u32(size)
            out.u32(size)
            out.u16(UInt16(nameBytes.count))
            out.u16(0)  // extra len
            out.bytes(nameBytes)
            out.dataBlock(entry.content)

            // Central directory header
            central.u32(0x02014B50)
            central.u16(20) // version made by
            central.u16(20) // version needed
            central.u16(0)  // flags
            central.u16(0)  // method STORE
            central.u16(0)
            central.u16(0)
            central.u32(crc)
            central.u32(size)
            central.u32(size)
            central.u16(UInt16(nameBytes.count))
            central.u16(0)
            central.u16(0)
            central.u16(0)
            central.u16(0)
            central.u32(0)
            central.u32(offset)
            central.bytes(nameBytes)

            offset = UInt32(out.data.count)
        }

        let centralOffset = UInt32(out.data.count)
        let centralSize = UInt32(central.data.count)
        out.dataBlock(central.data)

        // End of central directory
        out.u32(0x06054B50)
        out.u16(0)
        out.u16(0)
        out.u16(UInt16(entries.count))
        out.u16(UInt16(entries.count))
        out.u32(centralSize)
        out.u32(centralOffset)
        out.u16(0)

        return out.data
    }
}

enum MeshExporter {

    static func export(mesh: ScanMesh,
                       format: ExportFormat,
                       unit: ExportUnit,
                       upAxis: UpAxis,
                       baseName: String,
                       folder: URL) throws -> URL {
        guard !mesh.isEmpty else { throw ExportError.emptyMesh }

        let url = folder
            .appendingPathComponent(sanitizedFileName(baseName))
            .appendingPathExtension(format.fileExtension)

        switch format {
        case .usdz:
            let m = prepared(mesh, unitScale: 1, upAxis: .y)
            try exportUSDZ(m, to: url)
        case .stl:
            let m = prepared(mesh, unitScale: unit.scale, upAxis: upAxis.resolved(for: format))
            try stl(m).write(to: url, options: .atomic)
        case .ply:
            let m = prepared(mesh, unitScale: unit.scale, upAxis: upAxis.resolved(for: format))
            try ply(m).write(to: url, options: .atomic)
        case .obj:
            let m = prepared(mesh, unitScale: unit.scale, upAxis: upAxis.resolved(for: format))
            try obj(m, unit: unit).write(to: url, atomically: true, encoding: .utf8)
        case .threemf:
            let m = prepared(mesh, unitScale: unit.scale, upAxis: upAxis.resolved(for: format))
            try threeMF(m, unit: unit, name: baseName).write(to: url, options: .atomic)
        }
        return url
    }

    static func prepared(_ mesh: ScanMesh, unitScale: Float, upAxis: UpAxis) -> ScanMesh {
        guard let b = mesh.bounds else { return mesh }
        let c = SIMD3<Float>((b.min.x + b.max.x) / 2, b.min.y, (b.min.z + b.max.z) / 2)
        var out = mesh
        out.positions = mesh.positions.map { p in
            var q = (p - c) * unitScale
            if upAxis == .z {
                q = SIMD3<Float>(q.x, -q.z, q.y)
            }
            return q
        }
        return out
    }

    // MARK: STL binario

    private static func stl(_ m: ScanMesh) -> Data {
        var w = ByteWriter(capacity: 84 + 50 * m.triangleCount)
        var header = [UInt8](repeating: 0, count: 80)
        let tag = Array("OpenScan 3D Pro - binary STL".utf8)
        header.replaceSubrange(0..<min(tag.count, 80), with: tag.prefix(80))
        w.bytes(header)
        w.u32(UInt32(m.triangleCount))

        for t in 0..<m.triangleCount {
            let a = m.positions[Int(m.indices[3 * t])]
            let b = m.positions[Int(m.indices[3 * t + 1])]
            let c = m.positions[Int(m.indices[3 * t + 2])]
            var n = simd_cross(b - a, c - a)
            let l = simd_length(n)
            n = l > 0 ? n / l : .zero
            w.vec(n); w.vec(a); w.vec(b); w.vec(c)
            w.u16(0)
        }
        return w.data
    }

    // MARK: PLY binario con normali e colori RGB

    private static func ply(_ m: ScanMesh) -> Data {
        let normals = m.vertexNormals()
        let hasColor = m.hasColors
        let colorProps = hasColor ? "property uchar red\nproperty uchar green\nproperty uchar blue\n" : ""
        let header = """
        ply
        format binary_little_endian 1.0
        comment OpenScan 3D Pro TSDF
        element vertex \(m.vertexCount)
        property float x
        property float y
        property float z
        property float nx
        property float ny
        property float nz
        \(colorProps)element face \(m.triangleCount)
        property list uchar uint vertex_indices
        end_header

        """
        let stride = hasColor ? 27 : 24
        var w = ByteWriter(capacity: header.utf8.count + m.vertexCount * stride + m.triangleCount * 13)
        w.bytes(Array(header.utf8))
        for i in 0..<m.vertexCount {
            w.vec(m.positions[i])
            w.vec(normals[i])
            if hasColor, let c = m.colors?[i] {
                w.u8(UInt8(max(0, min(255, Int((c.x * 255).rounded())))))
                w.u8(UInt8(max(0, min(255, Int((c.y * 255).rounded())))))
                w.u8(UInt8(max(0, min(255, Int((c.z * 255).rounded())))))
            }
        }
        for t in 0..<m.triangleCount {
            w.u8(3)
            w.u32(m.indices[3 * t])
            w.u32(m.indices[3 * t + 1])
            w.u32(m.indices[3 * t + 2])
        }
        return w.data
    }

    // MARK: OBJ con normali e colori RGB per vertice

    private static func obj(_ m: ScanMesh, unit: ExportUnit) -> String {
        let normals = m.vertexNormals()
        let hasColor = m.hasColors
        var s = "# OpenScan 3D Pro\n# unit: \(unit.label)\n"
        s.reserveCapacity(m.vertexCount * 68 + m.triangleCount * 32)
        if hasColor, let colors = m.colors {
            for i in 0..<m.vertexCount {
                let p = m.positions[i]
                let c = colors[i]
                s += String(format: "v %.5f %.5f %.5f %.4f %.4f %.4f\n", p.x, p.y, p.z, c.x, c.y, c.z)
            }
        } else {
            for p in m.positions {
                s += String(format: "v %.5f %.5f %.5f\n", p.x, p.y, p.z)
            }
        }
        for n in normals {
            s += String(format: "vn %.4f %.4f %.4f\n", n.x, n.y, n.z)
        }
        for t in 0..<m.triangleCount {
            let a = m.indices[3 * t] + 1
            let b = m.indices[3 * t + 1] + 1
            let c = m.indices[3 * t + 2] + 1
            s += "f \(a)//\(a) \(b)//\(b) \(c)//\(c)\n"
        }
        return s
    }

    // MARK: 3MF (Bambu Studio, PrusaSlicer, OrcaSlicer)

    private static func threeMF(_ m: ScanMesh, unit: ExportUnit, name: String) -> Data {
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/>
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Target="/3D/3dmodel.model" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/>
        </Relationships>
        """

        let escapedName = name
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")

        var model = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model unit="\(unit.threeMFUnit)" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
          <metadata name="Title">\(escapedName)</metadata>
          <metadata name="Application">OpenScan 3D Pro</metadata>
          <resources>
            <object id="1" type="model" name="\(escapedName)">
              <mesh>
                <vertices>

        """
        model.reserveCapacity(m.vertexCount * 42 + m.triangleCount * 36 + 512)
        for p in m.positions {
            model += String(format: "          <vertex x=\"%.4f\" y=\"%.4f\" z=\"%.4f\"/>\n", p.x, p.y, p.z)
        }
        model += "        </vertices>\n        <triangles>\n"
        for t in 0..<m.triangleCount {
            model += "          <triangle v1=\"\(m.indices[3 * t])\" v2=\"\(m.indices[3 * t + 1])\" v3=\"\(m.indices[3 * t + 2])\"/>\n"
        }
        model += """
                </triangles>
              </mesh>
            </object>
          </resources>
          <build>
            <item objectid="1"/>
          </build>
        </model>
        """

        return SimpleZip.archive(entries: [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rels.utf8)),
            ("3D/3dmodel.model", Data(model.utf8))
        ])
    }

    // MARK: USDZ

    private static func exportUSDZ(_ mesh: ScanMesh, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)

        if MDLAsset.canExportFileExtension("usdz") {
            var flat = [Float]()
            flat.reserveCapacity(mesh.positions.count * 3)
            for p in mesh.positions { flat.append(p.x); flat.append(p.y); flat.append(p.z) }

            let allocator = MDLMeshBufferDataAllocator()
            let vData = flat.withUnsafeBufferPointer { Data(buffer: $0) }
            let iData = mesh.indices.withUnsafeBufferPointer { Data(buffer: $0) }
            let vBuf = allocator.newBuffer(with: vData, type: .vertex)
            let iBuf = allocator.newBuffer(with: iData, type: .index)

            let submesh = MDLSubmesh(
                indexBuffer: iBuf,
                indexCount: mesh.indices.count,
                indexType: .uInt32,
                geometryType: .triangles,
                material: nil
            )
            let descriptor = MDLVertexDescriptor()
            descriptor.attributes[0] = MDLVertexAttribute(
                name: MDLVertexAttributePosition,
                format: .float3,
                offset: 0,
                bufferIndex: 0
            )
            descriptor.layouts[0] = MDLVertexBufferLayout(stride: 12)

            let mdlMesh = MDLMesh(
                vertexBuffer: vBuf,
                vertexCount: mesh.positions.count,
                descriptor: descriptor,
                submeshes: [submesh]
            )
            mdlMesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.5)

            let asset = MDLAsset()
            asset.add(mdlMesh)
            try asset.export(to: url)
            return
        }

        let scene = SCNScene()
        scene.rootNode.addChildNode(SCNNode(geometry: mesh.makeSCNGeometry()))
        guard scene.write(to: url, options: nil, delegate: nil, progressHandler: nil) else {
            throw ExportError.usdzUnsupported
        }
    }
}
