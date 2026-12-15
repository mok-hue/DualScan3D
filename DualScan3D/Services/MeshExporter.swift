import Foundation
import UIKit
import ARKit
import SceneKit
import ModelIO
import SceneKit.ModelIO
import simd

struct RawMeshData: Sendable {
    var vertices: [SIMD3<Float>]
    var normals: [SIMD3<Float>]
    var colors: [SIMD3<Float>]? // RGB 0...1
    var indices: [UInt32]

    var vertexCount: Int { vertices.count }
    var triangleCount: Int { indices.count / 3 }
    var isEmpty: Bool { vertices.isEmpty || indices.count < 3 }

    var boundingBox: (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard let first = vertices.first else {
            return (.zero, .zero)
        }
        var minP = first
        var maxP = first
        for v in vertices {
            minP = simd_min(minP, v)
            maxP = simd_max(maxP, v)
        }
        return (minP, maxP)
    }

    var dimensions: ScanDimensions {
        guard !vertices.isEmpty else {
            return ScanDimensions(widthMeters: 0, heightMeters: 0, depthMeters: 0)
        }
        let bb = boundingBox
        let size = bb.max - bb.min
        return ScanDimensions(
            widthMeters: max(0, size.x),
            heightMeters: max(0, size.y),
            depthMeters: max(0, size.z)
        )
    }

    mutating func centerAtOrigin() {
        guard !vertices.isEmpty else { return }
        let bb = boundingBox
        let center = (bb.min + bb.max) * 0.5
        for i in vertices.indices {
            vertices[i] -= center
        }
    }

    mutating func computeSmoothNormalsIfNeeded(force: Bool = false) {
        if !force && normals.count == vertices.count { return }
        var accum = [SIMD3<Float>](repeating: .zero, count: vertices.count)
        let triCount = indices.count / 3
        for t in 0..<triCount {
            let i0 = Int(indices[t * 3])
            let i1 = Int(indices[t * 3 + 1])
            let i2 = Int(indices[t * 3 + 2])
            guard i0 < vertices.count, i1 < vertices.count, i2 < vertices.count else { continue }
            let e1 = vertices[i1] - vertices[i0]
            let e2 = vertices[i2] - vertices[i0]
            let n = simd_cross(e1, e2)
            accum[i0] += n
            accum[i1] += n
            accum[i2] += n
        }
        normals = accum.map { n in
            let len = simd_length(n)
            return len > 1e-7 ? (n / len) : SIMD3<Float>(0, 0, 1)
        }
    }
}

struct ExportedFilesResult {
    let usdzFileName: String
    let stlFileName: String
    let objFileName: String
    let plyFileName: String
    let vertexCount: Int
    let triangleCount: Int
    let dimensions: ScanDimensions
}

enum MeshExporterError: LocalizedError {
    case emptyMesh
    case usdzExportFailed
    case modelLoadFailed

    var errorDescription: String? {
        switch self {
        case .emptyMesh: return "Сетка пуста — недостаточно данных для экспорта."
        case .usdzExportFailed: return "Не удалось записать файл USDZ."
        case .modelLoadFailed: return "Не удалось загрузить 3D-модель для конвертации."
        }
    }
}

enum MeshExporter {
    // MARK: - Extract from ARMeshAnchor (LiDAR)
    static func extractMesh(
        from anchors: [ARMeshAnchor],
        maxDistanceMeters: Float? = nil,
        referenceOrigin: SIMD3<Float> = .zero
    ) -> RawMeshData {
        var allVertices: [SIMD3<Float>] = []
        var allNormals: [SIMD3<Float>] = []
        var allIndices: [UInt32] = []

        for anchor in anchors {
            let geometry = anchor.geometry
            let vSource = geometry.vertices
            let nSource = geometry.normals
            let faces = geometry.faces

            let vCount = vSource.count
            let fCount = faces.count
            guard vCount > 0, fCount > 0 else { continue }

            let transform = anchor.transform
            let rot = simd_float3x3(
                SIMD3<Float>(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z),
                SIMD3<Float>(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z),
                SIMD3<Float>(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
            )

            let vBasePtr = vSource.buffer.contents()
            let nBasePtr = nSource.buffer.contents()
            let fBasePtr = faces.buffer.contents()

            var localVertices = [SIMD3<Float>]()
            localVertices.reserveCapacity(vCount)
            var localNormals = [SIMD3<Float>]()
            localNormals.reserveCapacity(vCount)

            for i in 0..<vCount {
                let vPtr = vBasePtr.advanced(by: vSource.offset + i * vSource.stride)
                let localV = vPtr.assumingMemoryBound(to: SIMD3<Float>.self).pointee
                let world4 = transform * SIMD4<Float>(localV.x, localV.y, localV.z, 1.0)
                localVertices.append(SIMD3<Float>(world4.x, world4.y, world4.z))

                if i < nSource.count {
                    let nPtr = nBasePtr.advanced(by: nSource.offset + i * nSource.stride)
                    let localN = nPtr.assumingMemoryBound(to: SIMD3<Float>.self).pointee
                    let wn = rot * localN
                    let len = simd_length(wn)
                    localNormals.append(len > 1e-6 ? wn / len : SIMD3<Float>(0, 1, 0))
                } else {
                    localNormals.append(SIMD3<Float>(0, 1, 0))
                }
            }

            let perPrim = faces.indexCountPerPrimitive
            let bpi = faces.bytesPerIndex
            guard perPrim == 3 else { continue }

            var remap = [Int32](repeating: -1, count: vCount)

            func readIndex(_ flatIdx: Int) -> Int {
                let ptr = fBasePtr.advanced(by: flatIdx * bpi)
                if bpi == 4 {
                    return Int(ptr.assumingMemoryBound(to: UInt32.self).pointee)
                } else if bpi == 2 {
                    return Int(ptr.assumingMemoryBound(to: UInt16.self).pointee)
                } else {
                    return Int(ptr.assumingMemoryBound(to: UInt8.self).pointee)
                }
            }

            for f in 0..<fCount {
                let i0 = readIndex(f * 3)
                let i1 = readIndex(f * 3 + 1)
                let i2 = readIndex(f * 3 + 2)
                guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }

                if let maxDist = maxDistanceMeters {
                    let p0 = localVertices[i0]
                    let p1 = localVertices[i1]
                    let p2 = localVertices[i2]
                    let centroid = (p0 + p1 + p2) / 3.0
                    if simd_distance(centroid, referenceOrigin) > maxDist {
                        continue
                    }
                }

                for idx in [i0, i1, i2] {
                    if remap[idx] == -1 {
                        remap[idx] = Int32(allVertices.count)
                        allVertices.append(localVertices[idx])
                        allNormals.append(localNormals[idx])
                    }
                    allIndices.append(UInt32(remap[idx]))
                }
            }
        }

        var mesh = RawMeshData(vertices: allVertices, normals: allNormals, colors: nil, indices: allIndices)
        mesh.centerAtOrigin()
        mesh.computeSmoothNormalsIfNeeded()
        return mesh
    }

    // MARK: - Extract from USDZ / OBJ / STL file
    static func extractMesh(fromModelURL url: URL) -> RawMeshData? {
        let scene: SCNScene
        if let loaded = try? SCNScene(url: url, options: nil) {
            scene = loaded
        } else {
            let asset = MDLAsset(url: url)
            asset.loadTextures()
            scene = SCNScene(mdlAsset: asset)
        }

        var allVertices: [SIMD3<Float>] = []
        var allIndices: [UInt32] = []

        scene.rootNode.enumerateChildNodes { node, _ in
            guard let geometry = node.geometry,
                  let vertexSource = geometry.sources(for: .vertex).first else { return }

            let vCount = vertexSource.vectorCount
            guard vCount > 0 else { return }

            let baseVertexIndex = UInt32(allVertices.count)
            let worldTransform = node.simdWorldTransform

            vertexSource.data.withUnsafeBytes { rawBytes in
                guard let basePtr = rawBytes.baseAddress else { return }
                let stride = vertexSource.dataStride
                let offset = vertexSource.dataOffset
                let bpc = vertexSource.bytesPerComponent

                for i in 0..<vCount {
                    let elemPtr = basePtr.advanced(by: offset + i * stride)
                    let localV: SIMD3<Float>
                    if bpc == 4 {
                        let x = elemPtr.loadUnaligned(fromByteOffset: 0, as: Float.self)
                        let y = elemPtr.loadUnaligned(fromByteOffset: 4, as: Float.self)
                        let z = elemPtr.loadUnaligned(fromByteOffset: 8, as: Float.self)
                        localV = SIMD3<Float>(x, y, z)
                    } else if bpc == 8 {
                        let x = Float(elemPtr.loadUnaligned(fromByteOffset: 0, as: Double.self))
                        let y = Float(elemPtr.loadUnaligned(fromByteOffset: 8, as: Double.self))
                        let z = Float(elemPtr.loadUnaligned(fromByteOffset: 16, as: Double.self))
                        localV = SIMD3<Float>(x, y, z)
                    } else {
                        localV = .zero
                    }
                    let world4 = worldTransform * SIMD4<Float>(localV.x, localV.y, localV.z, 1.0)
                    allVertices.append(SIMD3<Float>(world4.x, world4.y, world4.z))
                }
            }

            for element in geometry.elements {
                let bpi = element.bytesPerIndex
                let primCount = element.primitiveCount
                guard primCount > 0, bpi > 0 else { continue }

                element.data.withUnsafeBytes { rawIdx in
                    guard let ptr = rawIdx.baseAddress else { return }

                    func idxAt(_ pos: Int) -> UInt32 {
                        let p = ptr.advanced(by: pos * bpi)
                        switch bpi {
                        case 4: return p.loadUnaligned(as: UInt32.self)
                        case 2: return UInt32(p.loadUnaligned(as: UInt16.self))
                        default: return UInt32(p.loadUnaligned(as: UInt8.self))
                        }
                    }

                    switch element.primitiveType {
                    case .triangles:
                        let totalIdx = primCount * 3
                        guard totalIdx * bpi <= rawIdx.count else { break }
                        for t in 0..<primCount {
                            let a = idxAt(t * 3)
                            let b = idxAt(t * 3 + 1)
                            let c = idxAt(t * 3 + 2)
                            if Int(a) < vCount && Int(b) < vCount && Int(c) < vCount {
                                allIndices.append(baseVertexIndex + a)
                                allIndices.append(baseVertexIndex + b)
                                allIndices.append(baseVertexIndex + c)
                            }
                        }
                    case .triangleStrip:
                        let totalIdx = primCount + 2
                        guard totalIdx * bpi <= rawIdx.count else { break }
                        for t in 0..<primCount {
                            let a = idxAt(t)
                            let b = idxAt(t + 1)
                            let c = idxAt(t + 2)
                            if Int(a) < vCount && Int(b) < vCount && Int(c) < vCount {
                                if t % 2 == 0 {
                                    allIndices.append(baseVertexIndex + a)
                                    allIndices.append(baseVertexIndex + b)
                                    allIndices.append(baseVertexIndex + c)
                                } else {
                                    allIndices.append(baseVertexIndex + b)
                                    allIndices.append(baseVertexIndex + a)
                                    allIndices.append(baseVertexIndex + c)
                                }
                            }
                        }
                    default:
                        break
                    }
                }
            }
        }

        guard !allVertices.isEmpty, allIndices.count >= 3 else { return nil }
        var mesh = RawMeshData(vertices: allVertices, normals: [], colors: nil, indices: allIndices)
        mesh.computeSmoothNormalsIfNeeded(force: true)
        return mesh
    }

    static func measureModel(at url: URL) -> (dimensions: ScanDimensions, vertices: Int, triangles: Int)? {
        if let mesh = extractMesh(fromModelURL: url) {
            return (mesh.dimensions, mesh.vertexCount, mesh.triangleCount)
        }
        return nil
    }

    // MARK: - Build SCNScene from RawMeshData
    static func buildSCNScene(from mesh: RawMeshData) -> SCNScene {
        var prepared = mesh
        prepared.computeSmoothNormalsIfNeeded()

        var packedVerts: [Float] = []
        packedVerts.reserveCapacity(prepared.vertices.count * 3)
        for v in prepared.vertices {
            packedVerts.append(v.x)
            packedVerts.append(v.y)
            packedVerts.append(v.z)
        }

        var packedNorms: [Float] = []
        packedNorms.reserveCapacity(prepared.normals.count * 3)
        for n in prepared.normals {
            packedNorms.append(n.x)
            packedNorms.append(n.y)
            packedNorms.append(n.z)
        }

        let vData = packedVerts.withUnsafeBufferPointer { Data(buffer: $0) }
        let nData = packedNorms.withUnsafeBufferPointer { Data(buffer: $0) }

        let vSource = SCNGeometrySource(
            data: vData,
            semantic: .vertex,
            vectorCount: prepared.vertices.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )

        let nSource = SCNGeometrySource(
            data: nData,
            semantic: .normal,
            vectorCount: prepared.normals.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )

        var sources = [vSource, nSource]

        if let colors = prepared.colors, colors.count == prepared.vertices.count {
            var packedColors: [Float] = []
            packedColors.reserveCapacity(colors.count * 3)
            for c in colors {
                packedColors.append(c.x)
                packedColors.append(c.y)
                packedColors.append(c.z)
            }
            let cData = packedColors.withUnsafeBufferPointer { Data(buffer: $0) }
            let cSource = SCNGeometrySource(
                data: cData,
                semantic: .color,
                vectorCount: colors.count,
                usesFloatComponents: true,
                componentsPerVector: 3,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<Float>.size * 3
            )
            sources.append(cSource)
        }

        let idxData = prepared.indices.withUnsafeBufferPointer { Data(buffer: $0) }
        let element = SCNGeometryElement(
            data: idxData,
            primitiveType: .triangles,
            primitiveCount: prepared.triangleCount,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: sources, elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = (prepared.colors != nil) ? UIColor.white : UIColor(white: 0.78, alpha: 1.0)
        material.roughness.contents = NSNumber(value: 0.55)
        material.metalness.contents = NSNumber(value: 0.08)
        material.isDoubleSided = true
        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        let scene = SCNScene()
        scene.rootNode.addChildNode(node)
        return scene
    }

    // MARK: - Write USDZ (Native SceneKit -> QuickLook & AR Ready!)
    static func writeUSDZ(mesh: RawMeshData, to destinationURL: URL) throws {
        guard !mesh.isEmpty else { throw MeshExporterError.emptyMesh }
        let scene = buildSCNScene(from: mesh)

        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("export_\(UUID().uuidString).usdz")
        if fm.fileExists(atPath: tempURL.path) {
            try? fm.removeItem(at: tempURL)
        }

        let success = scene.write(to: tempURL, options: nil, delegate: nil, progressHandler: nil)
        guard success, fm.fileExists(atPath: tempURL.path) else {
            throw MeshExporterError.usdzExportFailed
        }

        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tempURL, to: destinationURL)
    }

    // MARK: - Write Binary STL (supports mm x1000 or m x1)
    static func writeBinarySTL(mesh: RawMeshData, to url: URL, scale: Float = 1000.0) throws {
        guard !mesh.isEmpty else { throw MeshExporterError.emptyMesh }

        let triCount = mesh.triangleCount
        var data = Data(capacity: 84 + triCount * 50)

        var header = "DualScan3D Binary STL (scale=\(Int(scale)))".data(using: .ascii) ?? Data()
        if header.count < 80 {
            header.append(Data(count: 80 - header.count))
        } else if header.count > 80 {
            header = header.prefix(80)
        }
        data.append(header)

        var countLE = UInt32(triCount).littleEndian
        Swift.withUnsafeBytes(of: &countLE) { data.append(contentsOf: $0) }

        func appendFloatLE(_ value: Float) {
            var bits = value.bitPattern.littleEndian
            Swift.withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }

        for t in 0..<triCount {
            let i0 = Int(mesh.indices[t * 3])
            let i1 = Int(mesh.indices[t * 3 + 1])
            let i2 = Int(mesh.indices[t * 3 + 2])
            guard i0 < mesh.vertices.count, i1 < mesh.vertices.count, i2 < mesh.vertices.count else { continue }

            let v0 = mesh.vertices[i0] * scale
            let v1 = mesh.vertices[i1] * scale
            let v2 = mesh.vertices[i2] * scale

            let rawN = simd_cross(v1 - v0, v2 - v0)
            let len = simd_length(rawN)
            let n = len > 1e-7 ? rawN / len : SIMD3<Float>(0, 0, 1)

            appendFloatLE(n.x); appendFloatLE(n.y); appendFloatLE(n.z)
            appendFloatLE(v0.x); appendFloatLE(v0.y); appendFloatLE(v0.z)
            appendFloatLE(v1.x); appendFloatLE(v1.y); appendFloatLE(v1.z)
            appendFloatLE(v2.x); appendFloatLE(v2.y); appendFloatLE(v2.z)

            var attr: UInt16 = 0
            Swift.withUnsafeBytes(of: &attr) { data.append(contentsOf: $0) }
        }

        try data.write(to: url, options: .atomic)
    }

    // MARK: - Write OBJ (with optional vertex colors & normals)
    static func writeOBJ(mesh: RawMeshData, to url: URL, scale: Float = 1.0) throws {
        guard !mesh.isEmpty else { throw MeshExporterError.emptyMesh }

        var prepared = mesh
        prepared.computeSmoothNormalsIfNeeded()

        var lines: [String] = []
        lines.reserveCapacity(prepared.vertices.count * 2 + prepared.triangleCount + 4)
        lines.append("# DualScan3D OBJ Export (scale=\(scale))")
        lines.append("o DualScan3D_Mesh")

        if let colors = prepared.colors, colors.count == prepared.vertices.count {
            for i in 0..<prepared.vertices.count {
                let v = prepared.vertices[i] * scale
                let c = colors[i]
                lines.append(String(format: "v %.6f %.6f %.6f %.4f %.4f %.4f", v.x, v.y, v.z, c.x, c.y, c.z))
            }
        } else {
            for vRaw in prepared.vertices {
                let v = vRaw * scale
                lines.append(String(format: "v %.6f %.6f %.6f", v.x, v.y, v.z))
            }
        }

        for n in prepared.normals {
            lines.append(String(format: "vn %.5f %.5f %.5f", n.x, n.y, n.z))
        }

        for t in 0..<prepared.triangleCount {
            let a = prepared.indices[t * 3] + 1
            let b = prepared.indices[t * 3 + 1] + 1
            let c = prepared.indices[t * 3 + 2] + 1
            lines.append("f \(a)//\(a) \(b)//\(b) \(c)//\(c)")
        }

        let output = lines.joined(separator: "\n")
        try output.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Write PLY (ASCII with normals & RGB colors)
    static func writePLY(mesh: RawMeshData, to url: URL, scale: Float = 1.0) throws {
        guard !mesh.isEmpty else { throw MeshExporterError.emptyMesh }

        var prepared = mesh
        prepared.computeSmoothNormalsIfNeeded()
        let hasColor = (prepared.colors?.count == prepared.vertices.count)

        var lines: [String] = []
        lines.reserveCapacity(prepared.vertices.count + prepared.triangleCount + 16)
        lines.append("ply")
        lines.append("format ascii 1.0")
        lines.append("comment Generated by DualScan3D")
        lines.append("element vertex \(prepared.vertices.count)")
        lines.append("property float x")
        lines.append("property float y")
        lines.append("property float z")
        lines.append("property float nx")
        lines.append("property float ny")
        lines.append("property float nz")
        if hasColor {
            lines.append("property uchar red")
            lines.append("property uchar green")
            lines.append("property uchar blue")
        }
        lines.append("element face \(prepared.triangleCount)")
        lines.append("property list uchar int vertex_indices")
        lines.append("end_header")

        for i in 0..<prepared.vertices.count {
            let v = prepared.vertices[i] * scale
            let n = prepared.normals[i]
            if hasColor, let c = prepared.colors?[i] {
                let r = Int(max(0, min(255, (c.x * 255).rounded())))
                let g = Int(max(0, min(255, (c.y * 255).rounded())))
                let b = Int(max(0, min(255, (c.z * 255).rounded())))
                lines.append(String(format: "%.6f %.6f %.6f %.5f %.5f %.5f %d %d %d", v.x, v.y, v.z, n.x, n.y, n.z, r, g, b))
            } else {
                lines.append(String(format: "%.6f %.6f %.6f %.5f %.5f %.5f", v.x, v.y, v.z, n.x, n.y, n.z))
            }
        }

        for t in 0..<prepared.triangleCount {
            let a = prepared.indices[t * 3]
            let b = prepared.indices[t * 3 + 1]
            let c = prepared.indices[t * 3 + 2]
            lines.append("3 \(a) \(b) \(c)")
        }

        let output = lines.joined(separator: "\n")
        try output.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Export All 4 Formats Together
    static func exportAllFormats(
        mesh: RawMeshData,
        baseName: String,
        directory: URL,
        stlScale: Float = 1000.0
    ) throws -> ExportedFilesResult {
        guard !mesh.isEmpty else { throw MeshExporterError.emptyMesh }

        let usdzName = "\(baseName).usdz"
        let stlName = "\(baseName)_mm.stl"
        let objName = "\(baseName).obj"
        let plyName = "\(baseName).ply"

        try writeUSDZ(mesh: mesh, to: directory.appendingPathComponent(usdzName))
        try writeBinarySTL(mesh: mesh, to: directory.appendingPathComponent(stlName), scale: stlScale)
        try writeOBJ(mesh: mesh, to: directory.appendingPathComponent(objName), scale: 1.0)
        try writePLY(mesh: mesh, to: directory.appendingPathComponent(plyName), scale: 1.0)

        return ExportedFilesResult(
            usdzFileName: usdzName,
            stlFileName: stlName,
            objFileName: objName,
            plyFileName: plyName,
            vertexCount: mesh.vertexCount,
            triangleCount: mesh.triangleCount,
            dimensions: mesh.dimensions
        )
    }
}
