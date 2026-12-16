import Foundation
import Combine
import SwiftUI
import UIKit
import AVFoundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision

// MARK: - Vision AI Background Masker for Turntable Photogrammetry
enum TurntableBackgroundMasker {
    /// Removes static room/desk background from each photo using Apple Vision (iOS 17+)
    /// while preserving EXIF camera focal-length metadata so PhotogrammetrySession solves poses cleanly.
    static func maskDirectory(
        inputURLs: [URL],
        outputDir: URL,
        progressHandler: @escaping @Sendable (Int, Int) -> Void
    ) throws -> Int {
        let fm = FileManager.default
        if !fm.fileExists(atPath: outputDir.path) {
            try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        }

        let ciContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])
        let total = inputURLs.count
        var maskedSuccessCount = 0

        for (idx, srcURL) in inputURLs.enumerated() {
            if Task.isCancelled { throw CancellationError() }

            let dstName = String(format: "masked_%04d.jpg", idx + 1)
            let dstURL = outputDir.appendingPathComponent(dstName)

            autoreleasepool {
                if maskSingleImage(from: srcURL, to: dstURL, ciContext: ciContext) {
                    maskedSuccessCount += 1
                } else {
                    // Fallback: copy original photo untouched so frame isn't lost
                    let fallbackURL = outputDir.appendingPathComponent(srcURL.lastPathComponent)
                    try? fm.copyItem(at: srcURL, to: fallbackURL)
                }
            }

            progressHandler(idx + 1, total)
        }

        return maskedSuccessCount
    }

    private static func maskSingleImage(from srcURL: URL, to dstURL: URL, ciContext: CIContext) -> Bool {
        // Load upright CIImage so Vision mask and RGB pixels share exact .up orientation
        guard let origCI = CIImage(contentsOf: srcURL, options: [.applyOrientationProperty: true]) else {
            return false
        }

        let extent = origCI.extent
        guard extent.width > 32, extent.height > 32 else { return false }

        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(ciImage: origCI, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return false
        }

        guard let observation = request.results?.first,
              !observation.allInstances.isEmpty,
              let maskBuffer = try? observation.generateScaledMaskForImage(
                forInstances: observation.allInstances,
                from: handler
              ) else {
            return false
        }

        var maskCI = CIImage(cvPixelBuffer: maskBuffer)
        // Align mask extent strictly to origCI extent
        if maskCI.extent.width != extent.width || maskCI.extent.height != extent.height {
            let sx = extent.width / max(1, maskCI.extent.width)
            let sy = extent.height / max(1, maskCI.extent.height)
            maskCI = maskCI.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }
        if maskCI.extent.origin != extent.origin {
            maskCI = maskCI.transformed(by: CGAffineTransform(
                translationX: extent.origin.x - maskCI.extent.origin.x,
                y: extent.origin.y - maskCI.extent.origin.y
            ))
        }

        // Gently dilate mask (+4 px) and feather edges (1.4 px) so thin object silhouettes aren't clipped
        if let dilate = CIFilter(name: "CIMorphologyMaximum") {
            dilate.setValue(maskCI, forKey: kCIInputImageKey)
            dilate.setValue(4.0, forKey: kCIInputRadiusKey)
            if let out = dilate.outputImage {
                maskCI = out.cropped(to: extent)
            }
        }
        if let feather = CIFilter(name: "CIGaussianBlur") {
            feather.setValue(maskCI, forKey: kCIInputImageKey)
            feather.setValue(1.4, forKey: kCIInputRadiusKey)
            if let out = feather.outputImage {
                maskCI = out.cropped(to: extent)
            }
        }

        // Composite isolated object onto uniform pure-black background (zero static background keypoints!)
        let blackBG = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        guard let blend = CIFilter(name: "CIBlendWithMask") else { return false }
        blend.setValue(origCI, forKey: kCIInputImageKey)
        blend.setValue(blackBG, forKey: kCIInputBackgroundImageKey)
        blend.setValue(maskCI, forKey: kCIInputMaskImageKey)

        guard let blended = blend.outputImage?.cropped(to: extent),
              let cgImage = ciContext.createCGImage(blended, from: extent) else {
            return false
        }

        // Preserve EXIF focal length & lens metadata while normalizing orientation to upright (.up = 1)
        var outProperties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.94,
            kCGImagePropertyOrientation: 1
        ]
        if let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            if let exif = props[kCGImagePropertyExifDictionary] {
                outProperties[kCGImagePropertyExifDictionary] = exif
            }
            if let exifAux = props[kCGImagePropertyExifAuxDictionary] {
                outProperties[kCGImagePropertyExifAuxDictionary] = exifAux
            }
            if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                outProperties[kCGImagePropertyTIFFDictionary] = tiff
            }
        }

        guard let dest = CGImageDestinationCreateWithURL(
            dstURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(dest, cgImage, outProperties as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }
}

// MARK: - Camera Preview UIViewRepresentable (Tap-to-Focus + Safe Screen Framing)
final class TurntablePreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }

    var onTapDevicePoint: ((CGPoint, CGPoint) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        previewLayer.videoGravity = .resizeAspectFill
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let conn = previewLayer.connection, conn.isVideoRotationAngleSupported(90) {
            conn.videoRotationAngle = 90
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let viewPt = gesture.location(in: self)
        let devicePt = previewLayer.captureDevicePointConverted(fromLayerPoint: viewPt)
        onTapDevicePoint?(devicePt, viewPt)
    }
}

struct TurntableCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let onTapFocus: (CGPoint, CGPoint) -> Void

    func makeUIView(context: Context) -> TurntablePreviewUIView {
        let view = TurntablePreviewUIView()
        view.previewLayer.session = session
        view.onTapDevicePoint = onTapFocus
        return view
    }

    func updateUIView(_ uiView: TurntablePreviewUIView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.onTapDevicePoint = onTapFocus
    }
}

// MARK: - Thread-safe AVCaptureSession Controller for Turntable Photography
final class TurntableCameraController: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()

    private let queue = DispatchQueue(label: "com.dualscan3d.turntable.camera", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private var activeDevice: AVCaptureDevice?
    private var supportsDepthDelivery = false

    private let stateLock = NSLock()
    private var inFlightPhoto = false
    private var pendingCompletion: ((Result<(data: Data, ext: String, thumb: UIImage?), Error>) -> Void)?

    var onReadyState: ((Bool, Bool) -> Void)? // (hasLiDARDepth, hasTorch)
    var onLockChanged: ((Bool) -> Void)?
    var onError: ((String) -> Void)?

    func start() {
        queue.async { [weak self] in
            self?.configureAndRun()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            if let dev = self.activeDevice, dev.hasTorch, dev.torchMode != .off {
                try? dev.lockForConfiguration()
                dev.torchMode = .off
                dev.unlockForConfiguration()
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    private func configureAndRun() {
        if session.isRunning { return }

        // Prefer LiDAR Depth Camera on Pro iPhones so 12MP HEIC embeds real metric depth!
        let chosenDevice: AVCaptureDevice? =
            AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(for: .video)

        guard let device = chosenDevice else {
            onError?("Задняя камера не найдена на этом устройстве.")
            return
        }

        session.beginConfiguration()
        session.sessionPreset = .photo

        for inp in session.inputs { session.removeInput(inp) }
        for out in session.outputs { session.removeOutput(out) }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                onError?("Не удалось подключить камеру.")
                return
            }
            session.addInput(input)

            guard session.canAddOutput(photoOutput) else {
                session.commitConfiguration()
                onError?("Не удалось настроить фотозахват.")
                return
            }
            session.addOutput(photoOutput)

            if photoOutput.isDepthDataDeliverySupported {
                photoOutput.isDepthDataDeliveryEnabled = true
                supportsDepthDelivery = true
            } else {
                supportsDepthDelivery = false
            }

            if let conn = photoOutput.connection(with: .video), conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }

            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            device.unlockForConfiguration()

            activeDevice = device
            session.commitConfiguration()
            session.startRunning()

            onReadyState?(supportsDepthDelivery, device.hasTorch)
        } catch {
            session.commitConfiguration()
            onError?("Ошибка запуска камеры: \(error.localizedDescription)")
        }
    }

    func focusAndExpose(at devicePoint: CGPoint, thenLock: Bool) {
        queue.async { [weak self] in
            guard let self, let device = self.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                }
                if device.isExposureModeSupported(.autoExpose) {
                    device.exposureMode = .autoExpose
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.unlockForConfiguration()

                if thenLock {
                    self.queue.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        self?.setAEAFWhiteBalanceLocked(true)
                    }
                } else {
                    self.onLockChanged?(false)
                }
            } catch {
                // Ignore transient configuration lock error
            }
        }
    }

    func setAEAFWhiteBalanceLocked(_ locked: Bool) {
        queue.async { [weak self] in
            guard let self, let device = self.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                if locked {
                    if device.isFocusModeSupported(.locked) {
                        device.focusMode = .locked
                    }
                    if device.isExposureModeSupported(.locked) {
                        device.exposureMode = .locked
                    }
                    if device.isWhiteBalanceModeSupported(.locked) {
                        device.whiteBalanceMode = .locked
                    }
                } else {
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        device.whiteBalanceMode = .continuousAutoWhiteBalance
                    }
                }
                device.unlockForConfiguration()
                self.onLockChanged?(locked)
            } catch {
                // Ignore
            }
        }
    }

    func setZoomFactor(_ factor: CGFloat) {
        queue.async { [weak self] in
            guard let self, let device = self.activeDevice else { return }
            let maxZoom = min(3.0, device.activeFormat.videoMaxZoomFactor)
            let clamped = max(1.0, min(maxZoom, factor))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
            } catch {
                // Ignore
            }
        }
    }

    func setTorchEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, let device = self.activeDevice, device.hasTorch else { return }
            do {
                try device.lockForConfiguration()
                if enabled {
                    try device.setTorchModeOn(level: 0.75)
                } else {
                    device.torchMode = .off
                }
                device.unlockForConfiguration()
            } catch {
                // Ignore
            }
        }
    }

    func captureSinglePhoto(completion: @escaping (Result<(data: Data, ext: String, thumb: UIImage?), Error>) -> Void) {
        queue.async { [weak self] in
            guard let self, self.session.isRunning else {
                completion(.failure(NSError(domain: "Turntable", code: -1, userInfo: [NSLocalizedDescriptionKey: "Камера не активна."])))
                return
            }

            self.stateLock.lock()
            if self.inFlightPhoto {
                self.stateLock.unlock()
                return // Skip overlapping shutter call cleanly
            }
            self.inFlightPhoto = true
            self.pendingCompletion = completion
            self.stateLock.unlock()

            let useHEVC = self.photoOutput.availablePhotoCodecTypes.contains(.hevc)
            let settings: AVCapturePhotoSettings = useHEVC
                ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                : AVCapturePhotoSettings()

            let zoom = self.activeDevice?.videoZoomFactor ?? 1.0
            // Attach LiDAR depth metadata at 1.0x zoom when supported (avoids depth-zoom mismatch)
            let deliverDepth = self.supportsDepthDelivery && self.photoOutput.isDepthDataDeliveryEnabled && zoom <= 1.02
            settings.isDepthDataDeliveryEnabled = deliverDepth
            if deliverDepth {
                settings.embedsDepthDataInPhoto = true
            }

            if let conn = self.photoOutput.connection(with: .video), conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }

            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        stateLock.lock()
        let completion = pendingCompletion
        pendingCompletion = nil
        inFlightPhoto = false
        stateLock.unlock()

        if let error {
            completion?(.failure(error))
            return
        }

        guard let data = photo.fileDataRepresentation() else {
            completion?(.failure(NSError(domain: "Turntable", code: -2, userInfo: [NSLocalizedDescriptionKey: "Пустые данные фотографии."])))
            return
        }

        // Detect HEIC vs JPEG header cleanly
        let isJPEG = data.count >= 2 && data[0] == 0xFF && data[1] == 0xD8
        let ext = isJPEG ? "jpg" : "heic"

        // Downsampled lightweight thumbnail for HUD preview
        var thumbImg: UIImage? = nil
        if let src = CGImageSourceCreateWithData(data as CFData, nil) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 220
            ]
            if let cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                thumbImg = UIImage(cgImage: cgThumb)
            }
        }

        completion?(.success((data: data, ext: ext, thumb: thumbImg)))
    }
}

// MARK: - MainActor ViewModel for Turntable Scanner
@MainActor
final class TurntableViewModel: ObservableObject {
    @Published var capturedURLs: [URL] = []
    @Published var lastThumbnail: UIImage?
    @Published var isAutoShooting = false
    @Published var countdownRemaining = 0
    @Published var isAEAFUnlockedWarning = false

    @Published var isAEAFLocked = false
    @Published var hasLiDARDepth = false
    @Published var hasTorch = false
    @Published var torchOn = false
    @Published var zoomFactor: CGFloat = 1.0

    // User-configurable Turntable settings
    @Published var intervalSeconds: Double = 1.0
    @Published var targetShotsPerRing: Int = 48 // 0 = unlimited
    @Published var useStartTimer3s: Bool = true
    @Published var autoLockOnStart: Bool = true
    @Published var useVisionBackgroundMask: Bool = true
    @Published var highFeatureSensitivity: Bool = true
    @Published var keepRawPhotosForPC: Bool = true
    @Published var pcPhotosOnlyMode: Bool = false

    // Focus reticle feedback
    @Published var focusIndicatorPoint: CGPoint?
    @Published var shutterFlashOpacity: Double = 0
    @Published var errorMessage: String?

    // Track whether the user paused/resumed across multiple elevations (selects .unordered vs .sequential)
    @Published var didTakeMultiplePasses: Bool = false

    let camera = TurntableCameraController()

    private var autoLoopTask: Task<Void, Never>?
    private var focusFadeTask: Task<Void, Never>?
    private var imagesDirURL: URL?
    private var shotCounter = 0

    var shotCount: Int { capturedURLs.count }

    var captureSession: AVCaptureSession { camera.session }

    init() {
        camera.onReadyState = { [weak self] hasDepth, hasTorch in
            Task { @MainActor [weak self] in
                self?.hasLiDARDepth = hasDepth
                self?.hasTorch = hasTorch
            }
        }
        camera.onLockChanged = { [weak self] locked in
            Task { @MainActor [weak self] in
                self?.isAEAFLocked = locked
            }
        }
        camera.onError = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.errorMessage = msg
            }
        }
    }

    func prepare(imagesDir: URL) {
        self.imagesDirURL = imagesDir
        self.capturedURLs = []
        self.shotCounter = 0
        self.didTakeMultiplePasses = false
        self.lastThumbnail = nil
        camera.start()
    }

    func resume(imagesDir: URL, existingURLs: [URL]) {
        self.imagesDirURL = imagesDir
        self.capturedURLs = existingURLs
        self.shotCounter = max(self.shotCounter, existingURLs.count)
        if let last = existingURLs.last, let img = UIImage(contentsOfFile: last.path) {
            self.lastThumbnail = img
        }
        camera.start()
    }

    func shutdownCamera() {
        stopAutoShooting()
        camera.stop()
    }

    func handleTapFocus(devicePoint: CGPoint, viewPoint: CGPoint) {
        focusIndicatorPoint = viewPoint
        focusFadeTask?.cancel()
        focusFadeTask = Task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            if !Task.isCancelled {
                focusIndicatorPoint = nil
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        camera.focusAndExpose(at: devicePoint, thenLock: isAEAFLocked)
    }

    func toggleAEAFLock() {
        let next = !isAEAFLocked
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        camera.setAEAFWhiteBalanceLocked(next)
    }

    func cycleZoom() {
        let next: CGFloat
        if zoomFactor < 1.25 {
            next = 1.5
        } else if zoomFactor < 1.75 {
            next = 2.0
        } else {
            next = 1.0
        }
        zoomFactor = next
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        camera.setZoomFactor(next)
    }

    func toggleTorch() {
        guard hasTorch else { return }
        torchOn.toggle()
        camera.setTorchEnabled(torchOn)
    }

    func toggleAutoShooting() {
        if isAutoShooting || countdownRemaining > 0 {
            stopAutoShooting()
            if !capturedURLs.isEmpty {
                didTakeMultiplePasses = true
            }
        } else {
            startAutoShooting()
        }
    }

    func stopAutoShooting() {
        autoLoopTask?.cancel()
        autoLoopTask = nil
        countdownRemaining = 0
        isAutoShooting = false
    }

    func startAutoShooting() {
        guard !isAutoShooting, countdownRemaining == 0 else { return }
        if !capturedURLs.isEmpty {
            didTakeMultiplePasses = true
        }

        if autoLockOnStart && !isAEAFLocked {
            camera.setAEAFWhiteBalanceLocked(true)
        }

        autoLoopTask = Task { [weak self] in
            guard let self else { return }

            if self.useStartTimer3s {
                let tick = UIImpactFeedbackGenerator(style: .medium)
                for sec in stride(from: 3, through: 1, by: -1) {
                    if Task.isCancelled { return }
                    self.countdownRemaining = sec
                    tick.impactOccurred()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                if Task.isCancelled { return }
                self.countdownRemaining = 0
            }

            self.isAutoShooting = true
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()

            let limit = self.targetShotsPerRing
            var triggeredInRing = 0

            while !Task.isCancelled && self.isAutoShooting {
                self.triggerSingleCapture()
                triggeredInRing += 1

                if limit > 0 && triggeredInRing >= limit {
                    // Wait briefly for final shutter callback to land, then stop cleanly
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    self.isAutoShooting = false
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    break
                }

                let sleepNS = UInt64(max(0.45, self.intervalSeconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepNS)
            }
        }
    }

    func takeManualShot() {
        if autoLockOnStart && !isAEAFLocked && capturedURLs.isEmpty {
            camera.setAEAFWhiteBalanceLocked(true)
        }
        triggerSingleCapture()
    }

    func deleteLastShot() {
        guard let last = capturedURLs.popLast() else { return }
        try? FileManager.default.removeItem(at: last)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let prev = capturedURLs.last, let img = UIImage(contentsOfFile: prev.path) {
            lastThumbnail = img
        } else {
            lastThumbnail = nil
        }
    }

    private func triggerSingleCapture() {
        guard let dir = imagesDirURL else { return }

        camera.captureSinglePhoto { [weak self] result in
            switch result {
            case .success(let payload):
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.shotCounter += 1
                    let filename = String(format: "img_%04d.%@", self.shotCounter, payload.ext)
                    let fileURL = dir.appendingPathComponent(filename)
                    do {
                        try payload.data.write(to: fileURL, options: .atomic)
                        self.capturedURLs.append(fileURL)
                        if let thumb = payload.thumb {
                            self.lastThumbnail = thumb
                        }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        self.pulseShutterFlash()
                    } catch {
                        self.errorMessage = "Не удалось сохранить кадр: \(error.localizedDescription)"
                    }
                }
            case .failure(let err):
                Task { @MainActor [weak self] in
                    self?.errorMessage = err.localizedDescription
                }
            }
        }
    }

    private func pulseShutterFlash() {
        shutterFlashOpacity = 0.35
        withAnimation(.easeOut(duration: 0.16)) {
            shutterFlashOpacity = 0
        }
    }
}
