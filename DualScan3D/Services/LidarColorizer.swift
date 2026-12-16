import Foundation
import UIKit
import ARKit
import CoreVideo
import CoreImage
import CoreGraphics
import simd

enum LidarTextureMode: String, CaseIterable, Identifiable, Sendable {
    case hdTexture
    case vertexColor
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hdTexture: return "4K / HD Фото"
        case .vertexColor: return "Цвет вершин"
        case .none: return "Без цвета"
        }
    }

    var shortLabel: String {
        switch self {
        case .hdTexture: return "HD"
        case .vertexColor: return "Цвет"
        case .none: return "Сетка"
        }
    }
}

struct LidarColorKeyframe: Sendable {
    let worldToCamera: simd_float4x4
    let cameraPosition: SIMD3<Float>
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    let imageWidth: Float
    let imageHeight: Float
    let sharpnessScore: Float

    // High-res JPEG photo (up to 1920px wide from 4K ARKit stream)
    let hdWidth: Int
    let hdHeight: Int
    let hdJPEGData: Data?

    // Compact RGB8 thumbnail (160x120) for seam gain estimation & PLY vertex colors
    let rgbWidth: Int
    let rgbHeight: Int
    let rgbData: [UInt8]

    // Downsampled LiDAR depth map (128x96) for occlusion rejection
    let depthWidth: Int
    let depthHeight: Int
    let depthData: [Float]?
}

final class LidarColorFrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])

    private var keyframes: [LidarColorKeyframe] = []
    private var lastCaptureTime: CFTimeInterval = 0
    private var lastCameraPos: SIMD3<Float>?
    private var lastCameraForward: SIMD3<Float>?

    // Motion & sharpness tracking between consecutive frames
    private var prevFrameTime: CFTimeInterval = 0
    private var prevFramePos: SIMD3<Float>?
    private var prevFrameForward: SIMD3<Float>?
    private var rollingSharpnessPeak: Float = 0

    private let maxKeyframes = 48
    private let minIntervalSeconds: CFTimeInterval = 0.42
    private let minMoveMeters: Float = 0.20
    private let minAngleCos: Float = 0.95 // ~18 degrees

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return keyframes.count
    }

    func reset() {
        lock.lock()
        keyframes.removeAll(keepingCapacity: false)
        lastCaptureTime = 0
        lastCameraPos = nil
        lastCameraForward = nil
        prevFrameTime = 0
        prevFramePos = nil
        prevFrameForward = nil
        rollingSharpnessPeak = 0
        lock.unlock()
    }

    func snapshotKeyframes() -> [LidarColorKeyframe] {
        lock.lock()
        defer { lock.unlock() }
        return keyframes
    }

    /// Call from ARSessionDelegate. Extracts compact copies and never retains ARFrame / CVPixelBuffer.
    @discardableResult
    func considerFrame(_ frame: ARFrame, captureHD: Bool = true) -> Int {
        guard case .normal = frame.camera.trackingState else {
            return count
        }

        let now = CFAbsoluteTimeGetCurrent()
        let camTransform = frame.camera.transform
        let camPos = SIMD3<Float>(camTransform.columns.3.x, camTransform.columns.3.y, camTransform.columns.3.z)
        let camForward = simd_normalize(SIMD3<Float>(-camTransform.columns.2.x, -camTransform.columns.2.y, -camTransform.columns.2.z))

        lock.lock()
        // 1. Hand motion check (skip fast swings that cause motion blur)
        var steadyMotion = true
        if prevFrameTime > 0, let pPos = prevFramePos, let pFwd = prevFrameForward {
            let dt = Float(now - prevFrameTime)
            if dt > 0.005 && dt < 0.5 {
                let linearSpeed = simd_distance(camPos, pPos) / dt
                let dotClamped = max(-1.0 as Float, min(1.0 as Float, simd_dot(camForward, pFwd)))
                let angularSpeed = acos(dotClamped) / dt
                if linearSpeed > 0.72 || angularSpeed > 0.95 {
                    steadyMotion = false
                }
            }
        }
        prevFrameTime = now
        prevFramePos = camPos
        prevFrameForward = camForward

        let isFirst = keyframes.isEmpty
        let elapsed = now - lastCaptureTime
        var wantCheck = isFirst
        if !isFirst && elapsed >= minIntervalSeconds {
            if let prevPos = lastCameraPos, let prevFwd = lastCameraForward {
                let moved = simd_distance(camPos, prevPos) >= minMoveMeters
                let rotated = simd_dot(camForward, prevFwd) < minAngleCos
                if moved || rotated {
                    wantCheck = steadyMotion || elapsed > 1.6
                }
            } else {
                wantCheck = steadyMotion
            }
        }
        let currentCount = keyframes.count
        let peakSharp = rollingSharpnessPeak
        lock.unlock()

        guard wantCheck else { return currentCount }

        // 2. Laplacian focus sharpness check on the Y luma plane before doing any JPEG work
        let sharpness = computeLumaSharpness(frame.capturedImage)
        if !isFirst && elapsed < 1.8 && peakSharp > 12.0 && sharpness < peakSharp * 0.32 {
            // Skip visibly out-of-focus frame unless we waited long (e.g. blank wall)
            return currentCount
        }

        lock.lock()
        lastCaptureTime = now
        lastCameraPos = camPos
        lastCameraForward = camForward
        rollingSharpnessPeak = max(rollingSharpnessPeak * 0.94, sharpness)
        lock.unlock()

        var extracted: LidarColorKeyframe?
        autoreleasepool {
            extracted = extractKeyframe(
                from: frame,
                camTransform: camTransform,
                camPos: camPos,
                sharpness: sharpness,
                captureHD: captureHD
            )
        }
        guard let kf = extracted else {
            return currentCount
        }

        lock.lock()
        if keyframes.count >= maxKeyframes {
            // Keep sharpest / evenly spaced trajectory frames
            var thinned: [LidarColorKeyframe] = []
            thinned.reserveCapacity(maxKeyframes / 2 + 2)
            for idx in stride(from: 0, to: keyframes.count, by: 2) {
                if idx + 1 < keyframes.count {
                    let a = keyframes[idx]
                    let b = keyframes[idx + 1]
                    thinned.append(a.sharpnessScore >= b.sharpnessScore ? a : b)
                } else {
                    thinned.append(keyframes[idx])
                }
            }
            keyframes = thinned
        }
        keyframes.append(kf)
        let updatedCount = keyframes.count
        lock.unlock()

        return updatedCount
    }

    /// Fast 4-neighbor Laplacian sharpness metric sampled directly on Y luma plane (~0.2 ms).
    private func computeLumaSharpness(_ pixelBuffer: CVPixelBuffer) -> Float {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 else { return 10.0 }
        let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        guard w > 32, h > 32 else { return 10.0 }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return 10.0 }

        let strideBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let ptr = yBase.assumingMemoryBound(to: UInt8.self)

        // Central 60% crop on a ~64x48 sampling grid with 2-pixel step to gauge true optical focus
        let xStart = w / 5
        let xEnd = (w * 4) / 5
        let yStart = h / 5
        let yEnd = (h * 4) / 5
        let stepX = max(2, (xEnd - xStart) / 64)
        let stepY = max(2, (yEnd - yStart) / 48)
        let d = max(1, w / 960) // scale Laplacian kernel spacing for 4K vs 1080p

        var sumAbs: Double = 0
        var samples = 0

        var y = yStart
        while y < yEnd {
            let rowC = ptr.advanced(by: y * strideBytes)
            let rowU = ptr.advanced(by: max(0, y - d) * strideBytes)
            let rowD = ptr.advanced(by: min(h - 1, y + d) * strideBytes)
            var x = xStart
            while x < xEnd {
                let c = Int(rowC[x])
                let l = Int(rowC[max(0, x - d)])
                let r = Int(rowC[min(w - 1, x + d)])
                let u = Int(rowU[x])
                let dn = Int(rowD[x])
                let lap = abs(4 * c - l - r - u - dn)
                sumAbs += Double(lap)
                samples += 1
                x += stepX
            }
            y += stepY
        }

        return samples > 0 ? Float(sumAbs / Double(samples)) : 10.0
    }

    private func extractKeyframe(
        from frame: ARFrame,
        camTransform: simd_float4x4,
        camPos: SIMD3<Float>,
        sharpness: Float,
        captureHD: Bool
    ) -> LidarColorKeyframe? {
        let pixelBuffer = frame.capturedImage
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0, CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else {
            return nil
        }

        // 1. Hardware-accelerated Full HD / 1920px JPEG capture (from 4K or 1920x1440 ARKit stream)
        let hdW = min(1920, srcW)
        let hdH = max(1, (srcH * hdW) / srcW)
        var jpegData: Data? = nil
        if captureHD {
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let sx = CGFloat(hdW) / ciImage.extent.width
            let sy = CGFloat(hdH) / ciImage.extent.height
            let scaled = (hdW == srcW && hdH == srcH)
                ? ciImage
                : ciImage.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            let cropRect = CGRect(x: 0, y: 0, width: hdW, height: hdH)
            if let cgImg = ciContext.createCGImage(scaled, from: cropRect) {
                jpegData = UIImage(cgImage: cgImg).jpegData(compressionQuality: 0.87)
            }
        }

        // 2. Fast 160x120 RGB thumbnail for seam gain compensation & vertex-color fallback
        let thumbW = 160
        let thumbH = max(1, (srcH * thumbW) / srcW)
        var rgb = [UInt8](repeating: 0, count: thumbW * thumbH * 3)

        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isVideoRange = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let cbcrBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            return nil
        }

        let yBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let cbcrBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
        let cbcrPtr = cbcrBase.assumingMemoryBound(to: UInt8.self)
        let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        for ty in 0..<thumbH {
            let sy = min(srcH - 1, (ty * srcH) / thumbH)
            let uy = min(uvH - 1, sy >> 1)
            let yRow = yPtr.advanced(by: sy * yBytesPerRow)
            let uvRow = cbcrPtr.advanced(by: uy * cbcrBytesPerRow)
            let dstRowOffset = ty * thumbW * 3

            for tx in 0..<thumbW {
                let sx = min(srcW - 1, (tx * srcW) / thumbW)
                let ux = min(uvW - 1, sx >> 1)

                let yVal = Float(yRow[sx])
                let cb = Float(uvRow[ux * 2]) - 128.0
                let cr = Float(uvRow[ux * 2 + 1]) - 128.0

                let rF: Float
                let gF: Float
                let bF: Float
                if isVideoRange {
                    let yAdj = 1.164383 * max(0, yVal - 16.0)
                    rF = yAdj + 1.596027 * cr
                    gF = yAdj - 0.391762 * cb - 0.812968 * cr
                    bF = yAdj + 2.017232 * cb
                } else {
                    rF = yVal + 1.402 * cr
                    gF = yVal - 0.344136 * cb - 0.714136 * cr
                    bF = yVal + 1.772 * cb
                }

                let dst = dstRowOffset + tx * 3
                rgb[dst]     = UInt8(max(0, min(255, Int(rF + 0.5))))
                rgb[dst + 1] = UInt8(max(0, min(255, Int(gF + 0.5))))
                rgb[dst + 2] = UInt8(max(0, min(255, Int(bF + 0.5))))
            }
        }

        // 3. Downsampled LiDAR depth map (128x96) for occlusion rejection
        var dW = 0
        var dH = 0
        var depthCopy: [Float]? = nil
        if let depthMap = frame.smoothedSceneDepth?.depthMap ?? frame.sceneDepth?.depthMap {
            let srcDW = CVPixelBufferGetWidth(depthMap)
            let srcDH = CVPixelBufferGetHeight(depthMap)
            if srcDW > 0 && srcDH > 0 {
                CVPixelBufferLockBaseAddress(depthMap, .readOnly)
                if let dBase = CVPixelBufferGetBaseAddress(depthMap) {
                    let dStride = CVPixelBufferGetBytesPerRow(depthMap)
                    dW = min(128, srcDW)
                    dH = max(1, (srcDH * dW) / srcDW)
                    var buf = [Float](repeating: Float.nan, count: dW * dH)
                    for ty in 0..<dH {
                        let sy = min(srcDH - 1, (ty * srcDH) / dH)
                        let row = dBase.advanced(by: sy * dStride).assumingMemoryBound(to: Float.self)
                        let dstOff = ty * dW
                        for tx in 0..<dW {
                            let sx = min(srcDW - 1, (tx * srcDW) / dW)
                            buf[dstOff + tx] = row[sx]
                        }
                    }
                    depthCopy = buf
                }
                CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
            }
        }

        let K = frame.camera.intrinsics
        let res = frame.camera.imageResolution
        return LidarColorKeyframe(
            worldToCamera: simd_inverse(camTransform),
            cameraPosition: camPos,
            fx: K.columns.0.x,
            fy: K.columns.1.y,
            cx: K.columns.2.x,
            cy: K.columns.2.y,
            imageWidth: Float(res.width),
            imageHeight: Float(res.height),
            sharpnessScore: sharpness,
            hdWidth: hdW,
            hdHeight: hdH,
            hdJPEGData: jpegData,
            rgbWidth: thumbW,
            rgbHeight: thumbH,
            rgbData: rgb,
            depthWidth: dW,
            depthHeight: dH,
            depthData: depthCopy
        )
    }
}

// MARK: - v2.5 Multi-Material Ultra-Sharp Photo Texture Baker
enum LidarTextureBaker {
    struct BakeResult: Sendable {
        let mesh: RawMeshData
        let materialCount: Int
        let maxTextureDim: Int
    }

    /// Builds a Multi-Material UV-cropped, exposure-balanced, sharpened HD textured mesh.
    /// Must be called on WORLD-SPACE `worldMesh` BEFORE `centerAtOrigin()`.
    static func bakeMultiMaterialHDTextures(
        from worldMesh: RawMeshData,
        keyframes allKeyframes: [LidarColorKeyframe],
        maxMaterials: Int = 20
    ) -> BakeResult? {
        let hdKeyframes = allKeyframes.filter { $0.hdJPEGData != nil }
        guard !worldMesh.isEmpty, !hdKeyframes.isEmpty else { return nil }

        var src = worldMesh
        src.computeSmoothNormalsIfNeeded()

        let triCount = src.triangleCount
        let vCount = src.vertices.count
        let kfCount = hdKeyframes.count

        // Normalize sharpness scores into gentle [0.88 ... 1.15] quality multipliers
        let maxSharp = max(1.0 as Float, hdKeyframes.map(\.sharpnessScore).max() ?? 1.0)
        let sharpBonus: [Float] = hdKeyframes.map { kf in
            let ratio = min(1.0, max(0.0, kf.sharpnessScore / maxSharp))
            return 0.88 + 0.27 * ratio
        }

        @inline(__always)
        func project(_ p: SIMD3<Float>, into kf: LidarColorKeyframe) -> (u: Float, v: Float, depth: Float)? {
            let cam4 = kf.worldToCamera * SIMD4<Float>(p.x, p.y, p.z, 1.0)
            let depth = -cam4.z
            guard depth > 0.14 && depth < 5.8 else { return nil }
            let invZ = 1.0 / depth
            let uNorm = (kf.fx * (cam4.x * invZ) + kf.cx) / kf.imageWidth
            let vNorm = (-kf.fy * (cam4.y * invZ) + kf.cy) / kf.imageHeight
            return (uNorm, vNorm, depth)
        }

        @inline(__always)
        func isOccluded(_ u: Float, _ v: Float, _ depth: Float, in kf: LidarColorKeyframe) -> Bool {
            guard let dBuf = kf.depthData, kf.depthWidth > 0, kf.depthHeight > 0 else { return false }
            let dx = min(kf.depthWidth - 1, max(0, Int(u * Float(kf.depthWidth))))
            let dy = min(kf.depthHeight - 1, max(0, Int(v * Float(kf.depthHeight))))
            let obs = dBuf[dy * kf.depthWidth + dx]
            return obs.isFinite && obs > 0.1 && depth > obs + 0.15
        }

        @inline(__always)
        func scoreTriangle(
            _ v0: SIMD3<Float>, _ v1: SIMD3<Float>, _ v2: SIMD3<Float>,
            centroid: SIMD3<Float>, faceNormal: SIMD3<Float>,
            kf: LidarColorKeyframe, bonus: Float,
            margin: Float = 0.016, minDot: Float = 0.16
        ) -> Float {
            let toCam = kf.cameraPosition - centroid
            let distSq = simd_length_squared(toCam)
            guard distSq >= 0.025 && distSq <= 32.0 else { return -1 }
            let invDist = 1.0 / sqrt(distSq)
            let ndotv = simd_dot(faceNormal, toCam * invDist)
            guard ndotv >= minDot else { return -1 }

            guard let p0 = project(v0, into: kf),
                  let p1 = project(v1, into: kf),
                  let p2 = project(v2, into: kf) else { return -1 }

            let hi = 1.0 - margin
            guard p0.u >= margin && p0.u <= hi && p0.v >= margin && p0.v <= hi &&
                  p1.u >= margin && p1.u <= hi && p1.v >= margin && p1.v <= hi &&
                  p2.u >= margin && p2.u <= hi && p2.v >= margin && p2.v <= hi else {
                return -1
            }

            if isOccluded(p0.u, p0.v, p0.depth, in: kf) ||
               isOccluded(p1.u, p1.v, p1.depth, in: kf) ||
               isOccluded(p2.u, p2.v, p2.depth, in: kf) {
                return -1
            }
            let uc = (p0.u + p1.u + p2.u) / 3.0
            let vc = (p0.v + p1.v + p2.v) / 3.0
            let dc = (p0.depth + p1.depth + p2.depth) / 3.0
            if isOccluded(uc, vc, dc, in: kf) {
                return -1
            }

            let du = uc - 0.5
            let dv = vc - 0.5
            let centerWeight = max(0.25, 1.0 - 1.05 * sqrt(du * du + dv * dv))
            return ((ndotv * ndotv * centerWeight) / (dc + 0.25)) * bonus
        }

        // Precompute triangle geometry
        var triCentroids = [SIMD3<Float>](repeating: .zero, count: triCount)
        var triNormals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 1, 0), count: triCount)
        var triAreas = [Float](repeating: 0, count: triCount)

        for t in 0..<triCount {
            let i0 = Int(src.indices[t * 3])
            let i1 = Int(src.indices[t * 3 + 1])
            let i2 = Int(src.indices[t * 3 + 2])
            guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }
            let v0 = src.vertices[i0], v1 = src.vertices[i1], v2 = src.vertices[i2]
            triCentroids[t] = (v0 + v1 + v2) / 3.0
            let cross = simd_cross(v1 - v0, v2 - v0)
            let len = simd_length(cross)
            triAreas[t] = len * 0.5
            triNormals[t] = len > 1e-7 ? (cross / len) : SIMD3<Float>(0, 1, 0)
        }

        // Stage 1: Score every triangle across all HD keyframes
        var bestKF = [Int16](repeating: -1, count: triCount)
        var bestScore = [Float](repeating: -1, count: triCount)
        var kfAreaVotes = [Float](repeating: 0, count: kfCount)

        for t in 0..<triCount {
            let i0 = Int(src.indices[t * 3])
            let i1 = Int(src.indices[t * 3 + 1])
            let i2 = Int(src.indices[t * 3 + 2])
            guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }
            let v0 = src.vertices[i0], v1 = src.vertices[i1], v2 = src.vertices[i2]
            let c = triCentroids[t]
            let n = triNormals[t]

            var topIdx: Int16 = -1
            var topScore: Float = -1
            for k in 0..<kfCount {
                let s = scoreTriangle(v0, v1, v2, centroid: c, faceNormal: n, kf: hdKeyframes[k], bonus: sharpBonus[k])
                if s > topScore {
                    topScore = s
                    topIdx = Int16(k)
                }
            }
            if topIdx >= 0 {
                bestKF[t] = topIdx
                bestScore[t] = topScore
                kfAreaVotes[Int(topIdx)] += max(0.0001, triAreas[t])
            }
        }

        // Stage 2: Keep up to `maxMaterials` highest-coverage keyframes
        let rankedKFs = (0..<kfCount)
            .filter { kfAreaVotes[$0] > 0 }
            .sorted { kfAreaVotes[$0] > kfAreaVotes[$1] }

        guard !rankedKFs.isEmpty else { return nil }

        let keptIndices = Array(rankedKFs.prefix(maxMaterials))
        let usedKFs = keptIndices.map { hdKeyframes[$0] }
        let usedBonuses = keptIndices.map { sharpBonus[$0] }
        let usedCount = usedKFs.count

        var oldToSlot = [Int16](repeating: -1, count: kfCount)
        for (slot, origIdx) in keptIndices.enumerated() {
            oldToSlot[origIdx] = Int16(slot)
        }

        var triSlot = [Int16](repeating: -1, count: triCount)
        var triScore = [Float](repeating: -1, count: triCount)

        for t in 0..<triCount {
            let oldK = Int(bestKF[t])
            if oldK >= 0 && oldToSlot[oldK] >= 0 {
                triSlot[t] = oldToSlot[oldK]
                triScore[t] = bestScore[t]
                continue
            }
            let i0 = Int(src.indices[t * 3])
            let i1 = Int(src.indices[t * 3 + 1])
            let i2 = Int(src.indices[t * 3 + 2])
            guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }
            let v0 = src.vertices[i0], v1 = src.vertices[i1], v2 = src.vertices[i2]
            let c = triCentroids[t]
            let n = triNormals[t]

            var bestS: Float = -1
            var bestSlot: Int16 = -1
            for sIdx in 0..<usedCount {
                let s = scoreTriangle(v0, v1, v2, centroid: c, faceNormal: n, kf: usedKFs[sIdx], bonus: usedBonuses[sIdx], margin: 0.010, minDot: 0.04)
                if s > bestS {
                    bestS = s
                    bestSlot = Int16(sIdx)
                }
            }
            triSlot[t] = bestSlot
            triScore[t] = bestS
        }

        // Stage 3: Build triangle adjacency graph & run 3 passes of spatial coherence smoothing
        // Also record shared edges for Stage 4 seam gain compensation
        var edgeToFirstTri: [UInt64: (tri: Int32, u: UInt32, v: UInt32)] = [:]
        edgeToFirstTri.reserveCapacity(triCount * 2)
        var triNeighbors = [Int32](repeating: -1, count: triCount * 3)
        var sharedEdges: [(tA: Int32, tB: Int32, u: UInt32, v: UInt32)] = []
        sharedEdges.reserveCapacity(triCount)

        @inline(__always)
        func edgeKey(_ a: UInt32, _ b: UInt32) -> UInt64 {
            let lo = min(a, b)
            let hi = max(a, b)
            return (UInt64(lo) << 32) | UInt64(hi)
        }

        for t in 0..<triCount {
            let a = src.indices[t * 3]
            let b = src.indices[t * 3 + 1]
            let c = src.indices[t * 3 + 2]
            let edges = [(a, b, 0), (b, c, 1), (c, a, 2)]
            for (u, v, localSlot) in edges {
                let key = edgeKey(u, v)
                if let prev = edgeToFirstTri[key] {
                    let other = prev.tri
                    triNeighbors[t * 3 + localSlot] = other
                    let oBase = Int(other) * 3
                    if triNeighbors[oBase] == -1 { triNeighbors[oBase] = Int32(t) }
                    else if triNeighbors[oBase + 1] == -1 { triNeighbors[oBase + 1] = Int32(t) }
                    else if triNeighbors[oBase + 2] == -1 { triNeighbors[oBase + 2] = Int32(t) }
                    sharedEdges.append((other, Int32(t), u, v))
                } else {
                    edgeToFirstTri[key] = (Int32(t), u, v)
                }
            }
        }

        for _ in 0..<3 {
            var nextSlot = triSlot
            var nextScore = triScore

            for t in 0..<triCount {
                let cur = triSlot[t]
                let n0 = triNeighbors[t * 3]
                let n1 = triNeighbors[t * 3 + 1]
                let n2 = triNeighbors[t * 3 + 2]

                let s0: Int16 = (n0 >= 0) ? triSlot[Int(n0)] : -1
                let s1: Int16 = (n1 >= 0) ? triSlot[Int(n1)] : -1
                let s2: Int16 = (n2 >= 0) ? triSlot[Int(n2)] : -1

                var candidate: Int16 = -1
                if s0 >= 0 && (s0 == s1 || s0 == s2) && s0 != cur {
                    candidate = s0
                } else if s1 >= 0 && s1 == s2 && s1 != cur {
                    candidate = s1
                } else if cur == -1 {
                    if s0 >= 0 { candidate = s0 }
                    else if s1 >= 0 { candidate = s1 }
                    else if s2 >= 0 { candidate = s2 }
                }

                guard candidate >= 0 else { continue }

                let i0 = Int(src.indices[t * 3])
                let i1 = Int(src.indices[t * 3 + 1])
                let i2 = Int(src.indices[t * 3 + 2])
                guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }

                let candScore = scoreTriangle(
                    src.vertices[i0], src.vertices[i1], src.vertices[i2],
                    centroid: triCentroids[t], faceNormal: triNormals[t],
                    kf: usedKFs[Int(candidate)], bonus: usedBonuses[Int(candidate)],
                    margin: 0.010,
                    minDot: cur == -1 ? -0.05 : 0.11
                )

                if candScore > 0 && (cur == -1 || candScore >= triScore[t] * 0.48) {
                    nextSlot[t] = candidate
                    nextScore[t] = candScore
                }
            }

            triSlot = nextSlot
            triScore = nextScore
        }

        // Helper: 3x3 smoothed thumbnail RGB sample for stable exposure estimation
        @inline(__always)
        func sampleThumbPatchRGB(_ kf: LidarColorKeyframe, u: Float, v: Float) -> SIMD3<Float> {
            let cx = min(kf.rgbWidth - 1, max(0, Int(u * Float(kf.rgbWidth - 1))))
            let cy = min(kf.rgbHeight - 1, max(0, Int(v * Float(kf.rgbHeight - 1))))
            var sum = SIMD3<Float>.zero
            var cnt: Float = 0
            let inv: Float = 1.0 / 255.0
            for dy in -1...1 {
                let yy = min(kf.rgbHeight - 1, max(0, cy + dy))
                for dx in -1...1 {
                    let xx = min(kf.rgbWidth - 1, max(0, cx + dx))
                    let idx = (yy * kf.rgbWidth + xx) * 3
                    sum += SIMD3<Float>(
                        Float(kf.rgbData[idx]) * inv,
                        Float(kf.rgbData[idx + 1]) * inv,
                        Float(kf.rgbData[idx + 2]) * inv
                    )
                    cnt += 1
                }
            }
            return sum / max(1, cnt)
        }

        // Stage 4: Seam Gain & White-Balance Compensation (smooths exposure jumps between frames!)
        struct SeamAccum {
            var sumA: SIMD3<Float> = .zero
            var sumB: SIMD3<Float> = .zero
            var count: Float = 0
        }
        var seamPairs: [Int: SeamAccum] = [:]

        for edge in sharedEdges {
            let sA = Int(triSlot[Int(edge.tA)])
            let sB = Int(triSlot[Int(edge.tB)])
            guard sA >= 0, sB >= 0, sA != sB else { continue }
            let lo = min(sA, sB)
            let hi = max(sA, sB)
            let pairKey = lo * usedCount + hi

            let pU = src.vertices[Int(edge.u)]
            let pV = src.vertices[Int(edge.v)]
            let pM = (pU + pV) * 0.5

            for pt in [pU, pM, pV] {
                guard let prLo = project(pt, into: usedKFs[lo]),
                      let prHi = project(pt, into: usedKFs[hi]),
                      prLo.u > 0.02 && prLo.u < 0.98 && prLo.v > 0.02 && prLo.v < 0.98,
                      prHi.u > 0.02 && prHi.u < 0.98 && prHi.v > 0.02 && prHi.v < 0.98 else { continue }
                let cLo = sampleThumbPatchRGB(usedKFs[lo], u: prLo.u, v: prLo.v)
                let cHi = sampleThumbPatchRGB(usedKFs[hi], u: prHi.u, v: prHi.v)
                // Ignore near-black shadows & clipped specular highlights
                let lumaLo = 0.299 * cLo.x + 0.587 * cLo.y + 0.114 * cLo.z
                let lumaHi = 0.299 * cHi.x + 0.587 * cHi.y + 0.114 * cHi.z
                if lumaLo < 0.06 || lumaLo > 0.94 || lumaHi < 0.06 || lumaHi > 0.94 { continue }

                var acc = seamPairs[pairKey] ?? SeamAccum()
                acc.sumA += cLo
                acc.sumB += cHi
                acc.count += 1
                seamPairs[pairKey] = acc
            }
        }

        // Solve per-slot RGB exposure gain multipliers via damped Gauss-Seidel least squares
        var slotGain = [SIMD3<Float>](repeating: SIMD3<Float>(1, 1, 1), count: usedCount)
        if !seamPairs.isEmpty {
            struct SeamConstraint {
                let a: Int
                let b: Int
                let meanA: SIMD3<Float>
                let meanB: SIMD3<Float>
                let weight: Float
            }
            var constraints: [SeamConstraint] = []
            constraints.reserveCapacity(seamPairs.count)
            for (key, acc) in seamPairs where acc.count >= 3 {
                let a = key / usedCount
                let b = key % usedCount
                constraints.append(SeamConstraint(
                    a: a,
                    b: b,
                    meanA: acc.sumA / acc.count,
                    meanB: acc.sumB / acc.count,
                    weight: min(60.0, acc.count)
                ))
            }

            if !constraints.isEmpty {
                let reg: Float = 2.5 // Soft prior anchoring global brightness near 1.0
                for _ in 0..<28 {
                    for ch in 0..<3 {
                        var num = [Float](repeating: reg, count: usedCount)
                        var den = [Float](repeating: reg, count: usedCount)
                        for c in constraints {
                            let ma = c.meanA[ch]
                            let mb = c.meanB[ch]
                            let w = c.weight
                            num[c.a] += w * ma * mb * slotGain[c.b][ch]
                            den[c.a] += w * ma * ma
                            num[c.b] += w * mb * ma * slotGain[c.a][ch]
                            den[c.b] += w * mb * mb
                        }
                        for s in 0..<usedCount {
                            let target = num[s] / max(1e-5, den[s])
                            let blended = slotGain[s][ch] * 0.35 + target * 0.65
                            slotGain[s][ch] = min(1.32, max(0.76, blended))
                        }
                    }
                }
            }
        }

        // Stage 5: Compute Tight UV Bounding Box per active keyframe slot!
        var slotMinU = [Float](repeating: 1.0, count: usedCount)
        var slotMaxU = [Float](repeating: 0.0, count: usedCount)
        var slotMinV = [Float](repeating: 1.0, count: usedCount)
        var slotMaxV = [Float](repeating: 0.0, count: usedCount)
        var slotTriCount = [Int](repeating: 0, count: usedCount)

        for t in 0..<triCount {
            let s = Int(triSlot[t])
            guard s >= 0 && s < usedCount else { continue }
            let i0 = Int(src.indices[t * 3])
            let i1 = Int(src.indices[t * 3 + 1])
            let i2 = Int(src.indices[t * 3 + 2])
            guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }
            slotTriCount[s] += 1
            for idx in [i0, i1, i2] {
                if let proj = project(src.vertices[idx], into: usedKFs[s]) {
                    let u = min(0.996, max(0.004, proj.u))
                    let v = min(0.996, max(0.004, proj.v))
                    slotMinU[s] = min(slotMinU[s], u)
                    slotMaxU[s] = max(slotMaxU[s], u)
                    slotMinV[s] = min(slotMinV[s], v)
                    slotMaxV[s] = max(slotMaxV[s], v)
                }
            }
        }

        // Stage 6: Crop, Gain-Compensate, and Unsharp-Mask each active material texture!
        // Working color space = sRGB so CIColorMatrix gain matches our exact sRGB seam ratios.
        let srgbSpace = CGColorSpaceCreateDeviceRGB()
        let bakeCIContext = CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false,
            .workingColorSpace: srgbSpace
        ])

        struct CroppedRect {
            let x: Int
            let y: Int
            let w: Int
            let h: Int
            let srcW: Int
            let srcH: Int
        }

        let activeSlots = (0..<usedCount).filter { slotTriCount[$0] > 0 }
        guard !activeSlots.isEmpty else { return nil }

        // Adapt max single-tile side smoothly based on active material count to keep RAM & USDZ nimble
        let maxTileSide: Int = (activeSlots.count <= 10) ? 1920 : ((activeSlots.count <= 15) ? 1600 : 1440)
        var slotCrop = [CroppedRect?](repeating: nil, count: usedCount)
        var slotTexData = [Data?](repeating: nil, count: usedCount)
        var maxAchievedDim = 0

        for s in activeSlots {
            autoreleasepool {
                guard let jpg = usedKFs[s].hdJPEGData,
                      let uiImg = UIImage(data: jpg),
                      let cgImg = uiImg.cgImage else { return }

                let imgW = cgImg.width
                let imgH = cgImg.height
                guard imgW > 16, imgH > 16 else { return }

                let padPx = 16
                var x0 = max(0, Int(floor(slotMinU[s] * Float(imgW))) - padPx)
                var x1 = min(imgW, Int(ceil(slotMaxU[s] * Float(imgW))) + padPx)
                var y0 = max(0, Int(floor(slotMinV[s] * Float(imgH))) - padPx)
                var y1 = min(imgH, Int(ceil(slotMaxV[s] * Float(imgH))) + padPx)

                if x1 - x0 < 32 { x0 = 0; x1 = imgW }
                if y1 - y0 < 32 { y0 = 0; y1 = imgH }

                let cropW = x1 - x0
                let cropH = y1 - y0
                let cgRect = CGRect(x: x0, y: y0, width: cropW, height: cropH)
                guard let croppedCG = cgImg.cropping(to: cgRect) else { return }

                var ciImg = CIImage(cgImage: croppedCG)
                let baseExtent = ciImg.extent

                // Optional cap if cropped region exceeds maxTileSide
                let longest = max(cropW, cropH)
                var targetExtent = baseExtent
                if longest > maxTileSide {
                    let scale = CGFloat(maxTileSide) / CGFloat(longest)
                    ciImg = ciImg.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    targetExtent = CGRect(
                        x: 0,
                        y: 0,
                        width: max(32, (CGFloat(cropW) * scale).rounded()),
                        height: max(32, (CGFloat(cropH) * scale).rounded())
                    )
                }

                // Apply per-channel seam gain / exposure alignment
                let g = slotGain[s]
                if abs(g.x - 1.0) > 0.01 || abs(g.y - 1.0) > 0.01 || abs(g.z - 1.0) > 0.01 {
                    if let colorFilter = CIFilter(name: "CIColorMatrix") {
                        colorFilter.setValue(ciImg, forKey: kCIInputImageKey)
                        colorFilter.setValue(CIVector(x: CGFloat(g.x), y: 0, z: 0, w: 0), forKey: "inputRVector")
                        colorFilter.setValue(CIVector(x: 0, y: CGFloat(g.y), z: 0, w: 0), forKey: "inputGVector")
                        colorFilter.setValue(CIVector(x: 0, y: 0, z: CGFloat(g.z), w: 0), forKey: "inputBVector")
                        colorFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
                        if let out = colorFilter.outputImage {
                            ciImg = out
                        }
                    }
                }

                // Apply subtle optical sharpening (CIUnsharpMask)
                if let sharpFilter = CIFilter(name: "CIUnsharpMask") {
                    sharpFilter.setValue(ciImg, forKey: kCIInputImageKey)
                    sharpFilter.setValue(1.15, forKey: kCIInputRadiusKey)
                    sharpFilter.setValue(0.42, forKey: kCIInputIntensityKey)
                    if let out = sharpFilter.outputImage {
                        ciImg = out
                    }
                }

                guard let finalCG = bakeCIContext.createCGImage(ciImg, from: targetExtent),
                      let outJPEG = UIImage(cgImage: finalCG).jpegData(compressionQuality: 0.89) else {
                    return
                }

                slotCrop[s] = CroppedRect(x: x0, y: y0, w: cropW, h: cropH, srcW: imgW, srcH: imgH)
                slotTexData[s] = outJPEG
                maxAchievedDim = max(maxAchievedDim, max(finalCG.width, finalCG.height))
            }
        }

        // Stage 7: Emit deduplicated vertices by (origVertex, slot) and group indices per material!
        var outVertices: [SIMD3<Float>] = []
        var outNormals: [SIMD3<Float>] = []
        var outUVs: [SIMD2<Float>] = []
        var outColors: [SIMD3<Float>] = []
        var allOutIndices: [UInt32] = []

        outVertices.reserveCapacity(Int(Double(vCount) * 1.45))
        outNormals.reserveCapacity(Int(Double(vCount) * 1.45))
        outUVs.reserveCapacity(Int(Double(vCount) * 1.45))
        outColors.reserveCapacity(Int(Double(vCount) * 1.45))
        allOutIndices.reserveCapacity(triCount * 3)

        var perSlotIndices = [[UInt32]](repeating: [], count: usedCount)
        var fallbackIndices: [UInt32] = []

        var vertSlotMap: [UInt64: UInt32] = [:]
        vertSlotMap.reserveCapacity(Int(Double(vCount) * 1.45))
        let fallbackSlotTag = usedCount
        let fallbackRGB = SIMD3<Float>(0.75, 0.77, 0.79)

        for t in 0..<triCount {
            let i0 = src.indices[t * 3]
            let i1 = src.indices[t * 3 + 1]
            let i2 = src.indices[t * 3 + 2]
            guard Int(i0) < vCount, Int(i1) < vCount, Int(i2) < vCount else { continue }

            let assigned = Int(triSlot[t])
            let validSlot = (assigned >= 0 && assigned < usedCount && slotTexData[assigned] != nil && slotCrop[assigned] != nil)
            let slotTag = validSlot ? assigned : fallbackSlotTag

            var emittedTri: [UInt32] = []
            emittedTri.reserveCapacity(3)

            for origIdx in [i0, i1, i2] {
                let mapKey = (UInt64(origIdx) << 16) | UInt64(slotTag & 0xFFFF)
                if let existing = vertSlotMap[mapKey] {
                    emittedTri.append(existing)
                } else {
                    let vPos = src.vertices[Int(origIdx)]
                    let vNorm = src.normals[Int(origIdx)]
                    let uv: SIMD2<Float>
                    let colRGB: SIMD3<Float>

                    if validSlot, let crop = slotCrop[assigned] {
                        let kf = usedKFs[assigned]
                        if let proj = project(vPos, into: kf) {
                            let uPx = proj.u * Float(crop.srcW)
                            let vPx = proj.v * Float(crop.srcH)
                            let uLocal = min(0.997, max(0.003, (uPx - Float(crop.x)) / Float(crop.w)))
                            let vLocal = min(0.997, max(0.003, (vPx - Float(crop.y)) / Float(crop.h)))
                            uv = SIMD2<Float>(uLocal, vLocal)
                            let rawCol = sampleThumbPatchRGB(kf, u: min(0.99, max(0.01, proj.u)), v: min(0.99, max(0.01, proj.v)))
                            colRGB = simd_clamp(rawCol * slotGain[assigned], .zero, SIMD3<Float>(repeating: 1))
                        } else {
                            uv = SIMD2<Float>(0.5, 0.5)
                            colRGB = fallbackRGB
                        }
                    } else {
                        uv = SIMD2<Float>(0.5, 0.5)
                        colRGB = fallbackRGB
                    }

                    let newIdx = UInt32(outVertices.count)
                    vertSlotMap[mapKey] = newIdx
                    outVertices.append(vPos)
                    outNormals.append(vNorm)
                    outUVs.append(uv)
                    outColors.append(colRGB)
                    emittedTri.append(newIdx)
                }
            }

            allOutIndices.append(contentsOf: emittedTri)
            if validSlot {
                perSlotIndices[assigned].append(contentsOf: emittedTri)
            } else {
                fallbackIndices.append(contentsOf: emittedTri)
            }
        }

        // Assemble final Multi-Material groups
        var materialGroups: [MeshMaterialGroup] = []
        for s in 0..<usedCount {
            if !perSlotIndices[s].isEmpty, let tex = slotTexData[s] {
                materialGroups.append(MeshMaterialGroup(
                    name: "mat_\(materialGroups.count)",
                    textureData: tex,
                    indices: perSlotIndices[s]
                ))
            }
        }

        // Add tiny 8x8 neutral-gray fallback material if any unseen triangles exist
        if !fallbackIndices.isEmpty, let grayData = makeSolidColorJPEG(r: 192, g: 196, b: 202) {
            materialGroups.append(MeshMaterialGroup(
                name: "mat_fallback",
                textureData: grayData,
                indices: fallbackIndices
            ))
        }

        guard !outVertices.isEmpty, !materialGroups.isEmpty else { return nil }

        let mesh = RawMeshData(
            vertices: outVertices,
            normals: outNormals,
            colors: outColors,
            texCoords: outUVs,
            texturePNGData: nil,
            multiMaterials: materialGroups,
            indices: allOutIndices
        )

        return BakeResult(
            mesh: mesh,
            materialCount: materialGroups.count,
            maxTextureDim: maxAchievedDim
        )
    }

    private static func makeSolidColorJPEG(r: UInt8, g: UInt8, b: UInt8) -> Data? {
        let size = 8
        var rgba = [UInt8](repeating: 255, count: size * size * 4)
        for i in 0..<(size * size) {
            rgba[i * 4] = r
            rgba[i * 4 + 1] = g
            rgba[i * 4 + 2] = b
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        let img: UIImage? = rgba.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: UnsafeMutableRawPointer(mutating: ptr),
                    width: size,
                    height: size,
                    bitsPerComponent: 8,
                    bytesPerRow: size * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                  ),
                  let cg = ctx.makeImage() else { return nil }
            return UIImage(cgImage: cg)
        }
        return img?.jpegData(compressionQuality: 0.9)
    }
}

// MARK: - Fast Per-Vertex Color Fallback
enum LidarColorizer {
    /// Projects captured camera keyframes onto world-space LiDAR mesh vertices with occlusion rejection.
    /// Must be called BEFORE `mesh.centerAtOrigin()`.
    static func applyColors(to mesh: inout RawMeshData, keyframes: [LidarColorKeyframe]) {
        guard !mesh.vertices.isEmpty, !keyframes.isEmpty else { return }
        mesh.computeSmoothNormalsIfNeeded()

        let vCount = mesh.vertices.count
        let fallbackColor = SIMD3<Float>(0.76, 0.78, 0.80)
        var colors = [SIMD3<Float>](repeating: fallbackColor, count: vCount)
        var hasColor = [Bool](repeating: false, count: vCount)

        for i in 0..<vCount {
            let worldPos = mesh.vertices[i]
            let normal = mesh.normals[i]

            var accumColor = SIMD3<Float>.zero
            var accumWeight: Float = 0

            for kf in keyframes {
                let toCamVec = kf.cameraPosition - worldPos
                let distSq = simd_length_squared(toCamVec)
                if distSq < 0.0225 || distSq > 30.25 { continue }
                let invDist = 1.0 / sqrt(distSq)
                let ndotv = simd_dot(normal, toCamVec * invDist)
                if ndotv < 0.12 { continue }

                let cam4 = kf.worldToCamera * SIMD4<Float>(worldPos.x, worldPos.y, worldPos.z, 1.0)
                let depth = -cam4.z
                if depth <= 0.15 || depth > 5.5 { continue }

                let invDepth = 1.0 / depth
                let uPx = kf.fx * (cam4.x * invDepth) + kf.cx
                let vPx = -kf.fy * (cam4.y * invDepth) + kf.cy

                let uNorm = uPx / kf.imageWidth
                let vNorm = vPx / kf.imageHeight
                if uNorm <= 0.015 || uNorm >= 0.985 || vNorm <= 0.015 || vNorm >= 0.985 { continue }

                if let dBuf = kf.depthData, kf.depthWidth > 0, kf.depthHeight > 0 {
                    let dx = min(kf.depthWidth - 1, max(0, Int(uNorm * Float(kf.depthWidth))))
                    let dy = min(kf.depthHeight - 1, max(0, Int(vNorm * Float(kf.depthHeight))))
                    let obsDepth = dBuf[dy * kf.depthWidth + dx]
                    if obsDepth.isFinite && obsDepth > 0.1 && depth > obsDepth + 0.14 {
                        continue
                    }
                }

                let fxPos = uNorm * Float(kf.rgbWidth - 1)
                let fyPos = vNorm * Float(kf.rgbHeight - 1)
                let x0 = Int(fxPos)
                let y0 = Int(fyPos)
                let x1 = min(kf.rgbWidth - 1, x0 + 1)
                let y1 = min(kf.rgbHeight - 1, y0 + 1)
                let tx = fxPos - Float(x0)
                let ty = fyPos - Float(y0)

                let c00 = readRGB(kf.rgbData, kf.rgbWidth, x0, y0)
                let c10 = readRGB(kf.rgbData, kf.rgbWidth, x1, y0)
                let c01 = readRGB(kf.rgbData, kf.rgbWidth, x0, y1)
                let c11 = readRGB(kf.rgbData, kf.rgbWidth, x1, y1)

                let top = c00 * (1 - tx) + c10 * tx
                let bot = c01 * (1 - tx) + c11 * tx
                let sampleRGB = top * (1 - ty) + bot * ty

                let du = uNorm - 0.5
                let dv = vNorm - 0.5
                let centerFactor = max(0.2, 1.0 - 1.1 * sqrt(du * du + dv * dv))
                let rawScore = (ndotv * ndotv * centerFactor) / (depth + 0.35)
                let weight = rawScore * rawScore * rawScore

                accumColor += sampleRGB * weight
                accumWeight += weight
            }

            if accumWeight > 1e-8 {
                colors[i] = simd_clamp(accumColor / accumWeight, .zero, SIMD3<Float>(repeating: 1))
                hasColor[i] = true
            }
        }

        // Fill unseen vertices from neighboring triangles (2 passes)
        let triCount = mesh.triangleCount
        for _ in 0..<2 {
            var missingAny = false
            var sumCol = [SIMD3<Float>](repeating: .zero, count: vCount)
            var sumCnt = [Int](repeating: 0, count: vCount)

            for t in 0..<triCount {
                let a = Int(mesh.indices[t * 3])
                let b = Int(mesh.indices[t * 3 + 1])
                let c = Int(mesh.indices[t * 3 + 2])
                guard a < vCount, b < vCount, c < vCount else { continue }
                let ha = hasColor[a], hb = hasColor[b], hc = hasColor[c]
                if ha && hb && hc { continue }
                if !ha {
                    missingAny = true
                    if hb { sumCol[a] += colors[b]; sumCnt[a] += 1 }
                    if hc { sumCol[a] += colors[c]; sumCnt[a] += 1 }
                }
                if !hb {
                    missingAny = true
                    if ha { sumCol[b] += colors[a]; sumCnt[b] += 1 }
                    if hc { sumCol[b] += colors[c]; sumCnt[b] += 1 }
                }
                if !hc {
                    missingAny = true
                    if ha { sumCol[c] += colors[a]; sumCnt[c] += 1 }
                    if hb { sumCol[c] += colors[b]; sumCnt[c] += 1 }
                }
            }
            if !missingAny { break }
            for i in 0..<vCount where !hasColor[i] && sumCnt[i] > 0 {
                colors[i] = sumCol[i] / Float(sumCnt[i])
                hasColor[i] = true
            }
        }

        mesh.colors = colors
    }

    @inline(__always)
    private static func readRGB(_ buf: [UInt8], _ width: Int, _ x: Int, _ y: Int) -> SIMD3<Float> {
        let idx = (y * width + x) * 3
        let inv: Float = 1.0 / 255.0
        return SIMD3<Float>(
            Float(buf[idx]) * inv,
            Float(buf[idx + 1]) * inv,
            Float(buf[idx + 2]) * inv
        )
    }
}
