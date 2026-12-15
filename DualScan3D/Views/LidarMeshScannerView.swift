import SwiftUI
import ARKit
import RealityKit

@MainActor
final class LidarScannerController: ObservableObject {
    @Published var isScanning = true
    @Published var showMeshOverlay = true
    @Published var maxDistanceMeters: Double = 3.5
    @Published var anchorCount = 0
    @Published var triangleCount = 0
    @Published var vertexCount = 0
    @Published var trackingStatus = "Инициализация…"

    weak var arView: ARView?

    func runSession(reset: Bool = false) {
        guard let arView else { return }
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        config.planeDetection = [.horizontal, .vertical]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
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

    func captureCurrentAnchors() -> (anchors: [ARMeshAnchor], cameraPos: SIMD3<Float>) {
        guard let frame = arView?.session.currentFrame else {
            return ([], .zero)
        }
        let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        let camCol = frame.camera.transform.columns.3
        let camPos = SIMD3<Float>(camCol.x, camCol.y, camCol.z)
        return (anchors, camPos)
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
        controller.updateOverlay()
    }

    static func dismantleUIView(_ uiView: ARView, coordinator: Coordinator) {
        uiView.session.pause()
    }

    final class Coordinator: NSObject, ARSessionDelegate {
        let controller: LidarScannerController
        private var lastStatsUpdate: CFTimeInterval = 0

        init(controller: LidarScannerController) {
            self.controller = controller
        }

        func session(_ session: ARSession, didUpdate frame: ARFrame) {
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
            Task { @MainActor [weak self] in
                self?.controller.anchorCount = aCount
                self?.controller.triangleCount = tris
                self?.controller.vertexCount = verts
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
    @State private var errorMessage: String?

    let onSaved: (ScanItem) -> Void

    var body: some View {
        ZStack {
            LidarARViewContainer(controller: controller)
                .ignoresSafeArea()

            VStack {
                // Top Bar
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Spacer()

                    VStack(spacing: 2) {
                        Text(controller.trackingStatus)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("\(controller.triangleCount) полиг. • \(controller.anchorCount) зон")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.indigo)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())

                    Spacer()

                    Button {
                        controller.showMeshOverlay.toggle()
                    } label: {
                        Image(systemName: controller.showMeshOverlay ? "eye.fill" : "eye.slash.fill")
                            .font(.headline)
                            .foregroundStyle(controller.showMeshOverlay ? .indigo : .white)
                            .padding(10)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }

                Spacer()

                // Bottom HUD
                VStack(spacing: 12) {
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
                                Text("Сохранить 3D")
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
            .padding()

            if isExporting {
                ZStack {
                    Color.black.opacity(0.6).ignoresSafeArea()
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(.indigo)
                            .scaleEffect(1.4)
                        Text("Сборка USDZ / STL / OBJ / PLY…")
                            .font(.headline)
                            .foregroundStyle(.white)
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

    private func saveLidarMesh() {
        let captured = controller.captureCurrentAnchors()
        guard !captured.anchors.isEmpty else {
            errorMessage = "Сетка ещё не собрана. Проведите телефоном вдоль объекта."
            return
        }

        isExporting = true
        let maxDist = Float(controller.maxDistanceMeters)

        Task {
            defer { isExporting = false }
            do {
                let mesh = await Task.detached(priority: .userInitiated) {
                    MeshExporter.extractMesh(
                        from: captured.anchors,
                        maxDistanceMeters: maxDist,
                        referenceOrigin: captured.cameraPos
                    )
                }.value

                guard !mesh.isEmpty else {
                    errorMessage = "В радиусе \(String(format: "%.1f", maxDist)) м от камеры не нашлось полигонов. Увеличьте дальность."
                    return
                }

                let item = try await scansManager.saveMeshScan(
                    mesh: mesh,
                    mode: .lidarMesh,
                    defaultNamePrefix: "LiDAR",
                    baseFileName: "lidar_mesh",
                    notes: "LiDAR 3D-сетка (радиус до \(String(format: "%.1f", maxDist)) м)"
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
