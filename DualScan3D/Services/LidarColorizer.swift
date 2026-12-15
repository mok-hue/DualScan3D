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
        case .hdTexture: return "HD Фото"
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

    // HD compressed JPEG photo (e.g. 960x720, ~70-110 KB) for UV-atlas baking
    let hdWidth: Int
    let hdHeight: Int
    let hdJPEGData: Data?

    // Compact RGB8 thumbnail (160x120) for fast vertex-color sampling & PLY colors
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

    // For motion-blur rejection between consecutive ARFrames
    private var prevFrameTime: CFTimeInterval = 0
    private var prevFramePos: SIMD3<Float>?
    private var prevFrameForward: SIMD3<Float>?

    private let maxKeyframes = 64
    private let minIntervalSeconds: CFTimeInterval = 0.40
    private let minMoveMeters: Float = 0.18
    private let minAngleCos: Float = 0.955 // ~17 degrees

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
        lock.unlock()
    }

    func snapshotKeyframes() -> [LidarColorKeyframe] {
        lock.lock()
        defer { lock.unlock() }
        return keyframes
    }

    /// Call from ARSessionDelegate. Never retains ARFrame or CVPixelBuffer.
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
        // Measure instantaneous hand motion to skip motion-blurred HD frames
        var isSharpEnough = true
        if prevFrameTime > 0, let pPos = prevFramePos, let pFwd = prevFrameForward {
            let dt = Float(now - prevFrameTime)
            if dt > 0.005 && dt < 0.5 {
                let linearSpeed = simd_distance(camPos, pPos) / dt
                let dotClamped = max(-1.0 as Float, min(1.0 as Float, simd_dot(camForward, pFwd)))
                let angularSpeed = acos(dotClamped) / dt
                if linearSpeed > 0.85 || angularSpeed > 1.15 {
                    isSharpEnough = false
                }
            }
        }
        prevFrameTime = now
        prevFramePos = camPos
        prevFrameForward = camForward

        let isFirst = keyframes.isEmpty
        let elapsed = now - lastCaptureTime
        var shouldCapture = isFirst
        if !isFirst && elapsed >= minIntervalSeconds {
            if let prevPos = lastCameraPos, let prevFwd = lastCameraForward {
                let moved = simd_distance(camPos, prevPos) >= minMoveMeters
                let rotated = simd_dot(camForward, prevFwd) < minAngleCos
                if moved || rotated {
                    // Reject fast swings unless >1.5s passed without any capture
                    shouldCapture = isSharpEnough || elapsed > 1.5
                }
            } else {
                shouldCapture = isSharpEnough
            }
        }
        if shouldCapture {
            lastCaptureTime = now
            lastCameraPos = camPos
            lastCameraForward = camForward
        }
        let currentCount = keyframes.count
        lock.unlock()

        guard shouldCapture else { return currentCount }

        var extracted: LidarColorKeyframe?
        autoreleasepool {
            extracted = extractKeyframe(from: frame, camTransform: camTransform, camPos: camPos, captureHD: captureHD)
        }
        guard let kf = extracted else {
            return currentCount
        }

        lock.lock()
        if keyframes.count >= maxKeyframes {
            // Keep balanced trajectory coverage by thinning older frames
            var thinned: [LidarColorKeyframe] = []
            thinned.reserveCapacity(maxKeyframes / 2 + 2)
            for idx in stride(from: 0, to: keyframes.count, by: 2) {
                thinned.append(keyframes[idx])
            }
            keyframes = thinned
        }
        keyframes.append(kf)
        let updatedCount = keyframes.count
        lock.unlock()

        return updatedCount
    }

    private func extractKeyframe(
        from frame: ARFrame,
        camTransform: simd_float4x4,
        camPos: SIMD3<Float>,
        captureHD: Bool
    ) -> LidarColorKeyframe? {
        let pixelBuffer = frame.capturedImage
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0, CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else {
            return nil
        }

        // 1. Hardware-accelerated HD JPEG capture (960x720) for sharp UV-atlas texturing
        let hdW = min(960, srcW)
        let hdH = max(1, (srcH * hdW) / srcW)
        var jpegData: Data? = nil
        if captureHD {
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let sx = CGFloat(hdW) / ciImage.extent.width
            let sy = CGFloat(hdH) / ciImage.extent.height
            let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            let cropRect = CGRect(x: 0, y: 0, width: hdW, height: hdH)
            if let cgImg = ciContext.createCGImage(scaled, from: cropRect) {
                jpegData = UIImage(cgImage: cgImg).jpegData(compressionQuality: 0.84)
            }
        }

        // 2. Fast 160x120 RGB thumbnail for vertex color & PLY sampling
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

// MARK: - HD Photo-Texture UV-Atlas Baker (Sharp real photos mapped onto LiDAR triangles!)
enum LidarTextureBaker {
    struct BakeResult: Sendable {
        let mesh: RawMeshData
        let usedKeyframeCount: Int
        let atlasWidth: Int
        let atlasHeight: Int
    }

    /// Builds a sharp UV-mapped mesh with an embedded HD JPEG texture atlas.
    /// Must be called on WORLD-SPACE `mesh` BEFORE `centerAtOrigin()`.
    static func bakeHDTextureAtlas(
        from worldMesh: RawMeshData,
        keyframes allKeyframes: [LidarColorKeyframe],
        maxAtlasKeyframes: Int = 25
    ) -> BakeResult? {
        let hdKeyframes = allKeyframes.filter { $0.hdJPEGData != nil }
        guard !worldMesh.isEmpty, !hdKeyframes.isEmpty else { return nil }

        var src = worldMesh
        src.computeSmoothNormalsIfNeeded()

        let triCount = src.triangleCount
        let vCount = src.vertices.count
        let kfCount = hdKeyframes.count

        // Helper: project world vertex into normalized image coords [0..1] (top-left origin)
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
            kf: LidarColorKeyframe, margin: Float = 0.018, minDot: Float = 0.16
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

            // Occlusion check at all 3 vertices + centroid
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

            // Prefer straight-on, close, centered views (sharpest pixels per meter)
            let du = uc - 0.5
            let dv = vc - 0.5
            let centerWeight = max(0.25, 1.0 - 1.05 * sqrt(du * du + dv * dv))
            return (ndotv * ndotv * centerWeight) / (dc + 0.25)
        }

        // Precompute per-triangle geometry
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

        // Stage 1: Score every triangle against all HD keyframes (keep best + top 3 alternates)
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
                let s = scoreTriangle(v0, v1, v2, centroid: c, faceNormal: n, kf: hdKeyframes[k])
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

        // Stage 2: Select the top N most impactful keyframes so every atlas tile stays HD!
        let rankedKFs = (0..<kfCount)
            .filter { kfAreaVotes[$0] > 0 }
            .sorted { kfAreaVotes[$0] > kfAreaVotes[$1] }

        guard !rankedKFs.isEmpty else { return nil }

        let keptOriginalIndices = Array(rankedKFs.prefix(maxAtlasKeyframes))
        let usedKFs = keptOriginalIndices.map { hdKeyframes[$0] }
        let usedCount = usedKFs.count

        // Map old keyframe index -> compact atlas slot index (0..<usedCount), or -1 if dropped
        var oldToSlot = [Int16](repeating: -1, count: kfCount)
        for (slot, origKF) in keptOriginalIndices.enumerated() {
            oldToSlot[origKF] = Int16(slot)
        }

        // Remap triangles; if a triangle's keyframe was pruned (or unseen), find best among surviving keyframes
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
            // Slightly relaxed margin/angle for fallback recovery
            for sIdx in 0..<usedCount {
                let s = scoreTriangle(v0, v1, v2, centroid: c, faceNormal: n, kf: usedKFs[sIdx], margin: 0.012, minDot: 0.05)
                if s > bestS {
                    bestS = s
                    bestSlot = Int16(sIdx)
                }
            }
            triSlot[t] = bestSlot
            triScore[t] = bestS
        }

        // Stage 3: Build edge-adjacency graph & run 2 passes of spatial coherence smoothing
        // Eliminates single-triangle "patchwork confetti" so flat walls stay on one seamless photo!
        var edgeToFirstTri: [UInt64: Int32] = [:]
        edgeToFirstTri.reserveCapacity(triCount * 2)
        var triNeighbors = [Int32](repeating: -1, count: triCount * 3)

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
                if let other = edgeToFirstTri[key] {
                    triNeighbors[t * 3 + localSlot] = other
                    let oBase = Int(other) * 3
                    if triNeighbors[oBase] == -1 { triNeighbors[oBase] = Int32(t) }
                    else if triNeighbors[oBase + 1] == -1 { triNeighbors[oBase + 1] = Int32(t) }
                    else if triNeighbors[oBase + 2] == -1 { triNeighbors[oBase + 2] = Int32(t) }
                } else {
                    edgeToFirstTri[key] = Int32(t)
                }
            }
        }

        for _ in 0..<2 {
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

                // Find if >=2 neighbors agree on a candidate slot different from current
                var candidate: Int16 = -1
                if s0 >= 0 && (s0 == s1 || s0 == s2) && s0 != cur {
                    candidate = s0
                } else if s1 >= 0 && s1 == s2 && s1 != cur {
                    candidate = s1
                } else if cur == -1 {
                    // Fill unassigned triangle from any valid neighbor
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
                    kf: usedKFs[Int(candidate)],
                    margin: 0.012,
                    minDot: cur == -1 ? -0.05 : 0.12
                )

                if candScore > 0 && (cur == -1 || candScore >= triScore[t] * 0.52) {
                    nextSlot[t] = candidate
                    nextScore[t] = candScore
                }
            }

            triSlot = nextSlot
            triScore = nextScore
        }

        // Stage 4: Compute tight 4:3 UV-atlas layout (+1 neutral-gray fallback slot)
        let hasUnassigned = triSlot.contains(-1)
        let totalSlots = usedCount + (hasUnassigned ? 1 : 0)
        let fallbackSlot = usedCount

        let cols = max(1, Int(ceil(sqrt(Double(totalSlots)))))
        let rows = max(1, (totalSlots + cols - 1) / cols)

        let maxAtlasW = (totalSlots <= 9) ? 2400 : ((totalSlots <= 16) ? 3072 : 3840)
        let refAspect = Double(usedKFs[0].hdHeight) / Double(max(1, usedKFs[0].hdWidth))
        let rawTileW = min(usedKFs[0].hdWidth, maxAtlasW / cols)
        let tileW = max(128, (rawTileW / 4) * 4)
        let tileH = max(96, (Int((Double(tileW) * refAspect).rounded()) / 4) * 4)

        let atlasW = cols * tileW
        let atlasH = rows * tileH

        // Draw all used HD JPEG keyframes into a single CoreGraphics RGB atlas
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: atlasW,
            height: atlasH,
            bitsPerComponent: 8,
            bytesPerRow: atlasW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        // Neutral matte warm-gray background (also serves as the fallback slot for unseen triangles)
        ctx.setFillColor(red: 0.75, green: 0.77, blue: 0.79, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: atlasW, height: atlasH))

        for slot in 0..<usedCount {
            autoreleasepool {
                guard let jpg = usedKFs[slot].hdJPEGData,
                      let img = UIImage(data: jpg),
                      let cgImg = img.cgImage else { return }
                let col = slot % cols
                let row = slot / cols
                let px = col * tileW
                let pyFromTop = row * tileH
                // CGContext origin is bottom-left; map top-down row directly so SceneKit UV (0,0) = top-left!
                let cgY = atlasH - pyFromTop - tileH
                ctx.draw(cgImg, in: CGRect(x: px, y: cgY, width: tileW, height: tileH))
            }
        }

        guard let atlasCG = ctx.makeImage(),
              let atlasJPEG = UIImage(cgImage: atlasCG).jpegData(compressionQuality: 0.88) else {
            return nil
        }

        // Stage 5: Emit deduplicated vertices by (origVertexIndex, atlasSlot) with exact UV + RGB
        var outVertices: [SIMD3<Float>] = []
        var outNormals: [SIMD3<Float>] = []
        var outUVs: [SIMD2<Float>] = []
        var outColors: [SIMD3<Float>] = []
        var outIndices: [UInt32] = []

        outVertices.reserveCapacity(Int(Double(vCount) * 1.4))
        outNormals.reserveCapacity(Int(Double(vCount) * 1.4))
        outUVs.reserveCapacity(Int(Double(vCount) * 1.4))
        outColors.reserveCapacity(Int(Double(vCount) * 1.4))
        outIndices.reserveCapacity(triCount * 3)

        var vertSlotMap: [UInt64: UInt32] = [:]
        vertSlotMap.reserveCapacity(Int(Double(vCount) * 1.4))

        let invAtlasW = 1.0 / Float(atlasW)
        let invAtlasH = 1.0 / Float(atlasH)
        let fallbackRGB = SIMD3<Float>(0.75, 0.77, 0.79)
        let fallbackCol = fallbackSlot % cols
        let fallbackRow = fallbackSlot / cols
        let fallbackUV = SIMD2<Float>(
            (Float(fallbackCol * tileW) + Float(tileW) * 0.5) * invAtlasW,
            (Float(fallbackRow * tileH) + Float(tileH) * 0.5) * invAtlasH
        )

        @inline(__always)
        func sampleThumbRGB(_ kf: LidarColorKeyframe, u: Float, v: Float) -> SIMD3<Float> {
            let x = min(kf.rgbWidth - 1, max(0, Int(u * Float(kf.rgbWidth - 1))))
            let y = min(kf.rgbHeight - 1, max(0, Int(v * Float(kf.rgbHeight - 1))))
            let idx = (y * kf.rgbWidth + x) * 3
            let inv: Float = 1.0 / 255.0
            return SIMD3<Float>(
                Float(kf.rgbData[idx]) * inv,
                Float(kf.rgbData[idx + 1]) * inv,
                Float(kf.rgbData[idx + 2]) * inv
            )
        }

        for t in 0..<triCount {
            let i0 = src.indices[t * 3]
            let i1 = src.indices[t * 3 + 1]
            let i2 = src.indices[t * 3 + 2]
            guard Int(i0) < vCount, Int(i1) < vCount, Int(i2) < vCount else { continue }

            let assigned = Int(triSlot[t])
            let slot = (assigned >= 0 && assigned < usedCount) ? assigned : fallbackSlot

            let col = slot % cols
            let row = slot / cols
            let px = Float(col * tileW)
            let py = Float(row * tileH)
            let twF = Float(tileW)
            let thF = Float(tileH)

            for origIdx in [i0, i1, i2] {
                let mapKey = (UInt64(origIdx) << 16) | UInt64(slot & 0xFFFF)
                if let existing = vertSlotMap[mapKey] {
                    outIndices.append(existing)
                } else {
                    let vPos = src.vertices[Int(origIdx)]
                    let vNorm = src.normals[Int(origIdx)]

                    let uv: SIMD2<Float>
                    let colRGB: SIMD3<Float>

                    if slot < usedCount {
                        let kf = usedKFs[slot]
                        if let proj = project(vPos, into: kf) {
                            let uClamped = min(0.992, max(0.008, proj.u))
                            let vClamped = min(0.992, max(0.008, proj.v))
                            uv = SIMD2<Float>(
                                (px + uClamped * twF) * invAtlasW,
                                (py + vClamped * thF) * invAtlasH
                            )
                            colRGB = sampleThumbRGB(kf, u: uClamped, v: vClamped)
                        } else {
                            uv = fallbackUV
                            colRGB = fallbackRGB
                        }
                    } else {
                        uv = fallbackUV
                        colRGB = fallbackRGB
                    }

                    let newIdx = UInt32(outVertices.count)
                    vertSlotMap[mapKey] = newIdx
                    outVertices.append(vPos)
                    outNormals.append(vNorm)
                    outUVs.append(uv)
                    outColors.append(colRGB)
                    outIndices.append(newIdx)
                }
            }
        }

        guard !outVertices.isEmpty, outIndices.count >= 3 else { return nil }

        let texturedMesh = RawMeshData(
            vertices: outVertices,
            normals: outNormals,
            colors: outColors,
            texCoords: outUVs,
            texturePNGData: atlasJPEG,
            indices: outIndices
        )

        return BakeResult(
            mesh: texturedMesh,
            usedKeyframeCount: usedCount,
            atlasWidth: atlasW,
            atlasHeight: atlasH
        )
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
