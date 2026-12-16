import SwiftUI
import UIKit
import ARKit
import RealityKit

@MainActor
final class LidarScannerController: ObservableObject {
    @Published var isScanning = true
    @Published var showMeshOverlay = true
    @Published var textureMode: LidarTextureMode = .hdTexture
    @Published var maxDistanceMeters: Double = 3.5
    @Published var anchorCount = 0
    @Published var triangleCount = 0
    @Published var vertexCount = 0
    @Published var colorKeyframeCount = 0
    @Published var cameraResBadge = "HD"
    @Published var trackingStatus = "Инициализация…"

    let colorRecorder = LidarColorFrameRecorder()
    weak var arView: ARView?

    func runSession(reset: Bool = false) {
        guard let arView else { return }
        let config = ARWorldTrackingConfiguration()

        // Enable highest-resolution ARKit video format (4K 3840x2160 on iPhone 14 Pro!)
        let backFormats = ARWorldTrackingConfiguration.supportedVideoFormats.filter {
            $0.captureDevicePosition == .back && $0.framesPerSecond >= 30
        }
        if let bestFormat = backFormats.max(by: { a, b in
            let areaA = a.imageResolution.width * a.imageResolution.height
            let areaB = b.imageResolution.width * b.imageResolution.height
            if areaA != areaB { return areaA < areaB }
            return a.framesPerSecond < b.framesPerSecond
        }) {
            config.videoFormat = bestFormat
            let w = Int(bestFormat.imageResolution.width)
            if w >= 3800 {
                cameraResBadge = "4K"
            } else if w >= 1900 {
                cameraResBadge = "FullHD"
            } else {
                cameraResBadge = "HD"
            }
        }

        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        config.planeDetection = [.horizontal, .vertical]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        let options: ARSession.RunOptions = reset ? [.resetTracking, .removeExistingAnchors] : []
        arView.session.run(config, options: options)
        isScanning = true
        updateOverlay()
    }

    func togglePause() {
        guard let arView else { return }
        if isScanning {
            arView.session.pause()
            isScanning = false
        } else {
            runSession(reset: false)
        }
    }

    func resetScan() {
        anchorCount = 0
        triangleCount = 0
        vertexCount = 0
        colorKeyframeCount = 0
        colorRecorder.reset()
        runSession(reset: true)
    }

    func updateOverlay() {
        guard let arView else { return }
        if showMeshOverlay {
            arView.debugOptions.insert(.showSceneUnderstanding)
        } else {
            arView.debugOptions.remove(.showSceneUnderstanding)
        }
    }

    func captureCurrentSnapshot() -> (
        anchors: [ARMeshAnchor],
        cameraPos: SIMD3<Float>,
        keyframes: [LidarColorKeyframe],
        mode: LidarTextureMode
    ) {
        guard let frame = arView?.session.currentFrame else {
            return ([], .zero, [], textureMode)
        }
        let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        let camCol = frame.camera.transform.columns.3
        let camPos = SIMD3<Float>(camCol.x, camCol.y, camCol.z)
        let keyframes = (textureMode == .none) ? [] : colorRecorder.snapshotKeyframes()
        return (anchors, camPos, keyframes, textureMode)
    }
}

private struct LidarARViewContainer: UIViewRepresentable {
    @ObservedObject var controller: LidarScannerController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> ARView {
        let arView = ARView(frame: .zero)
        arView.environment.sceneUnderstanding.options.insert(.occlusion)
        arView.session.delegate = context.coordinator
        controller.arView = arView
        controller.runSession(reset: true)
        return arView
    }

    func updateUIView(_ uiView: ARView, context: Context) {
        context.coordinator.updateCaptureConfig(
            enabled: controller.textureMode != .none && controller.isScanning,
            captureHD: controller.textureMode == .hdTexture
        )
        controller.updateOverlay()
    }

    static func dismantleUIView(_ uiView: ARView, coordinator: Coordinator) {
        uiView.session.pause()
    }

    final class Coordinator: NSObject, ARSessionDelegate {
        let controller: LidarScannerController
        let recorder: LidarColorFrameRecorder
        private let flagLock = NSLock()
        private var captureEnabled = true
        private var captureHD = true
        private var lastStatsUpdate: CFTimeInterval = 0

        @MainActor
        init(controller: LidarScannerController) {
            self.controller = controller
            self.recorder = controller.colorRecorder
        }

        func updateCaptureConfig(enabled: Bool, captureHD: Bool) {
            flagLock.lock()
            self.captureEnabled = enabled
            self.captureHD = captureHD
            flagLock.unlock()
        }

        func session(_ session: ARSession, didUpdate frame: ARFrame) {
            flagLock.lock()
            let shouldRecord = captureEnabled
            let wantHD = captureHD
            flagLock.unlock()

            var kfCount = recorder.count
            if shouldRecord {
                kfCount = recorder.considerFrame(frame, captureHD: wantHD)
            }

            let now = CFAbsoluteTimeGetCurrent()
            guard now - lastStatsUpdate >= 0.35 else { return }
            lastStatsUpdate = now

            let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
            var tris = 0
            var verts = 0
            for a in anchors {
                tris += a.geometry.faces.count
                verts += a.geometry.vertices.count
            }

            let statusText: String
            switch frame.camera.trackingState {
            case .normal: statusText = "Трекинг отличный"
            case .notAvailable: statusText = "Ожидание камеры…"
            case .limited(.initializing): statusText = "Калибровка…"
            case .limited(.excessiveMotion): statusText = "Двигайтесь медленнее"
            case .limited(.insufficientFeatures): statusText = "Нужно больше света/деталей"
            case .limited(.relocalizing): statusText = "Восстановление позиции…"
            case .limited: statusText = "Ограниченный трекинг"
            }

            let aCount = anchors.count
            let capturedKF = kfCount
            Task { @MainActor [weak self] in
                self?.controller.anchorCount = aCount
                self?.controller.triangleCount = tris
                self?.controller.vertexCount = verts
                self?.controller.colorKeyframeCount = capturedKF
                self?.controller.trackingStatus = statusText
            }
        }
    }
}

struct LidarMeshScannerView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @Environment(\.dismiss) private var dismiss

    @StateObject private var controller = LidarScannerController()
    @State private var isExporting = false
    @State private var exportStageText = "Сборка 3D-модели…"
    @State private var errorMessage: String?

    let onSaved: (ScanItem) -> Void

    var body: some View {
        ZStack {
            LidarARViewContainer(controller: controller)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Top Bar
                HStack(spacing: 8) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Spacer(minLength: 4)

                    VStack(spacing: 2) {
                        Text(controller.trackingStatus)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text("\(controller.triangleCount) полиг.")
                                .foregroundStyle(.indigo)
                            if controller.textureMode != .none {
                                Text(controller.textureMode == .hdTexture
                                     ? "• 📸 \(controller.colorKeyframeCount) (\(controller.cameraResBadge))"
                                     : "• 🎨 \(controller.colorKeyframeCount)")
                                    .foregroundStyle(.cyan)
                            }
                        }
                        .font(.caption2.monospacedDigit())
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())

                    Spacer(minLength: 4)

                    Button {
                        controller.showMeshOverlay.toggle()
                    } label: {
                        Image(systemName: controller.showMeshOverlay ? "eye.fill" : "eye.slash.fill")
                            .font(.headline)
                            .foregroundStyle(controller.showMeshOverlay ? .indigo : .white)
                            .frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }

                Spacer()

                // Bottom HUD
                VStack(spacing: 10) {
                    // Texture Quality Picker (4K / HD Фото / Цвет вершин / Без цвета)
                    HStack(spacing: 6) {
                        ForEach(LidarTextureMode.allCases) { mode in
                            let selected = (controller.textureMode == mode)
                            Button {
                                controller.textureMode = mode
                            } label: {
                                Text(mode.title)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(
                                        selected ? Color.cyan.opacity(0.26) : Color.black.opacity(0.42),
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().stroke(selected ? Color.cyan : Color.white.opacity(0.16), lineWidth: 1)
                                    )
                                    .foregroundStyle(selected ? .cyan : .white.opacity(0.85))
                            }
                        }
                    }

                    // Distance Filter
                    VStack(spacing: 4) {
                        HStack {
                            Text("Фильтр дальности при сохранении:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.1f м", controller.maxDistanceMeters))
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(.indigo)
                        }
                        Slider(value: $controller.maxDistanceMeters, in: 1.0...5.0, step: 0.25)
                            .tint(.indigo)
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    // Action Buttons
                    HStack(spacing: 12) {
                        Button {
                            controller.resetScan()
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(width: 52, height: 52)
                                .background(.ultraThinMaterial, in: Circle())
                        }

                        Button {
                            controller.togglePause()
                        } label: {
                            Image(systemName: controller.isScanning ? "pause.fill" : "play.fill")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(width: 52, height: 52)
                                .background(.ultraThinMaterial, in: Circle())
                        }

                        Button {
                            saveLidarMesh()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                Text(saveButtonTitle)
                                    .font(.headline)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(controller.triangleCount > 0 ? Color.indigo : Color.gray.opacity(0.5))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .disabled(controller.triangleCount == 0 || isExporting)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)

            if isExporting {
                ZStack {
                    Color.black.opacity(0.62).ignoresSafeArea()
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(.cyan)
                            .scaleEffect(1.4)
                        Text(exportStageText)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                    }
                    .padding(26)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                }
            }
        }
        .alert("LiDAR Сетка", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var saveButtonTitle: String {
        switch controller.textureMode {
        case .hdTexture: return "Сохранить (\(controller.cameraResBadge) Фото)"
        case .vertexColor: return "Сохранить с цветом"
        case .none: return "Сохранить 3D"
        }
    }

    private func saveLidarMesh() {
        let captured = controller.captureCurrentSnapshot()
        guard !captured.anchors.isEmpty else {
            errorMessage = "Сетка ещё не собрана. Проведите телефоном вдоль объекта."
            return
        }

        isExporting = true
        switch captured.mode {
        case .hdTexture:
            exportStageText = captured.keyframes.isEmpty
                ? "Сборка USDZ / STL / OBJ / PLY…"
                : "Выравнивание яркости швов и запекание HD-текстур (\(captured.keyframes.count) кадров)…"
        case .vertexColor:
            exportStageText = "Проецирование цвета вершин (\(captured.keyframes.count) кадров)…"
        case .none:
            exportStageText = "Сборка USDZ / STL / OBJ / PLY…"
        }

        let maxDist = Float(controller.maxDistanceMeters)

        Task {
            defer { isExporting = false }
            do {
                let processed = await Task.detached(priority: .userInitiated) { () -> (mesh: RawMeshData, detailNote: String) in
                    var mesh = MeshExporter.extractMesh(
                        from: captured.anchors,
                        maxDistanceMeters: maxDist,
                        referenceOrigin: captured.cameraPos,
                        centerAtOrigin: false
                    )
                    guard !mesh.isEmpty else {
                        return (mesh, "")
                    }

                    switch captured.mode {
                    case .hdTexture:
                        if let baked = LidarTextureBaker.bakeMultiMaterialHDTextures(from: mesh, keyframes: captured.keyframes) {
                            var finalMesh = baked.mesh
                            finalMesh.centerAtOrigin()
                            let note = "Мультиматериал: \(baked.materialCount) HD-текстур (до \(baked.maxTextureDim) px), выравнивание швов"
                            return (finalMesh, note)
                        } else if !captured.keyframes.isEmpty {
                            LidarColorizer.applyColors(to: &mesh, keyframes: captured.keyframes)
                            mesh.centerAtOrigin()
                            return (mesh, "цвет вершин по \(captured.keyframes.count) кадрам")
                        } else {
                            mesh.centerAtOrigin()
                            return (mesh, "без цвета")
                        }

                    case .vertexColor:
                        if !captured.keyframes.isEmpty {
                            LidarColorizer.applyColors(to: &mesh, keyframes: captured.keyframes)
                            mesh.centerAtOrigin()
                            return (mesh, "цвет вершин по \(captured.keyframes.count) кадрам")
                        } else {
                            mesh.centerAtOrigin()
                            return (mesh, "без цвета")
                        }

                    case .none:
                        mesh.centerAtOrigin()
                        return (mesh, "без цвета")
                    }
                }.value

                guard !processed.mesh.isEmpty else {
                    errorMessage = "В радиусе \(String(format: "%.1f", maxDist)) м от камеры не нашлось полигонов. Увеличьте дальность."
                    return
                }

                exportStageText = "Упаковка Multi-Material USDZ / OBJ / STL / PLY…"

                let item = try await scansManager.saveMeshScan(
                    mesh: processed.mesh,
                    mode: .lidarMesh,
                    defaultNamePrefix: "LiDAR",
                    baseFileName: "lidar_mesh",
                    notes: "LiDAR 3D-сетка (до \(String(format: "%.1f", maxDist)) м, \(processed.detailNote))"
                )
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onSaved(item)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
