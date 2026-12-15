import SwiftUI
import ARKit
import RealityKit

@MainActor
final class LidarMeshScanController: ObservableObject {
    @Published var anchorCount: Int = 0
    @Published var vertexCount: Int = 0
    @Published var faceCount: Int = 0
    @Published var isPaused: Bool = false
    @Published var showMeshOverlay: Bool = true
    @Published var useClassification: Bool = true
    @Published var isExporting: Bool = false
    @Published var errorMessage: String?
    @Published var savedRecord: ScanRecord?

    weak var arView: ARView?

    func configureAndRun(reset: Bool = true) {
        guard let arView else { return }
        guard DeviceCapabilities.supportsLidarMesh else {
            errorMessage = "На этом устройстве отсутствует LiDAR-сканер."
            return
        }

        let config = ARWorldTrackingConfiguration()
        if useClassification && ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else {
            config.sceneReconstruction = .mesh
        }
        config.environmentTexturing = .automatic
        config.planeDetection = [.horizontal, .vertical]

        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }

        arView.environment.sceneUnderstanding.options.insert(.occlusion)
        arView.environment.sceneUnderstanding.options.insert(.receivesLighting)

        if showMeshOverlay {
            arView.debugOptions.insert(.showSceneUnderstanding)
        } else {
            arView.debugOptions.remove(.showSceneUnderstanding)
        }

        let options: ARSession.RunOptions = reset ? [.resetTracking, .removeExistingAnchors] : []
        arView.session.run(config, options: options)
        isPaused = false
        if reset {
            anchorCount = 0
            vertexCount = 0
            faceCount = 0
        }
    }

    func toggleOverlay() {
        showMeshOverlay.toggle()
        guard let arView else { return }
        if showMeshOverlay {
            arView.debugOptions.insert(.showSceneUnderstanding)
        } else {
            arView.debugOptions.remove(.showSceneUnderstanding)
        }
    }

    func toggleClassification() {
        useClassification.toggle()
        configureAndRun(reset: false)
    }

    func togglePause() {
        guard let arView else { return }
        if isPaused {
            configureAndRun(reset: false)
        } else {
            arView.session.pause()
            isPaused = true
        }
    }

    func resetScan() {
        errorMessage = nil
        configureAndRun(reset: true)
    }

    func stopSession() {
        arView?.session.pause()
    }

    func updateStats(anchors: Int, vertices: Int, faces: Int) {
        anchorCount = anchors
        vertexCount = vertices
        faceCount = faces
    }

    func exportCurrentScan(scansManager: ScansManager) {
        guard let arView else { return }
        let meshAnchors = arView.session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []

        guard !meshAnchors.isEmpty else {
            errorMessage = "Сначала просканируйте пространство — сетка ещё не собрана."
            return
        }

        arView.session.pause()
        isPaused = true
        isExporting = true
        errorMessage = nil

        let created = scansManager.createScanDirectory(prefix: "LidarMesh")
        let baseName = "lidar_mesh"

        Task.detached(priority: .userInitiated) {
            do {
                let result = try MeshExporter.exportMeshAnchors(
                    meshAnchors,
                    to: created.url,
                    baseName: baseName
                )

                await MainActor.run {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "dd.MM HH:mm"
                    let primaryName = result.usdzURL?.lastPathComponent ?? result.objURL.lastPathComponent
                    let record = ScanRecord(
                        id: UUID(),
                        name: "Сетка LiDAR \(formatter.string(from: Date()))",
                        mode: .lidarMesh,
                        createdAt: Date(),
                        folderName: created.folderName,
                        primaryFileName: primaryName,
                        vertexCount: result.vertexCount,
                        faceCount: result.faceCount,
                        notes: "Форматы: OBJ, STL" + (result.usdzURL != nil ? ", USDZ" : "")
                    )
                    scansManager.registerScan(record)
                    self.savedRecord = record
                    self.isExporting = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isExporting = false
                }
            }
        }
    }
}

private struct LidarARViewContainer: UIViewRepresentable {
    @ObservedObject var controller: LidarMeshScanController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> ARView {
        let arView = ARView(frame: .zero)
        arView.automaticallyConfigureSession = false
        arView.session.delegate = context.coordinator
        controller.arView = arView
        DispatchQueue.main.async {
            controller.configureAndRun(reset: true)
        }
        return arView
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    final class Coordinator: NSObject, ARSessionDelegate {
        let controller: LidarMeshScanController
        private var lastUpdate = Date.distantPast

        init(controller: LidarMeshScanController) {
            self.controller = controller
        }

        func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
            throttleStatsUpdate(session: session)
        }

        func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
            throttleStatsUpdate(session: session)
        }

        func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
            throttleStatsUpdate(session: session)
        }

        private func throttleStatsUpdate(session: ARSession) {
            let now = Date()
            guard now.timeIntervalSince(lastUpdate) >= 0.35 else { return }
            lastUpdate = now
            let meshAnchors = session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
            var vTotal = 0
            var fTotal = 0
            for anchor in meshAnchors {
                vTotal += anchor.geometry.vertices.count
                fTotal += anchor.geometry.faces.count
            }
            let aCount = meshAnchors.count
            Task { @MainActor in
                controller.updateStats(anchors: aCount, vertices: vTotal, faces: fTotal)
            }
        }
    }
}

struct LidarMeshScannerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var scansManager: ScansManager
    @StateObject private var controller = LidarMeshScanController()
    @State private var previewURL: URL?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !DeviceCapabilities.supportsLidarMesh {
                unsupportedView
            } else if let record = controller.savedRecord {
                completedView(record: record)
            } else {
                LidarARViewContainer(controller: controller)
                    .ignoresSafeArea()

                hudOverlay

                if controller.isExporting {
                    ZStack {
                        Color.black.opacity(0.75).ignoresSafeArea()
                        VStack(spacing: 16) {
                            ProgressView()
                                .scaleEffect(1.4)
                                .tint(.indigo)
                            Text("Экспорт 3D-сетки (OBJ, STL, USDZ)...")
                                .font(.headline)
                                .foregroundColor(.white)
                            Text("Вершин: \(controller.vertexCount.formatted())")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(28)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                    }
                }
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            controller.stopSession()
        }
        .sheet(isPresented: Binding(
            get: { previewURL != nil },
            set: { if !$0 { previewURL = nil } }
        )) {
            if let url = previewURL {
                QuickLookPreview(url: url)
                    .ignoresSafeArea()
            }
        }
    }

    private var hudOverlay: some View {
        VStack(spacing: 12) {
            HStack {
                Button {
                    controller.stopSession()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundColor(.white)
                        .padding(12)
                        .background(.ultraThinMaterial, in: Circle())
                }

                Spacer()

                HStack(spacing: 14) {
                    VStack(spacing: 1) {
                        Text("\(controller.faceCount.formatted())")
                            .font(.caption.bold().monospacedDigit())
                            .foregroundColor(.white)
                        Text("полигонов")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Divider().frame(height: 22)
                    VStack(spacing: 1) {
                        Text("\(controller.vertexCount.formatted())")
                            .font(.caption.bold().monospacedDigit())
                            .foregroundColor(.cyan)
                        Text("вершин")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())

                Spacer()

                Button {
                    controller.resetScan()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.headline)
                        .foregroundColor(.white)
                        .padding(12)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)

            HStack(spacing: 10) {
                Button {
                    controller.toggleOverlay()
                } label: {
                    Label(
                        controller.showMeshOverlay ? "Сетка: ВКЛ" : "Сетка: ВЫКЛ",
                        systemImage: controller.showMeshOverlay ? "grid" : "eye.slash"
                    )
                    .font(.caption.bold())
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
                    .foregroundColor(controller.showMeshOverlay ? .cyan : .gray)
                }

                Button {
                    controller.toggleClassification()
                } label: {
                    Label(
                        controller.useClassification ? "Классификация" : "Чистая сетка",
                        systemImage: "square.stack.3d.up"
                    )
                    .font(.caption.bold())
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
                    .foregroundColor(controller.useClassification ? .mint : .white)
                }
            }

            if let err = controller.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.white)
                    .padding(10)
                    .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
            }

            Spacer()

            VStack(spacing: 10) {
                Text("Плавно водите камерой по стенам, мебели или крупному объекту (дистанция 0.5–4 м)")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.55), in: Capsule())

                HStack(spacing: 12) {
                    Button {
                        controller.togglePause()
                    } label: {
                        Label(
                            controller.isPaused ? "Продолжить" : "Пауза",
                            systemImage: controller.isPaused ? "play.fill" : "pause.fill"
                        )
                        .font(.subheadline.bold())
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)

                    Button {
                        controller.exportCurrentScan(scansManager: scansManager)
                    } label: {
                        Label("Сохранить 3D", systemImage: "square.and.arrow.down.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .disabled(controller.faceCount == 0 || controller.isExporting)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
    }

    private func completedView(record: ScanRecord) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 68))
                .foregroundColor(.green)

            Text("3D-сетка сохранена!")
                .font(.title2.bold())
                .foregroundColor(.white)

            Text("Экспортировано в OBJ, STL и USDZ.\nПолигонов: \((record.faceCount ?? 0).formatted()) • Вершин: \((record.vertexCount ?? 0).formatted())")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            if let url = scansManager.primaryPreviewURL(for: record) {
                Button {
                    previewURL = url
                } label: {
                    Label("Открыть 3D-просмотр", systemImage: "arkit")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
                .padding(.horizontal, 28)
            }

            Button {
                dismiss()
            } label: {
                Text("Готово")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .padding(.horizontal, 28)
        }
    }

    private var unsupportedView: some View {
        VStack(spacing: 18) {
            Image(systemName: "sensor.tag.radiowaves.forward.fill")
                .font(.system(size: 56))
                .foregroundColor(.orange)

            Text("Требуется LiDAR-сканер")
                .font(.title3.bold())
                .foregroundColor(.white)

            Text("Построение 3D-сетки помещений и крупных объектов доступно на iPhone Pro (12 Pro и новее) и iPad Pro с сенсором LiDAR.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            Button("Закрыть") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(.indigo)
        }
    }
}
