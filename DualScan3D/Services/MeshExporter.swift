import Foundation
import ARKit
import ModelIO
import simd

struct MeshExportResult {
    let objURL: URL
    let stlURL: URL
    let usdzURL: URL?
    let vertexCount: Int
    let faceCount: Int
}

enum MeshExporterError: LocalizedError {
    case emptyMesh
    case fileWriteFailed
    case conversionUnsupported

    var errorDescription: String? {
        switch self {
        case .emptyMesh:
            return "Сетка пуста. Проведите камерой вокруг объекта или комнаты, чтобы собрать 3D-поверхность."
        case .fileWriteFailed:
            return "Не удалось записать файлы 3D-модели на устройство."
        case .conversionUnsupported:
            return "Конвертация в этот формат не поддерживается на данном устройстве."
        }
    }
}

enum MeshExporter {
    static func exportMeshAnchors(
        _ anchors: [ARMeshAnchor],
        to directory: URL,
        baseName: String
    ) throws -> MeshExportResult {
        guard !anchors.isEmpty else {
            throw MeshExporterError.emptyMesh
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let objURL = directory.appendingPathComponent("\(baseName).obj")
        let stlURL = directory.appendingPathComponent("\(baseName).stl")
        let usdzURL = directory.appendingPathComponent("\(baseName).usdz")

        var allVertices: [SIMD3<Float>] = []
        var allTriangles: [(Int, Int, Int)] = []

        for anchor in anchors {
            let geometry = anchor.geometry
            let vertices = geometry.vertices
            let faces = geometry.faces
            let baseVertexIndex = allVertices.count

            let vertexBufferPtr = vertices.buffer.contents()
            allVertices.reserveCapacity(allVertices.count + vertices.count)

            for i in 0..<vertices.count {
                let ptr = vertexBufferPtr.advanced(by: vertices.offset + vertices.stride * i)
                let localPos = ptr.assumingMemoryBound(to: SIMD3<Float>.self).pointee
                let world4 = anchor.transform * SIMD4<Float>(localPos.x, localPos.y, localPos.z, 1.0)
                allVertices.append(SIMD3<Float>(world4.x, world4.y, world4.z))
            }

            let faceBufferPtr = faces.buffer.contents()
            let indicesPerFace = faces.indexCountPerPrimitive
            let bytesPerIndex = faces.bytesPerIndex

            guard indicesPerFace >= 3 else { continue }
            allTriangles.reserveCapacity(allTriangles.count + faces.count)

            for f in 0..<faces.count {
                var idxList: [Int] = []
                idxList.reserveCapacity(indicesPerFace)

                for k in 0..<indicesPerFace {
                    let byteOffset = (f * indicesPerFace + k) * bytesPerIndex
                    let localIdx: Int
                    if bytesPerIndex == 4 {
                        localIdx = Int(faceBufferPtr.advanced(by: byteOffset).assumingMemoryBound(to: UInt32.self).pointee)
                    } else {
                        localIdx = Int(faceBufferPtr.advanced(by: byteOffset).assumingMemoryBound(to: UInt16.self).pointee)
                    }
                    idxList.append(baseVertexIndex + localIdx)
                }

                for t in 1..<(idxList.count - 1) {
                    let i0 = idxList[0]
                    let i1 = idxList[t]
                    let i2 = idxList[t + 1]
                    if i0 < allVertices.count && i1 < allVertices.count && i2 < allVertices.count {
                        allTriangles.append((i0, i1, i2))
                    }
                }
            }
        }

        guard !allVertices.isEmpty, !allTriangles.isEmpty else {
            throw MeshExporterError.emptyMesh
        }

        try writeOBJ(vertices: allVertices, triangles: allTriangles, to: objURL)
        try writeBinarySTL(vertices: allVertices, triangles: allTriangles, to: stlURL)

        var finalUsdzURL: URL? = nil
        if MDLAsset.canExportFileExtension("usdz") {
            let asset = MDLAsset(url: objURL)
            do {
                try asset.export(to: usdzURL)
                if FileManager.default.fileExists(atPath: usdzURL.path) {
                    finalUsdzURL = usdzURL
                }
            } catch {
                finalUsdzURL = nil
            }
        }

        return MeshExportResult(
            objURL: objURL,
            stlURL: stlURL,
            usdzURL: finalUsdzURL,
            vertexCount: allVertices.count,
            faceCount: allTriangles.count
        )
    }

    private static func writeOBJ(
        vertices: [SIMD3<Float>],
        triangles: [(Int, Int, Int)],
        to url: URL
    ) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else {
            throw MeshExporterError.fileWriteFailed
        }
        defer { try? handle.close() }

        var buffer = "# DualScan3D LiDAR Mesh Export\n# Vertices: \(vertices.count), Triangles: \(triangles.count)\n"
        buffer.reserveCapacity(65_536)

        func flush() throws {
            if let data = buffer.data(using: .utf8), !data.isEmpty {
                try handle.write(contentsOf: data)
            }
            buffer.removeAll(keepingCapacity: true)
        }

        for v in vertices {
            buffer += "v \(v.x) \(v.y) \(v.z)\n"
            if buffer.utf8.count >= 60_000 {
                try flush()
            }
        }

        for (i0, i1, i2) in triangles {
            buffer += "f \(i0 + 1) \(i1 + 1) \(i2 + 1)\n"
            if buffer.utf8.count >= 60_000 {
                try flush()
            }
        }
        try flush()
    }

    private static func writeBinarySTL(
        vertices: [SIMD3<Float>],
        triangles: [(Int, Int, Int)],
        to url: URL
    ) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else {
            throw MeshExporterError.fileWriteFailed
        }
        defer { try? handle.close() }

        var header = Data(count: 80)
        let titleBytes = Array("DualScan3D Binary STL".utf8)
        header.replaceSubrange(0..<min(titleBytes.count, 80), with: titleBytes)
        try handle.write(contentsOf: header)

        var count = UInt32(triangles.count).littleEndian
        try handle.write(contentsOf: Data(bytes: &count, count: 4))

        var chunk = Data()
        chunk.reserveCapacity(50 * 2048)

        func appendFloat(_ value: Float) {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { chunk.append(contentsOf: $0) }
        }

        for (i0, i1, i2) in triangles {
            let v0 = vertices[i0]
            let v1 = vertices[i1]
            let v2 = vertices[i2]

            let e1 = v1 - v0
            let e2 = v2 - v0
            let crossVec = simd_cross(e1, e2)
            let len = simd_length(crossVec)
            let normal = len > 1e-7 ? (crossVec / len) : SIMD3<Float>(0, 0, 1)

            appendFloat(normal.x)
            appendFloat(normal.y)
            appendFloat(normal.z)

            appendFloat(v0.x)
            appendFloat(v0.y)
            appendFloat(v0.z)

            appendFloat(v1.x)
            appendFloat(v1.y)
            appendFloat(v1.z)

            appendFloat(v2.x)
            appendFloat(v2.y)
            appendFloat(v2.z)

            var attr: UInt16 = 0
            withUnsafeBytes(of: &attr) { chunk.append(contentsOf: $0) }

            if chunk.count >= 50 * 2000 {
                try handle.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }

        if !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
    }

    static func convertUSDZ(at sourceURL: URL, outputDirectory: URL, baseName: String) throws -> [URL] {
        let asset = MDLAsset(url: sourceURL)
        var created: [URL] = []

        if MDLAsset.canExportFileExtension("obj") {
            let objURL = outputDirectory.appendingPathComponent("\(baseName).obj")
            try asset.export(to: objURL)
            if FileManager.default.fileExists(atPath: objURL.path) {
                created.append(objURL)
            }
        }

        if MDLAsset.canExportFileExtension("stl") {
            let stlURL = outputDirectory.appendingPathComponent("\(baseName).stl")
            try asset.export(to: stlURL)
            if FileManager.default.fileExists(atPath: stlURL.path) {
                created.append(stlURL)
            }
        }

        if created.isEmpty {
            throw MeshExporterError.conversionUnsupported
        }
        return created
    }
}
