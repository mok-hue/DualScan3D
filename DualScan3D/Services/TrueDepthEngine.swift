import Foundation
import Combine
import AVFoundation
import CoreVideo
import CoreGraphics
import CoreImage
import UIKit
import simd

struct TrueDepthCaptureSettings: Sendable {
    var minDepthMeters: Float = 0.14
    var maxDepthMeters: Float = 0.45
    var showHeatmap: Bool = true
    var solidBaseMode: Bool = false
    var smoothFilter: Bool = true
    var strideStep: Int = 1
    var edgeJumpThresholdMeters: Float = 0.012
    var sampleFrameCount: Int = 20
}

struct TrueDepthAccumulatedFrame: Sendable {
    let width: Int
    let height: Int
    let depthSamples: [[Float]] // width * height arrays
    let colorSumR: [Float]
    let colorSumG: [Float]
    let colorSumB: [Float]
    let colorCount: [Int]
    let photoTexturePNG: Data? // Crisp full-res RGB photo frame aligned with depth pixels
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    let settings: TrueDepthCaptureSettings
}

enum TrueDepthMeshBuilder {
    static func buildMesh(from acc: TrueDepthAccumulatedFrame) -> RawMeshData {
        let w = acc.width
        let h = acc.height
        let total = w * h
        let minRequiredSamples = max(2, Int(Float(acc.settings.sampleFrameCount) * 0.35))

        // 1. Temporal trimmed-mean denoising per pixel
        var cleanDepth = [Float](repeating: Float.nan, count: total)
        var cleanColor = [SIMD3<Float>](repeating: SIMD3<Float>(0.75, 0.75, 0.75), count: total)

        for i in 0..<total {
            let samples = acc.depthSamples[i]
            guard samples.count >= minRequiredSamples else { continue }
            let sorted = samples.sorted()
            let trim = sorted.count / 5
            let lo = trim
            let hi = max(lo + 1, sorted.count - trim)
            var sum: Float = 0
            for k in lo..<hi { sum += sorted[k] }
            cleanDepth[i] = sum / Float(hi - lo)

            let cc = acc.colorCount[i]
            if cc > 0 {
                let inv = 1.0 / Float(cc)
                cleanColor[i] = SIMD3<Float>(
                    min(1, max(0, acc.colorSumR[i] * inv)),
                    min(1, max(0, acc.colorSumG[i] * inv)),
                    min(1, max(0, acc.colorSumB[i] * inv))
                )
            }
        }

        // 2. Optional 3x3 edge-preserving spatial bilateral smoothing
        var finalDepth = cleanDepth
        if acc.settings.smoothFilter {
            let edgeTol: Float = 0.006 // 6 mm edge preservation
            for y in 1..<(h - 1) {
                for x in 1..<(w - 1) {
                    let idx = y * w + x
                    let zc = cleanDepth[idx]
                    guard zc.isFinite else { continue }
                    var weightedSum = zc * 2.0
                    var weightTotal: Float = 2.0
                    for dy in -1...1 {
                        for dx in -1...1 {
                            if dx == 0 && dy == 0 { continue }
                            let zn = cleanDepth[(y + dy) * w + (x + dx)]
                            if zn.isFinite {
                                let diff = abs(zn - zc)
                                if diff < edgeTol {
                                    let wt = (dx == 0 || dy == 0) ? Float(1.0) : Float(0.5)
                                    weightedSum += zn * wt
                                    weightTotal += wt
                                }
                            }
                        }
                    }
                    finalDepth[idx] = weightedSum / weightTotal
                }
            }
        }

        // 3. Back-project grid vertices + exact pixel-aligned UV coordinates
        let step = max(1, acc.settings.strideStep)
        let gw = (w + step - 1) / step
        let gh = (h + step - 1) / step

        var gridToVert = [Int32](repeating: -1, count: gw * gh)
        var vertices: [SIMD3<Float>] = []
        var colors: [SIMD3<Float>] = []
        var texCoords: [SIMD2<Float>] = []
        var depths: [Float] = []
        let est = (gw * gh) / 2
        vertices.reserveCapacity(est)
        colors.reserveCapacity(est)
        texCoords.reserveCapacity(est)
        depths.reserveCapacity(est)

        let invW = 1.0 / Float(w)
        let invH = 1.0 / Float(h)

        for gy in 0..<gh {
            let v = min(h - 1, gy * step)
            let vUV = (Float(v) + 0.5) * invH
            for gx in 0..<gw {
                let u = min(w - 1, gx * step)
                let idx = v * w + u
                let z = finalDepth[idx]
                guard z.isFinite, z > 0.05 else { continue }

                // Pinhole camera back-projection (sensor CV frame)
                let xCV = (Float(u) - acc.cx) * z / acc.fx
                let yCV = (Float(v) - acc.cy) * z / acc.fy

                // Right-handed portrait SceneKit/USDZ orientation (det = +1, non-mirrored real geometry)
                let pos = SIMD3<Float>(-yCV, -xCV, -z)
                let uUV = (Float(u) + 0.5) * invW

                gridToVert[gy * gw + gx] = Int32(vertices.count)
                vertices.append(pos)
                colors.append(cleanColor[idx])
                texCoords.append(SIMD2<Float>(uUV, vUV))
                depths.append(z)
            }
        }

        // 4. Triangulate grid quads, breaking edges across depth jumps
        let jumpLimit = acc.settings.edgeJumpThresholdMeters * Float(step)
        var indices: [UInt32] = []
        indices.reserveCapacity(vertices.count * 6)

        func addTriIfValid(_ a: Int32, _ b: Int32, _ c: Int32) {
            guard a >= 0, b >= 0, c >= 0 else { return }
            let ia = Int(a), ib = Int(b), ic = Int(c)
            let za = depths[ia], zb = depths[ib], zc = depths[ic]
            guard abs(za - zb) <= jumpLimit,
                  abs(zb - zc) <= jumpLimit,
                  abs(za - zc) <= jumpLimit else { return }

            // Ensure outward-facing normal (+Z toward viewer)
            let n = simd_cross(vertices[ib] - vertices[ia], vertices[ic] - vertices[ia])
            if n.z >= 0 {
                indices.append(UInt32(ia))
                indices.append(UInt32(ib))
                indices.append(UInt32(ic))
            } else {
                indices.append(UInt32(ia))
                indices.append(UInt32(ic))
                indices.append(UInt32(ib))
            }
        }

        for gy in 0..<(gh - 1) {
            for gx in 0..<(gw - 1) {
                let i00 = gridToVert[gy * gw + gx]
                let i10 = gridToVert[gy * gw + (gx + 1)]
                let i01 = gridToVert[(gy + 1) * gw + gx]
                let i11 = gridToVert[(gy + 1) * gw + (gx + 1)]

                addTriIfValid(i00, i01, i10)
                addTriIfValid(i10, i01, i11)
            }
        }

        // 5. Optional Solid Base Mode (watertight printable relief)
        if acc.settings.solidBaseMode, !vertices.isEmpty, indices.count >= 3 {
            let frontVertCount = vertices.count
            let frontTriCount = indices.count / 3

            var minZ = vertices[0].z
            for v in vertices { minZ = min(minZ, v.z) }
            let backZ = minZ - 0.004 // 4 mm solid base wall

            // Duplicate front vertices onto back plane (keep edge UV so side walls seamlessly blend rim color)
            let backColor = SIMD3<Float>(0.55, 0.58, 0.64)
            for i in 0..<frontVertCount {
                let fv = vertices[i]
                vertices.append(SIMD3<Float>(fv.x, fv.y, backZ))
                colors.append(backColor)
                texCoords.append(texCoords[i])
            }

            // Track directed edges to find open silhouette boundary
            struct EdgeKey: Hashable {
                let u: UInt32
                let v: UInt32
            }
            var edgeCounts: [EdgeKey: Int] = [:]
            edgeCounts.reserveCapacity(frontTriCount * 3)

            for t in 0..<frontTriCount {
                let a = indices[t * 3]
                let b = indices[t * 3 + 1]
                let c = indices[t * 3 + 2]
                edgeCounts[EdgeKey(u: a, v: b), default: 0] += 1
                edgeCounts[EdgeKey(u: b, v: c), default: 0] += 1
                edgeCounts[EdgeKey(u: c, v: a), default: 0] += 1

                // Back-face triangle (reversed winding -> -Z normal)
                let ba = a + UInt32(frontVertCount)
                let bb = b + UInt32(frontVertCount)
                let bc = c + UInt32(frontVertCount)
                indices.append(ba)
                indices.append(bc)
                indices.append(bb)
            }

            // Stitch boundary edges with side walls
            let offset = UInt32(frontVertCount)
            for (edge, count) in edgeCounts {
                guard count == 1 else { continue }
                let opposite = EdgeKey(u: edge.v, v: edge.u)
                if edgeCounts[opposite] == nil {
                    let a = edge.u
                    let b = edge.v
                    let aBack = a + offset
                    let bBack = b + offset
                    indices.append(a)
                    indices.append(aBack)
                    indices.append(b)

                    indices.append(b)
                    indices.append(aBack)
                    indices.append(bBack)
                }
            }
        }

        var mesh = RawMeshData(
            vertices: vertices,
            normals: [],
            colors: colors,
            texCoords: acc.photoTexturePNG != nil ? texCoords : nil,
            texturePNGData: acc.photoTexturePNG,
            indices: indices
        )
        mesh.centerAtOrigin()
        mesh.computeSmoothNormalsIfNeeded(force: true)
        return mesh
    }
}

// MARK: - Thread-safe Capture Controller
private final class TrueDepthCaptureController: NSObject, AVCaptureDataOutputSynchronizerDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.dualscan3d.truedepth.capture", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private var synchronizer: AVCaptureDataOutputSynchronizer?

    private let lock = NSLock()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])
    private var settings = TrueDepthCaptureSettings()
    private var isCapturingBurst = false
    private var capturedFrameCount = 0
    private var depthW = 0
    private var depthH = 0
    private var depthSamples: [[Float]] = []
    private var colorSumR: [Float] = []
    private var colorSumG: [Float] = []
    private var colorSumB: [Float] = []
    private var colorCount: [Int] = []
    private var capturedPhotoPNG: Data?
    private var bestPhotoSharpness: Float = -1
    private var lastFX: Float = 520
    private var lastFY: Float = 520
    private var lastCX: Float = 320
    private var lastCY: Float = 240
    private var lastPreviewTimestamp: CFTimeInterval = 0

    var onPreviewUpdate: ((UIImage, Int?, Int, String) -> Void)?
    var onBurstProgress: ((Double) -> Void)?
    var onBurstCompleted: ((TrueDepthAccumulatedFrame) -> Void)?
    var onError: ((String) -> Void)?

    func updateSettings(_ newSettings: TrueDepthCaptureSettings) {
        lock.lock()
        settings = newSettings
        lock.unlock()
    }

    func start() {
        queue.async { [weak self] in
            self?.configureAndRun()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func beginBurstCapture() {
        lock.lock()
        isCapturingBurst = true
        capturedFrameCount = 0
        depthSamples = []
        colorSumR = []
        colorSumG = []
        colorSumB = []
        colorCount = []
        capturedPhotoPNG = nil
        bestPhotoSharpness = -1
        depthW = 0
        depthH = 0
        lock.unlock()
    }

    func cancelBurstCapture() {
        lock.lock()
        isCapturingBurst = false
        capturedFrameCount = 0
        depthSamples = []
        capturedPhotoPNG = nil
        bestPhotoSharpness = -1
        lock.unlock()
    }

    private func computeBGRASharpness(from videoBase: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int) -> Float {
        guard width > 40, height > 40 else { return 0 }
        let ptr = videoBase.assumingMemoryBound(to: UInt8.self)
        let x0 = width / 4, x1 = (width * 3) / 4
        let y0 = height / 4, y1 = (height * 3) / 4
        let sx = max(2, (x1 - x0) / 56)
        let sy = max(2, (y1 - y0) / 44)
        let d = max(1, width / 960)

        var sum: Double = 0
        var cnt = 0
        var y = y0
        while y < y1 {
            let rC = ptr.advanced(by: y * bytesPerRow)
            let rU = ptr.advanced(by: max(0, y - d) * bytesPerRow)
            let rD = ptr.advanced(by: min(height - 1, y + d) * bytesPerRow)
            var x = x0
            while x < x1 {
                // Green channel is the sharpest proxy for luminance in BGRA
                let c = Int(rC[x * 4 + 1])
                let l = Int(rC[max(0, x - d) * 4 + 1])
                let r = Int(rC[min(width - 1, x + d) * 4 + 1])
                let u = Int(rU[x * 4 + 1])
                let dn = Int(rD[x * 4 + 1])
                sum += Double(abs(4 * c - l - r - u - dn))
                cnt += 1
                x += sx
            }
            y += sy
        }
        return cnt > 0 ? Float(sum / Double(cnt)) : 0
    }

    private func encodeCrispPhotoTexturePNG(from videoPixelBuffer: CVPixelBuffer) -> Data? {
        let w = CVPixelBufferGetWidth(videoPixelBuffer)
        let h = CVPixelBufferGetHeight(videoPixelBuffer)
        guard w > 0, h > 0 else { return nil }

        // Keep native Full-Res front-camera texture (no 1280px cap!) with gentle GPU sharpening
        var ciImage = CIImage(cvPixelBuffer: videoPixelBuffer)
        let targetExtent = ciImage.extent

        if let sharp = CIFilter(name: "CIUnsharpMask") {
            sharp.setValue(ciImage, forKey: kCIInputImageKey)
            sharp.setValue(1.0, forKey: kCIInputRadiusKey)
            sharp.setValue(0.35, forKey: kCIInputIntensityKey)
            if let out = sharp.outputImage {
                ciImage = out
            }
        }

        guard let cgImg = ciContext.createCGImage(ciImage, from: targetExtent) else { return nil }
        let ui = UIImage(cgImage: cgImg)
        // High-quality JPEG (0.94) for >1600px full-res frames keeps USDZ crisp & fast; lossless PNG for smaller frames
        return (max(w, h) > 1600) ? ui.jpegData(compressionQuality: 0.94) : ui.pngData()
    }

    private func configureAndRun() {
        if session.isRunning { return }

        guard let device = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) else {
            onError?("Фронтальная камера TrueDepth не найдена на этом устройстве.")
            return
        }

        // Select best video format that supports DepthFloat32 (prefer 4:3, high depth res)
        var bestVideoFormat: AVCaptureDevice.Format?
        var bestDepthFormat: AVCaptureDevice.Format?
        var bestScore: Int = -1

        for format in device.formats {
            let depthFormats = format.supportedDepthDataFormats.filter { df in
                let sub = CMFormatDescriptionGetMediaSubType(df.formatDescription)
                return sub == kCVPixelFormatType_DepthFloat32 || sub == kCVPixelFormatType_DisparityFloat32
            }
            guard !depthFormats.isEmpty else { continue }
            let vDims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard vDims.width <= 3840 else { continue }

            for df in depthFormats {
                let dDims = CMVideoFormatDescriptionGetDimensions(df.formatDescription)
                let sub = CMFormatDescriptionGetMediaSubType(df.formatDescription)
                let isDepth32 = (sub == kCVPixelFormatType_DepthFloat32) ? 5000 : 0
                let is4by3 = (abs(Double(vDims.width) / Double(max(1, vDims.height)) - 4.0 / 3.0) < 0.05) ? 2000 : 0
                // Prefer maximum depth resolution (640x480) + Full-Res RGB texture (1920x1440 / 3088x2316)
                let score = Int(dDims.width) * 20 + isDepth32 + is4by3 + Int(vDims.width)
                if score > bestScore {
                    bestScore = score
                    bestVideoFormat = format
                    bestDepthFormat = df
                }
            }
        }

        guard let chosenVideo = bestVideoFormat, let chosenDepth = bestDepthFormat else {
            onError?("Камера TrueDepth не поддерживает подходящий формат глубины.")
            return
        }

        session.beginConfiguration()
        session.sessionPreset = .inputPriority

        for inp in session.inputs { session.removeInput(inp) }
        for out in session.outputs { session.removeOutput(out) }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                onError?("Не удалось подключить вход TrueDepth-камеры.")
                return
            }
            session.addInput(input)

            try device.lockForConfiguration()
            device.activeFormat = chosenVideo
            device.activeDepthDataFormat = chosenDepth
            device.unlockForConfiguration()

            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            guard session.canAddOutput(videoOutput) else {
                session.commitConfiguration()
                onError?("Не удалось добавить видеопоток.")
                return
            }
            session.addOutput(videoOutput)

            depthOutput.isFilteringEnabled = true
            depthOutput.alwaysDiscardsLateDepthData = true
            guard session.canAddOutput(depthOutput) else {
                session.commitConfiguration()
                onError?("Не удалось добавить поток глубины.")
                return
            }
            session.addOutput(depthOutput)

            // Keep raw unrotated, unmirrored sensor alignment for pixel-exact calibration!
            if let vConn = videoOutput.connection(with: .video), vConn.isVideoMirroringSupported {
                vConn.isVideoMirrored = false
            }
            if let dConn = depthOutput.connection(with: .depthData) {
                dConn.isEnabled = true
                if dConn.isVideoMirroringSupported {
                    dConn.isVideoMirrored = false
                }
            }

            synchronizer = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOutput, depthOutput])
            synchronizer?.setDelegate(self, queue: queue)

            session.commitConfiguration()
            session.startRunning()
        } catch {
            session.commitConfiguration()
            onError?("Ошибка запуска TrueDepth: \(error.localizedDescription)")
        }
    }

    func dataOutputSynchronizer(
        _ synchronizer: AVCaptureDataOutputSynchronizer,
        didOutput synchronizedDataCollection: AVCaptureSynchronizedDataCollection
    ) {
        guard let syncedDepth = synchronizedDataCollection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
              !syncedDepth.depthDataWasDropped,
              let syncedVideo = synchronizedDataCollection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
              !syncedVideo.sampleBufferWasDropped,
              let videoPixelBuffer = CMSampleBufferGetImageBuffer(syncedVideo.sampleBuffer) else {
            return
        }

        let depthData = syncedDepth.depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let depthMap = depthData.depthDataMap

        let w = CVPixelBufferGetWidth(depthMap)
        let h = CVPixelBufferGetHeight(depthMap)
        let vw = CVPixelBufferGetWidth(videoPixelBuffer)
        let vh = CVPixelBufferGetHeight(videoPixelBuffer)
        guard w > 0, h > 0, vw > 0, vh > 0 else { return }

        // Calibration intrinsics scaled to depth buffer dimensions
        var fx = Float(w) * 0.92
        var fy = Float(w) * 0.92
        var cx = Float(w) * 0.5
        var cy = Float(h) * 0.5
        if let calib = depthData.cameraCalibrationData {
            let ref = calib.intrinsicMatrixReferenceDimensions
            if ref.width > 0 && ref.height > 0 {
                let sx = Float(w) / Float(ref.width)
                let sy = Float(h) / Float(ref.height)
                let m = calib.intrinsicMatrix
                fx = m.columns.0.x * sx
                fy = m.columns.1.y * sy
                cx = m.columns.2.x * sx
                cy = m.columns.2.y * sy
            }
        }

        lock.lock()
        let curSettings = settings
        let capturing = isCapturingBurst
        lock.unlock()

        var needEncodeSharpPhoto = false
        var candidateSharpness: Float = -1
        var burstJustFinished = false
        var burstProgressVal: Double? = nil

        // Lock buffers for fast CPU sampling only; unlock before GPU CIContext encoding
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        CVPixelBufferLockBaseAddress(videoPixelBuffer, .readOnly)

        if let depthBase = CVPixelBufferGetBaseAddress(depthMap),
           let videoBase = CVPixelBufferGetBaseAddress(videoPixelBuffer) {
            let depthBytesPerRow = CVPixelBufferGetBytesPerRow(depthMap)
            let videoBytesPerRow = CVPixelBufferGetBytesPerRow(videoPixelBuffer)
            let minZ = curSettings.minDepthMeters
            let maxZ = max(minZ + 0.05, curSettings.maxDepthMeters)

            if capturing {
                let target = max(5, curSettings.sampleFrameCount)
                let frameSharp = computeBGRASharpness(from: videoBase, width: vw, height: vh, bytesPerRow: videoBytesPerRow)

                lock.lock()
                if isCapturingBurst {
                    if depthW != w || depthH != h || depthSamples.count != w * h {
                        depthW = w
                        depthH = h
                        depthSamples = Array(repeating: [], count: w * h)
                        colorSumR = Array(repeating: 0, count: w * h)
                        colorSumG = Array(repeating: 0, count: w * h)
                        colorSumB = Array(repeating: 0, count: w * h)
                        colorCount = Array(repeating: 0, count: w * h)
                        capturedPhotoPNG = nil
                        bestPhotoSharpness = -1
                        capturedFrameCount = 0
                    }

                    lastFX = fx; lastFY = fy; lastCX = cx; lastCY = cy

                    if capturedFrameCount >= 3 && capturedFrameCount <= max(4, target - 2) {
                        if capturedPhotoPNG == nil || frameSharp > bestPhotoSharpness {
                            needEncodeSharpPhoto = true
                            candidateSharpness = frameSharp
                        }
                    }

                    let vPtrBase = videoBase.assumingMemoryBound(to: UInt8.self)
                    for y in 0..<h {
                        let dRow = depthBase.advanced(by: y * depthBytesPerRow).assumingMemoryBound(to: Float.self)
                        let vy = min(vh - 1, (y * vh) / h)
                        let vRow = vPtrBase.advanced(by: vy * videoBytesPerRow)
                        for x in 0..<w {
                            let z = dRow[x]
                            if z.isFinite && z >= minZ && z <= maxZ {
                                let idx = y * w + x
                                depthSamples[idx].append(z)
                                let vx = min(vw - 1, (x * vw) / w)
                                let px = vx * 4
                                colorSumB[idx] += Float(vRow[px]) / 255.0
                                colorSumG[idx] += Float(vRow[px + 1]) / 255.0
                                colorSumR[idx] += Float(vRow[px + 2]) / 255.0
                                colorCount[idx] += 1
                            }
                        }
                    }

                    capturedFrameCount += 1
                    burstProgressVal = min(1.0, Double(capturedFrameCount) / Double(target))

                    if capturedFrameCount >= target {
                        if capturedPhotoPNG == nil {
                            needEncodeSharpPhoto = true
                            candidateSharpness = frameSharp
                        }
                        burstJustFinished = true
                    }
                }
                lock.unlock()
            }
        }

        CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
        CVPixelBufferUnlockBaseAddress(videoPixelBuffer, .readOnly)

        // Encode sharpest full-res photo texture with GPU CIContext while buffers & locks are completely free
        if needEncodeSharpPhoto {
            var encodedData: Data?
            autoreleasepool {
                encodedData = encodeCrispPhotoTexturePNG(from: videoPixelBuffer)
            }
            if let encodedData {
                lock.lock()
                if capturedPhotoPNG == nil || candidateSharpness >= bestPhotoSharpness {
                    capturedPhotoPNG = encodedData
                    bestPhotoSharpness = candidateSharpness
                }
                lock.unlock()
            }
        }

        if let progressVal = burstProgressVal {
            onBurstProgress?(progressVal)
        }

        if burstJustFinished {
            var completedPayload: TrueDepthAccumulatedFrame?
            lock.lock()
            if isCapturingBurst {
                isCapturingBurst = false
                completedPayload = TrueDepthAccumulatedFrame(
                    width: w,
                    height: h,
                    depthSamples: depthSamples,
                    colorSumR: colorSumR,
                    colorSumG: colorSumG,
                    colorSumB: colorSumB,
                    colorCount: colorCount,
                    photoTexturePNG: capturedPhotoPNG,
                    fx: lastFX,
                    fy: lastFY,
                    cx: lastCX,
                    cy: lastCY,
                    settings: curSettings
                )
                depthSamples = []
                capturedPhotoPNG = nil
                bestPhotoSharpness = -1
            }
            lock.unlock()
            if let payload = completedPayload {
                onBurstCompleted?(payload)
            }
        }

        // Throttled live heatmap preview (~20 fps)
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastPreviewTimestamp >= 0.048 else { return }
        lastPreviewTimestamp = now

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        CVPixelBufferLockBaseAddress(videoPixelBuffer, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
            CVPixelBufferUnlockBaseAddress(videoPixelBuffer, .readOnly)
        }
        guard let depthBase = CVPixelBufferGetBaseAddress(depthMap),
              let videoBase = CVPixelBufferGetBaseAddress(videoPixelBuffer) else { return }
        let depthBytesPerRow = CVPixelBufferGetBytesPerRow(depthMap)
        let videoBytesPerRow = CVPixelBufferGetBytesPerRow(videoPixelBuffer)
        let minZ = curSettings.minDepthMeters
        let maxZ = max(minZ + 0.05, curSettings.maxDepthMeters)

        // Center rangefinder (median of 5x5 block)
        var centerVals: [Float] = []
        let midX = w / 2
        let midY = h / 2
        for dy in -2...2 {
            let yy = max(0, min(h - 1, midY + dy))
            let dRow = depthBase.advanced(by: yy * depthBytesPerRow).assumingMemoryBound(to: Float.self)
            for dx in -2...2 {
                let xx = max(0, min(w - 1, midX + dx))
                let z = dRow[xx]
                if z.isFinite && z > 0.05 && z < 3.0 {
                    centerVals.append(z)
                }
            }
        }
        let centerMM: Int? = centerVals.isEmpty ? nil : Int((centerVals.sorted()[centerVals.count / 2] * 1000).rounded())

        // Render preview buffer at half-res (320x240) for silky performance
        let pStep = max(1, w / 320)
        let pw = w / pStep
        let ph = h / pStep
        var rgba = [UInt8](repeating: 255, count: pw * ph * 4)
        let vPtrBase = videoBase.assumingMemoryBound(to: UInt8.self)
        var validCount = 0

        for py in 0..<ph {
            let y = py * pStep
            let dRow = depthBase.advanced(by: y * depthBytesPerRow).assumingMemoryBound(to: Float.self)
            let vy = min(vh - 1, (y * vh) / h)
            let vRow = vPtrBase.advanced(by: vy * videoBytesPerRow)
            for px in 0..<pw {
                let x = px * pStep
                let vx = min(vw - 1, (x * vw) / w)
                let vOff = vx * 4
                let vb = Float(vRow[vOff])
                let vg = Float(vRow[vOff + 1])
                let vr = Float(vRow[vOff + 2])

                let z = dRow[x]
                let outIdx = (py * pw + px) * 4

                if z.isFinite && z >= minZ && z <= maxZ {
                    validCount += 1
                    if curSettings.showHeatmap {
                        let t = min(1.0, max(0.0, (z - minZ) / (maxZ - minZ)))
                        let hr: Float
                        let hg: Float
                        let hb: Float
                        if t < 0.5 {
                            let u = t * 2.0
                            hr = 30 * (1 - u) + 52 * u
                            hg = 230 * (1 - u) + 211 * u
                            hb = 255 * (1 - u) + 153 * u
                        } else {
                            let u = (t - 0.5) * 2.0
                            hr = 52 * (1 - u) + 251 * u
                            hg = 211 * (1 - u) + 175 * u
                            hb = 153 * (1 - u) + 45 * u
                        }
                        rgba[outIdx]     = UInt8(min(255, vr * 0.45 + hr * 0.55))
                        rgba[outIdx + 1] = UInt8(min(255, vg * 0.45 + hg * 0.55))
                        rgba[outIdx + 2] = UInt8(min(255, vb * 0.45 + hb * 0.55))
                    } else {
                        rgba[outIdx]     = UInt8(vr)
                        rgba[outIdx + 1] = UInt8(vg)
                        rgba[outIdx + 2] = UInt8(vb)
                    }
                } else {
                    rgba[outIdx]     = UInt8(vr * 0.28)
                    rgba[outIdx + 1] = UInt8(vg * 0.28)
                    rgba[outIdx + 2] = UInt8(vb * 0.28)
                }
            }
        }

        let validPercent = Int((Double(validCount) / Double(max(1, pw * ph)) * 100.0).rounded())
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

        let cgImage: CGImage? = rgba.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return nil }
            guard let ctx = CGContext(
                data: UnsafeMutableRawPointer(mutating: ptr),
                width: pw,
                height: ph,
                bitsPerComponent: 8,
                bytesPerRow: pw * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else { return nil }
            return ctx.makeImage()
        }

        if let cgImage {
            let uiImage = UIImage(cgImage: cgImage, scale: 1.0, orientation: .leftMirrored)
            onPreviewUpdate?(uiImage, centerMM, validPercent, "\(w)×\(h)")
        }
    }
}

// MARK: - MainActor ViewModel
@MainActor
final class TrueDepthViewModel: ObservableObject {
    @Published var previewImage: UIImage?
    @Published var centerDepthMM: Int?
    @Published var validPixelPercent: Int = 0
    @Published var resolutionText: String = "TrueDepth"

    @Published var minDepthCM: Double = 14 { didSet { syncSettings() } }
    @Published var maxDepthCM: Double = 45 { didSet { syncSettings() } }
    @Published var showHeatmap: Bool = true { didSet { syncSettings() } }
    @Published var useTimer3s: Bool = true
    @Published var solidBaseMode: Bool = false { didSet { syncSettings() } }
    @Published var smoothFilter: Bool = true { didSet { syncSettings() } }
    @Published var strideStep: Int = 1 { didSet { syncSettings() } }

    @Published var countdownRemaining: Int = 0
    @Published var isCapturing: Bool = false
    @Published var captureProgress: Double = 0
    @Published var isProcessing: Bool = false
    @Published var errorMessage: String?

    private let controller = TrueDepthCaptureController()
    private var countdownTask: Task<Void, Never>?
    private var onScanComplete: ((RawMeshData) -> Void)?

    init() {
        controller.onPreviewUpdate = { [weak self] img, centerMM, validPct, resText in
            Task { @MainActor [weak self] in
                self?.previewImage = img
                self?.centerDepthMM = centerMM
                self?.validPixelPercent = validPct
                self?.resolutionText = resText
            }
        }
        controller.onBurstProgress = { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.captureProgress = progress
            }
        }
        controller.onBurstCompleted = { [weak self] accumulated in
            Task { @MainActor [weak self] in
                self?.handleAccumulatedFrame(accumulated)
            }
        }
        controller.onError = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.errorMessage = msg
            }
        }
        syncSettings()
    }

    func syncSettings() {
        let s = TrueDepthCaptureSettings(
            minDepthMeters: Float(minDepthCM / 100.0),
            maxDepthMeters: Float(max(minDepthCM + 5, maxDepthCM) / 100.0),
            showHeatmap: showHeatmap,
            solidBaseMode: solidBaseMode,
            smoothFilter: smoothFilter,
            strideStep: strideStep,
            edgeJumpThresholdMeters: 0.012,
            sampleFrameCount: 20
        )
        controller.updateSettings(s)
    }

    func startCamera() {
        errorMessage = nil
        syncSettings()
        controller.start()
    }

    func stopCamera() {
        countdownTask?.cancel()
        countdownTask = nil
        controller.cancelBurstCapture()
        controller.stop()
    }

    func triggerScan(onComplete: @escaping (RawMeshData) -> Void) {
        guard !isCapturing, !isProcessing, countdownRemaining == 0 else { return }
        self.onScanComplete = onComplete
        syncSettings()

        if useTimer3s {
            countdownTask = Task {
                let tick = UIImpactFeedbackGenerator(style: .medium)
                for sec in stride(from: 3, through: 1, by: -1) {
                    if Task.isCancelled { return }
                    countdownRemaining = sec
                    tick.impactOccurred()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                if Task.isCancelled { return }
                countdownRemaining = 0
                startBurstNow()
            }
        } else {
            startBurstNow()
        }
    }

    func cancelActiveScan() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownRemaining = 0
        isCapturing = false
        captureProgress = 0
        controller.cancelBurstCapture()
    }

    private func startBurstNow() {
        let heavy = UIImpactFeedbackGenerator(style: .heavy)
        heavy.impactOccurred()
        isCapturing = true
        captureProgress = 0
        controller.beginBurstCapture()
    }

    private func handleAccumulatedFrame(_ accumulated: TrueDepthAccumulatedFrame) {
        isCapturing = false
        isProcessing = true

        Task.detached(priority: .userInitiated) {
            let mesh = TrueDepthMeshBuilder.buildMesh(from: accumulated)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isProcessing = false
                if mesh.isEmpty {
                    self.errorMessage = "В заданной зоне дистанции не найдено достаточно 3D-точек. Подвиньте объект ближе или расширьте диапазон."
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    self.onScanComplete?(mesh)
                }
            }
        }
    }
}
