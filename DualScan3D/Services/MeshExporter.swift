import Foundation
import UIKit
import ARKit
import SceneKit
import ModelIO
import SceneKit.ModelIO
import CoreGraphics
import simd

struct MeshMaterialGroup: Sendable {
    var name: String
    var textureData: Data
    var indices: [UInt32]
}

struct RawMeshData: Sendable {
    var vertices: [SIMD3<Float>]
    var normals: [SIMD3<Float>]
    var colors: [SIMD3<Float>]?           // Per-vertex RGB 0...1 (PLY & vertex-color mode)
    var texCoords: [SIMD2<Float>]?        // Per-vertex UV in SceneKit convention (0,0 = top-left)
    var texturePNGData: Data?             // Single embedded PNG/JPEG texture (TrueDepth)
    var multiMaterials: [MeshMaterialGroup]? // Multi-material HD textures (LiDAR v2.5)
    var indices: [UInt32]

    init(
        vertices: [SIMD3<Float>],
        normals: [SIMD3<Float>],
        colors: [SIMD3<Float>]? = nil,
        texCoords: [SIMD2<Float>]? = nil,
        texturePNGData: Data? = nil,
        multiMaterials: [MeshMaterialGroup]? = nil,
        indices: [UInt32]
    ) {
        self.vertices = vertices
        self.normals = normals
        self.colors = colors
        self.texCoords = texCoords
        self.texturePNGData = texturePNGData
        self.multiMaterials = multiMaterials
        self.indices = indices
    }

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
    private static func isJPEGData(_ data: Data) -> Bool {
        data.count >= 2 && data[0] == 0xFF && data[1] == 0xD8
    }

    // MARK: - Extract from ARMeshAnchor (LiDAR)
    static func extractMesh(
        from anchors: [ARMeshAnchor],
        maxDistanceMeters: Float? = nil,
        referenceOrigin: SIMD3<Float> = .zero,
        centerAtOrigin: Bool = true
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
        if centerAtOrigin {
            mesh.centerAtOrigin()
        }
        mesh.computeSmoothNormalsIfNeeded()
        return mesh
    }

    // MARK: - Extract from USDZ / OBJ / STL file (preserves Single & Multi-Material Textures!)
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
        var allUVs: [SIMD2<Float>] = []
        var allIndices: [UInt32] = []
        var extractedGroups: [MeshMaterialGroup] = []
        var allNodesHaveUV = true

        func extractTextureData(from material: SCNMaterial?) -> Data? {
            guard let contents = material?.diffuse.contents else { return nil }
            if let img = contents as? UIImage {
                return (max(img.size.width, img.size.height) > 1200)
                    ? img.jpegData(compressionQuality: 0.90)
                    : img.pngData()
            } else if CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
                let cg = contents as! CGImage
                let ui = UIImage(cgImage: cg)
                return (max(cg.width, cg.height) > 1200)
                    ? ui.jpegData(compressionQuality: 0.90)
                    : ui.pngData()
            }
            return nil
        }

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

            let nodeHasUV: Bool
            if let uvSource = geometry.sources(for: .texcoord).first,
               uvSource.vectorCount == vCount {
                nodeHasUV = true
                uvSource.data.withUnsafeBytes { rawUV in
                    guard let uvBase = rawUV.baseAddress else { return }
                    let stride = uvSource.dataStride
                    let offset = uvSource.dataOffset
                    let bpc = uvSource.bytesPerComponent
                    for i in 0..<vCount {
                        let ptr = uvBase.advanced(by: offset + i * stride)
                        if bpc == 4 {
                            let u = ptr.loadUnaligned(fromByteOffset: 0, as: Float.self)
                            let v = ptr.loadUnaligned(fromByteOffset: 4, as: Float.self)
                            allUVs.append(SIMD2<Float>(u, v))
                        } else if bpc == 8 {
                            let u = Float(ptr.loadUnaligned(fromByteOffset: 0, as: Double.self))
                            let v = Float(ptr.loadUnaligned(fromByteOffset: 8, as: Double.self))
                            allUVs.append(SIMD2<Float>(u, v))
                        } else {
                            allUVs.append(.zero)
                        }
                    }
                }
            } else {
                nodeHasUV = false
                allNodesHaveUV = false
            }

            for (elemIdx, element) in geometry.elements.enumerated() {
                let bpi = element.bytesPerIndex
                let primCount = element.primitiveCount
                guard primCount > 0, bpi > 0 else { continue }

                var elemIndices: [UInt32] = []
                elemIndices.reserveCapacity(primCount * 3)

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
                                elemIndices.append(baseVertexIndex + a)
                                elemIndices.append(baseVertexIndex + b)
                                elemIndices.append(baseVertexIndex + c)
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
                                    elemIndices.append(baseVertexIndex + a)
                                    elemIndices.append(baseVertexIndex + b)
                                    elemIndices.append(baseVertexIndex + c)
                                } else {
                                    elemIndices.append(baseVertexIndex + b)
                                    elemIndices.append(baseVertexIndex + a)
                                    elemIndices.append(baseVertexIndex + c)
                                }
                            }
                        }
                    default:
                        break
                    }
                }

                if !elemIndices.isEmpty {
                    allIndices.append(contentsOf: elemIndices)
                    if nodeHasUV {
                        let mat = geometry.materials.isEmpty
                            ? nil
                            : geometry.materials[elemIdx % geometry.materials.count]
                        if let texData = extractTextureData(from: mat) {
                            let rawName = mat?.name ?? node.name ?? "mat_\(extractedGroups.count)"
                            let safeName = rawName.replacingOccurrences(of: " ", with: "_")
                            extractedGroups.append(MeshMaterialGroup(
                                name: safeName.isEmpty ? "mat_\(extractedGroups.count)" : safeName,
                                textureData: texData,
                                indices: elemIndices
                            ))
                        }
                    }
                }
            }
        }

        guard !allVertices.isEmpty, allIndices.count >= 3 else { return nil }
        let finalUVs: [SIMD2<Float>]? = (allNodesHaveUV && allUVs.count == allVertices.count) ? allUVs : nil

        let singleTex: Data?
        let multiMats: [MeshMaterialGroup]?
        if finalUVs != nil && extractedGroups.count > 1 {
            singleTex = nil
            multiMats = extractedGroups
        } else if finalUVs != nil && extractedGroups.count == 1 {
            singleTex = extractedGroups[0].textureData
            multiMats = nil
        } else {
            singleTex = nil
            multiMats = nil
        }

        var mesh = RawMeshData(
            vertices: allVertices,
            normals: [],
            colors: nil,
            texCoords: finalUVs,
            texturePNGData: singleTex,
            multiMaterials: multiMats,
            indices: allIndices
        )
        mesh.computeSmoothNormalsIfNeeded(force: true)
        return mesh
    }

    static func measureModel(at url: URL) -> (dimensions: ScanDimensions, vertices: Int, triangles: Int)? {
        if let mesh = extractMesh(fromModelURL: url) {
            return (mesh.dimensions, mesh.vertexCount, mesh.triangleCount)
        }
        return nil
    }

    // MARK: - Bake 4x4 Padded Gouraud Vertex-Color Atlas (Fast Vertex-Color Mode)
    private static func buildBakedVertexColorGeometry(from prepared: RawMeshData) -> SCNGeometry? {
        guard let colors = prepared.colors,
              colors.count == prepared.vertices.count,
              prepared.triangleCount > 0 else {
            return nil
        }

        let triCount = prepared.triangleCount
        let cols = Int(ceil(sqrt(Double(triCount))))
        let rows = (triCount + cols - 1) / cols

        let cellSize = (max(cols, rows) * 4 <= 2048) ? 4 : 2
        let texW = cols * cellSize
        let texH = rows * cellSize
        guard texW <= 2048, texH <= 2048 else { return nil }

        var pixels = [UInt8](repeating: 255, count: texW * texH * 4)

        let outVertCount = triCount * 3
        var packedVerts = [Float]()
        packedVerts.reserveCapacity(outVertCount * 3)
        var packedNorms = [Float]()
        packedNorms.reserveCapacity(outVertCount * 3)
        var packedUVs = [Float]()
        packedUVs.reserveCapacity(outVertCount * 2)
        var outIndices = [UInt32]()
        outIndices.reserveCapacity(outVertCount)

        @inline(__always)
        func putPixel(_ x: Int, _ y: Int, _ c: SIMD3<Float>) {
            let idx = (y * texW + x) * 4
            pixels[idx]     = UInt8(max(0, min(255, Int(c.x * 255.0 + 0.5))))
            pixels[idx + 1] = UInt8(max(0, min(255, Int(c.y * 255.0 + 0.5))))
            pixels[idx + 2] = UInt8(max(0, min(255, Int(c.z * 255.0 + 0.5))))
            pixels[idx + 3] = 255
        }

        let invW = 1.0 / Float(texW)
        let invH = 1.0 / Float(texH)
        let vLimit = prepared.vertices.count

        for t in 0..<triCount {
            let i0 = Int(prepared.indices[t * 3])
            let i1 = Int(prepared.indices[t * 3 + 1])
            let i2 = Int(prepared.indices[t * 3 + 2])
            guard i0 < vLimit, i1 < vLimit, i2 < vLimit else { continue }

            let v0 = prepared.vertices[i0], v1 = prepared.vertices[i1], v2 = prepared.vertices[i2]
            let n0 = prepared.normals[i0],  n1 = prepared.normals[i1],  n2 = prepared.normals[i2]
            let c0 = colors[i0],            c1 = colors[i1],            c2 = colors[i2]
            let c3 = simd_clamp(c1 + c2 - c0, .zero, SIMD3<Float>(repeating: 1))

            let col = t % cols
            let row = t / cols
            let px = col * cellSize
            let py = row * cellSize

            let u0: Float, v0uv: Float
            let u1: Float, v1uv: Float
            let u2: Float, v2uv: Float

            if cellSize == 4 {
                putPixel(px,     py,     c0); putPixel(px + 1, py,     c0); putPixel(px + 2, py,     c1); putPixel(px + 3, py,     c1)
                putPixel(px,     py + 1, c0); putPixel(px + 1, py + 1, c0); putPixel(px + 2, py + 1, c1); putPixel(px + 3, py + 1, c1)
                putPixel(px,     py + 2, c2); putPixel(px + 1, py + 2, c2); putPixel(px + 2, py + 2, c3); putPixel(px + 3, py + 2, c3)
                putPixel(px,     py + 3, c2); putPixel(px + 1, py + 3, c2); putPixel(px + 2, py + 3, c3); putPixel(px + 3, py + 3, c3)

                u0 = (Float(px) + 1.5) * invW; v0uv = (Float(py) + 1.5) * invH
                u1 = (Float(px) + 2.5) * invW; v1uv = (Float(py) + 1.5) * invH
                u2 = (Float(px) + 1.5) * invW; v2uv = (Float(py) + 2.5) * invH
            } else {
                putPixel(px,     py,     c0); putPixel(px + 1, py,     c1)
                putPixel(px,     py + 1, c2); putPixel(px + 1, py + 1, c3)

                u0 = (Float(px) + 0.5) * invW; v0uv = (Float(py) + 0.5) * invH
                u1 = (Float(px) + 1.5) * invW; v1uv = (Float(py) + 0.5) * invH
                u2 = (Float(px) + 0.5) * invW; v2uv = (Float(py) + 1.5) * invH
            }

            let baseIdx = UInt32(packedVerts.count / 3)
            packedVerts.append(contentsOf: [v0.x, v0.y, v0.z, v1.x, v1.y, v1.z, v2.x, v2.y, v2.z])
            packedNorms.append(contentsOf: [n0.x, n0.y, n0.z, n1.x, n1.y, n1.z, n2.x, n2.y, n2.z])
            packedUVs.append(contentsOf: [u0, v0uv, u1, v1uv, u2, v2uv])
            outIndices.append(contentsOf: [baseIdx, baseIdx + 1, baseIdx + 2])
        }

        let actualVertCount = packedVerts.count / 3
        guard actualVertCount >= 3 else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        let atlasImage: UIImage? = pixels.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: UnsafeMutableRawPointer(mutating: ptr),
                    width: texW,
                    height: texH,
                    bitsPerComponent: 8,
                    bytesPerRow: texW * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                  ),
                  let cgImg = ctx.makeImage() else {
                return nil
            }
            return UIImage(cgImage: cgImg)
        }

        guard let atlasImage else { return nil }

        let vData = packedVerts.withUnsafeBufferPointer { Data(buffer: $0) }
        let nData = packedNorms.withUnsafeBufferPointer { Data(buffer: $0) }
        let uvData = packedUVs.withUnsafeBufferPointer { Data(buffer: $0) }
        let idxData = outIndices.withUnsafeBufferPointer { Data(buffer: $0) }

        let vSource = SCNGeometrySource(
            data: vData, semantic: .vertex, vectorCount: actualVertCount,
            usesFloatComponents: true, componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let nSource = SCNGeometrySource(
            data: nData, semantic: .normal, vectorCount: actualVertCount,
            usesFloatComponents: true, componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let uvSource = SCNGeometrySource(
            data: uvData, semantic: .texcoord, vectorCount: actualVertCount,
            usesFloatComponents: true, componentsPerVector: 2,
            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 2
        )
        let element = SCNGeometryElement(
            data: idxData, primitiveType: .triangles,
            primitiveCount: outIndices.count / 3,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: [vSource, nSource, uvSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = atlasImage
        material.diffuse.magnificationFilter = .linear
        material.diffuse.minificationFilter = .linear
        material.diffuse.mipFilter = .none
        material.roughness.contents = NSNumber(value: 0.72)
        material.metalness.contents = NSNumber(value: 0.02)
        material.isDoubleSided = true
        geometry.materials = [material]
        return geometry
    }

    // MARK: - Build SCNScene (Multi-Material HD > Single Photo UV > Baked Vertex Color > Gray PBR)
    static func buildSCNScene(from mesh: RawMeshData) -> SCNScene {
        var prepared = mesh
        prepared.computeSmoothNormalsIfNeeded()

        // Case 0: Multi-Material HD Textured Mesh (LiDAR v2.5 — separate SCNNode per material for 100% USDZ reliability!)
        if let groups = prepared.multiMaterials,
           !groups.isEmpty,
           let uvs = prepared.texCoords,
           uvs.count == prepared.vertices.count {
            let scene = SCNScene()
            let vLimit = prepared.vertices.count

            for group in groups {
                guard group.indices.count >= 3,
                      let texImage = UIImage(data: group.textureData) else { continue }

                var localVerts: [Float] = []
                var localNorms: [Float] = []
                var localUVs: [Float] = []
                var localIndices: [UInt32] = []
                var remap: [UInt32: UInt32] = [:]

                localIndices.reserveCapacity(group.indices.count)
                let estVerts = min(vLimit, group.indices.count / 2)
                localVerts.reserveCapacity(estVerts * 3)
                localNorms.reserveCapacity(estVerts * 3)
                localUVs.reserveCapacity(estVerts * 2)
                remap.reserveCapacity(estVerts)

                let triCount = group.indices.count / 3
                for t in 0..<triCount {
                    let g0 = group.indices[t * 3]
                    let g1 = group.indices[t * 3 + 1]
                    let g2 = group.indices[t * 3 + 2]
                    guard Int(g0) < vLimit, Int(g1) < vLimit, Int(g2) < vLimit else { continue }

                    for gIdx in [g0, g1, g2] {
                        if let lIdx = remap[gIdx] {
                            localIndices.append(lIdx)
                        } else {
                            let lIdx = UInt32(localVerts.count / 3)
                            remap[gIdx] = lIdx
                            let v = prepared.vertices[Int(gIdx)]
                            let n = prepared.normals[Int(gIdx)]
                            let uv = uvs[Int(gIdx)]
                            localVerts.append(contentsOf: [v.x, v.y, v.z])
                            localNorms.append(contentsOf: [n.x, n.y, n.z])
                            localUVs.append(contentsOf: [uv.x, uv.y])
                            localIndices.append(lIdx)
                        }
                    }
                }

                let localVCount = localVerts.count / 3
                guard localVCount >= 3, localIndices.count >= 3 else { continue }

                let vData = localVerts.withUnsafeBufferPointer { Data(buffer: $0) }
                let nData = localNorms.withUnsafeBufferPointer { Data(buffer: $0) }
                let uvData = localUVs.withUnsafeBufferPointer { Data(buffer: $0) }
                let idxData = localIndices.withUnsafeBufferPointer { Data(buffer: $0) }

                let vSource = SCNGeometrySource(
                    data: vData, semantic: .vertex, vectorCount: localVCount,
                    usesFloatComponents: true, componentsPerVector: 3,
                    bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                    dataStride: MemoryLayout<Float>.size * 3
                )
                let nSource = SCNGeometrySource(
                    data: nData, semantic: .normal, vectorCount: localVCount,
                    usesFloatComponents: true, componentsPerVector: 3,
                    bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                    dataStride: MemoryLayout<Float>.size * 3
                )
                let uvSource = SCNGeometrySource(
                    data: uvData, semantic: .texcoord, vectorCount: localVCount,
                    usesFloatComponents: true, componentsPerVector: 2,
                    bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                    dataStride: MemoryLayout<Float>.size * 2
                )
                let element = SCNGeometryElement(
                    data: idxData, primitiveType: .triangles,
                    primitiveCount: localIndices.count / 3,
                    bytesPerIndex: MemoryLayout<UInt32>.size
                )

                let geometry = SCNGeometry(sources: [vSource, nSource, uvSource], elements: [element])
                let material = SCNMaterial()
                material.name = group.name
                material.lightingModel = .physicallyBased
                material.diffuse.contents = texImage
                material.diffuse.wrapS = .clamp
                material.diffuse.wrapT = .clamp
                material.diffuse.magnificationFilter = .linear
                material.diffuse.minificationFilter = .linear
                material.diffuse.mipFilter = .linear
                material.diffuse.maxAnisotropy = 8
                material.roughness.contents = NSNumber(value: 0.72)
                material.metalness.contents = NSNumber(value: 0.03)
                material.isDoubleSided = true
                geometry.materials = [material]

                let node = SCNNode(geometry: geometry)
                node.name = "node_\(group.name)"
                scene.rootNode.addChildNode(node)
            }

            if !scene.rootNode.childNodes.isEmpty {
                return scene
            }
        }

        // Case 1: Single Full-Res Photo Texture with UV coordinates (TrueDepth!)
        if let texData = prepared.texturePNGData,
           let texImage = UIImage(data: texData),
           let uvs = prepared.texCoords,
           uvs.count == prepared.vertices.count {
            var packedVerts: [Float] = []
            packedVerts.reserveCapacity(prepared.vertices.count * 3)
            for v in prepared.vertices { packedVerts.append(contentsOf: [v.x, v.y, v.z]) }

            var packedNorms: [Float] = []
            packedNorms.reserveCapacity(prepared.normals.count * 3)
            for n in prepared.normals { packedNorms.append(contentsOf: [n.x, n.y, n.z]) }

            var packedUVs: [Float] = []
            packedUVs.reserveCapacity(uvs.count * 2)
            for uv in uvs { packedUVs.append(contentsOf: [uv.x, uv.y]) }

            let vData = packedVerts.withUnsafeBufferPointer { Data(buffer: $0) }
            let nData = packedNorms.withUnsafeBufferPointer { Data(buffer: $0) }
            let uvData = packedUVs.withUnsafeBufferPointer { Data(buffer: $0) }
            let idxData = prepared.indices.withUnsafeBufferPointer { Data(buffer: $0) }

            let vSource = SCNGeometrySource(
                data: vData, semantic: .vertex, vectorCount: prepared.vertices.count,
                usesFloatComponents: true, componentsPerVector: 3,
                bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                dataStride: MemoryLayout<Float>.size * 3
            )
            let nSource = SCNGeometrySource(
                data: nData, semantic: .normal, vectorCount: prepared.normals.count,
                usesFloatComponents: true, componentsPerVector: 3,
                bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                dataStride: MemoryLayout<Float>.size * 3
            )
            let uvSource = SCNGeometrySource(
                data: uvData, semantic: .texcoord, vectorCount: uvs.count,
                usesFloatComponents: true, componentsPerVector: 2,
                bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                dataStride: MemoryLayout<Float>.size * 2
            )
            let element = SCNGeometryElement(
                data: idxData, primitiveType: .triangles,
                primitiveCount: prepared.triangleCount,
                bytesPerIndex: MemoryLayout<UInt32>.size
            )

            let geometry = SCNGeometry(sources: [vSource, nSource, uvSource], elements: [element])
            let material = SCNMaterial()
            material.name = "DualScan3D_PhotoMat"
            material.lightingModel = .physicallyBased
            material.diffuse.contents = texImage
            material.diffuse.wrapS = .clamp
            material.diffuse.wrapT = .clamp
            material.diffuse.magnificationFilter = .linear
            material.diffuse.minificationFilter = .linear
            material.diffuse.mipFilter = .linear
            material.diffuse.maxAnisotropy = 8
            material.roughness.contents = NSNumber(value: 0.68)
            material.metalness.contents = NSNumber(value: 0.04)
            material.isDoubleSided = true
            geometry.materials = [material]

            let scene = SCNScene()
            scene.rootNode.addChildNode(SCNNode(geometry: geometry))
            return scene
        }

        // Case 2: Fast Baked Vertex-Color Atlas
        if prepared.colors != nil,
           let bakedGeometry = buildBakedVertexColorGeometry(from: prepared) {
            let scene = SCNScene()
            scene.rootNode.addChildNode(SCNNode(geometry: bakedGeometry))
            return scene
        }

        // Case 3: Plain neutral gray PBR mesh
        var packedVerts: [Float] = []
        packedVerts.reserveCapacity(prepared.vertices.count * 3)
        for v in prepared.vertices { packedVerts.append(contentsOf: [v.x, v.y, v.z]) }

        var packedNorms: [Float] = []
        packedNorms.reserveCapacity(prepared.normals.count * 3)
        for n in prepared.normals { packedNorms.append(contentsOf: [n.x, n.y, n.z]) }

        let vData = packedVerts.withUnsafeBufferPointer { Data(buffer: $0) }
        let nData = packedNorms.withUnsafeBufferPointer { Data(buffer: $0) }
        let idxData = prepared.indices.withUnsafeBufferPointer { Data(buffer: $0) }

        let vSource = SCNGeometrySource(
            data: vData, semantic: .vertex, vectorCount: prepared.vertices.count,
            usesFloatComponents: true, componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let nSource = SCNGeometrySource(
            data: nData, semantic: .normal, vectorCount: prepared.normals.count,
            usesFloatComponents: true, componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let element = SCNGeometryElement(
            data: idxData, primitiveType: .triangles,
            primitiveCount: prepared.triangleCount,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: [vSource, nSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = UIColor(white: 0.78, alpha: 1.0)
        material.roughness.contents = NSNumber(value: 0.55)
        material.metalness.contents = NSNumber(value: 0.08)
        material.isDoubleSided = true
        geometry.materials = [material]

        let scene = SCNScene()
        scene.rootNode.addChildNode(SCNNode(geometry: geometry))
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

    // MARK: - Write OBJ (Multi-Material MTL+Textures OR Single Texture OR Per-Vertex Colors)
    static func writeOBJ(mesh: RawMeshData, to url: URL, scale: Float = 1.0) throws {
        guard !mesh.isEmpty else { throw MeshExporterError.emptyMesh }

        var prepared = mesh
        prepared.computeSmoothNormalsIfNeeded()

        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let mtlFileName = "\(stem).mtl"

        // Multi-Material OBJ + MTL export (LiDAR v2.5!)
        if let groups = prepared.multiMaterials,
           !groups.isEmpty,
           let uvs = prepared.texCoords,
           uvs.count == prepared.vertices.count {
            var mtlLines: [String] = ["# DualScan3D Multi-Material MTL"]
            for group in groups {
                let ext = isJPEGData(group.textureData) ? "jpg" : "png"
                let texFileName = "\(stem)_\(group.name).\(ext)"
                try group.textureData.write(to: dir.appendingPathComponent(texFileName), options: .atomic)
                mtlLines.append("")
                mtlLines.append("newmtl \(group.name)")
                mtlLines.append("Ka 0.2 0.2 0.2")
                mtlLines.append("Kd 1.0 1.0 1.0")
                mtlLines.append("Ks 0.04 0.04 0.04")
                mtlLines.append("d 1.0")
                mtlLines.append("illum 2")
                mtlLines.append("map_Kd \(texFileName)")
            }
            try mtlLines.joined(separator: "\n").write(
                to: dir.appendingPathComponent(mtlFileName),
                atomically: true,
                encoding: .utf8
            )

            var lines: [String] = []
            lines.reserveCapacity(prepared.vertices.count * 3 + prepared.triangleCount + groups.count * 2 + 8)
            lines.append("# DualScan3D Multi-Material OBJ Export (scale=\(scale))")
            lines.append("mtllib \(mtlFileName)")
            lines.append("o DualScan3D_Mesh")

            for vRaw in prepared.vertices {
                let v = vRaw * scale
                lines.append(String(format: "v %.6f %.6f %.6f", v.x, v.y, v.z))
            }
            for uv in uvs {
                lines.append(String(format: "vt %.6f %.6f", uv.x, 1.0 - uv.y))
            }
            for n in prepared.normals {
                lines.append(String(format: "vn %.5f %.5f %.5f", n.x, n.y, n.z))
            }

            for group in groups {
                lines.append("g \(group.name)")
                lines.append("usemtl \(group.name)")
                let tCount = group.indices.count / 3
                for t in 0..<tCount {
                    let a = group.indices[t * 3] + 1
                    let b = group.indices[t * 3 + 1] + 1
                    let c = group.indices[t * 3 + 2] + 1
                    lines.append("f \(a)/\(a)/\(a) \(b)/\(b)/\(b) \(c)/\(c)/\(c)")
                }
            }

            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return
        }

        // Single Texture or Vertex-Color OBJ export
        let hasPhotoTexture = (prepared.texturePNGData != nil && prepared.texCoords?.count == prepared.vertices.count)
        let texExt = (prepared.texturePNGData.map(isJPEGData) ?? false) ? "jpg" : "png"
        let texFileName = "\(stem)_tex.\(texExt)"

        if hasPhotoTexture, let texData = prepared.texturePNGData {
            try texData.write(to: dir.appendingPathComponent(texFileName), options: .atomic)
            let mtlContent = """
            # DualScan3D Material
            newmtl DualScan3D_Mat
            Ka 0.2 0.2 0.2
            Kd 1.0 1.0 1.0
            Ks 0.05 0.05 0.05
            d 1.0
            illum 2
            map_Kd \(texFileName)
            """
            try mtlContent.write(to: dir.appendingPathComponent(mtlFileName), atomically: true, encoding: .utf8)
        }

        var lines: [String] = []
        lines.reserveCapacity(prepared.vertices.count * 3 + prepared.triangleCount + 8)
        lines.append("# DualScan3D OBJ Export (scale=\(scale))")
        if hasPhotoTexture {
            lines.append("mtllib \(mtlFileName)")
        }
        lines.append("o DualScan3D_Mesh")
        if hasPhotoTexture {
            lines.append("usemtl DualScan3D_Mat")
        }

        if !hasPhotoTexture, let colors = prepared.colors, colors.count == prepared.vertices.count {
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

        if hasPhotoTexture, let uvs = prepared.texCoords {
            for uv in uvs {
                lines.append(String(format: "vt %.6f %.6f", uv.x, 1.0 - uv.y))
            }
        }

        for n in prepared.normals {
            lines.append(String(format: "vn %.5f %.5f %.5f", n.x, n.y, n.z))
        }

        if hasPhotoTexture {
            for t in 0..<prepared.triangleCount {
                let a = prepared.indices[t * 3] + 1
                let b = prepared.indices[t * 3 + 1] + 1
                let c = prepared.indices[t * 3 + 2] + 1
                lines.append("f \(a)/\(a)/\(a) \(b)/\(b)/\(b) \(c)/\(c)/\(c)")
            }
        } else {
            for t in 0..<prepared.triangleCount {
                let a = prepared.indices[t * 3] + 1
                let b = prepared.indices[t * 3 + 1] + 1
                let c = prepared.indices[t * 3 + 2] + 1
                lines.append("f \(a)//\(a) \(b)//\(b) \(c)//\(c)")
            }
        }

        let output = lines.joined(separator: "\n")
        try output.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Write PLY (ASCII with normals & RGB vertex colors)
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
