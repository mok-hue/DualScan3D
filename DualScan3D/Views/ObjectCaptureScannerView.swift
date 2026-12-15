import SwiftUI
import RealityKit

struct ObjectCaptureScannerView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @Environment(\.dismiss) private var dismiss

    @State private var session: ObjectCaptureSession?
    @State private var keepRawPhotosForPC = true
    @State private var scanFolderName: String = ""
    @State private var imagesDirURL: URL?
    @State private var checkpointDirURL: URL?

    @State private var isReconstructing = false
    @State private var reconstructionProgress: Double = 0
    @State private var reconstructionStatus = "Подготовка фотограмметрии…"
    @State private var reconstructionTask: Task<Void, Never>?
    @State private var errorMessage: String?

    let onSaved: (ScanItem) -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if isReconstructing {
                reconstructionOverlay
            } else if let session {
                ZStack {
                    ObjectCaptureView(session: session)
                        .ignoresSafeArea()

                    VStack {
                        topHUD(session: session)
                        Spacer()
                        feedbackBanner(session: session)
                        bottomActionBar(session: session)
                    }
                    .padding()
                }
            } else {
                VStack(spacing: 14) {
                    ProgressView()
                        .tint(.cyan)
                        .scaleEffect(1.3)
                    Text("Запуск Object Capture…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task {
            startNewCaptureSession()
        }
        .onDisappear {
            reconstructionTask?.cancel()
            session?.cancel()
        }
        .alert("Object Capture", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func topHUD(session: ObjectCaptureSession) -> some View {
        HStack {
            Button {
                session.cancel()
                cleanupCurrentFolder()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.ultraThinMaterial, in: Circle())
            }

            Spacer()

            HStack(spacing: 8) {
                Image(systemName: "camera.aperture")
                    .foregroundStyle(.cyan)
                Text("Кадров: \(session.numberOfShotsTaken)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())

            Spacer()

            // Toggle for keeping raw high-res photos for PC RealityCapture / Meshroom
            Button {
                keepRawPhotosForPC.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: keepRawPhotosForPC ? "photo.stack.fill" : "photo.stack")
                    Text("ПК")
                        .font(.caption2.bold())
                }
                .foregroundStyle(keepRawPhotosForPC ? .cyan : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
            }
        }
    }

    @ViewBuilder
    private func feedbackBanner(session: ObjectCaptureSession) -> some View {
        if let hint = localizedFeedback(session.feedback) {
            Text(hint)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Color.black.opacity(0.72), in: Capsule())
                .padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private func bottomActionBar(session: ObjectCaptureSession) -> some View {
        switch session.state {
        case .ready:
            Button {
                _ = session.startDetecting()
            } label: {
                primaryButtonLabel("Выбрать объект", icon: "viewfinder")
            }

        case .detecting:
            HStack(spacing: 12) {
                Button {
                    session.resetDetection()
                } label: {
                    Text("Сброс")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 52)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }

                Button {
                    session.startCapturing()
                } label: {
                    primaryButtonLabel("Начать съёмку", icon: "record.circle")
                }
            }

        case .capturing:
            if session.userCompletedScanPass {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            if session.feedback.contains(.objectNotFlippable) {
                                session.beginNewScanPass()
                            } else {
                                session.beginNewScanPassAfterFlip()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text(session.feedback.contains(.objectNotFlippable) ? "Ещё круг" : "Перевернуть")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                            .foregroundStyle(.white)
                        }

                        Button {
                            session.finish()
                        } label: {
                            primaryButtonLabel("Собрать 3D", icon: "checkmark.circle.fill")
                        }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    Text("Медленно обходите объект по кругу")
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())

                    if session.numberOfShotsTaken >= 15 {
                        Button {
                            session.finish()
                        } label: {
                            Text("Готово")
                                .font(.subheadline.bold())
                                .foregroundStyle(.black)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(Color.cyan, in: Capsule())
                        }
                    }
                }
            }

        case .finishing:
            HStack(spacing: 10) {
                ProgressView().tint(.cyan)
                Text("Сохранение кадров…")
                    .font(.subheadline)
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial, in: Capsule())

        default:
            EmptyView()
        }
    }

    private func primaryButtonLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(title)
                .font(.headline)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(Color.cyan)
        .foregroundStyle(.black)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var reconstructionOverlay: some View {
        VStack(spacing: 22) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.15), lineWidth: 10)
                    .frame(width: 120, height: 120)
                Circle()
                    .trim(from: 0, to: reconstructionProgress)
                    .stroke(Color.cyan, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 120, height: 120)
                Text("\(Int(reconstructionProgress * 100))%")
                    .font(.title2.bold().monospacedDigit())
                    .foregroundStyle(.white)
            }

            VStack(spacing: 6) {
                Text("3D-реконструкция на iPhone")
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                Text(reconstructionStatus)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button(role: .destructive) {
                reconstructionTask?.cancel()
                cleanupCurrentFolder()
                dismiss()
            } label: {
                Text("Отменить")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .background(Color.white.opacity(0.1), in: Capsule())
            }
        }
        .padding(32)
    }

    private func startNewCaptureSession() {
        do {
            let (folderName, folderURL) = try scansManager.createScanDirectory(prefix: "object")
            let imagesDir = folderURL.appendingPathComponent("Images", isDirectory: true)
            let checkpointDir = folderURL.appendingPathComponent("Snapshots", isDirectory: true)
            try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: checkpointDir, withIntermediateDirectories: true)

            self.scanFolderName = folderName
            self.imagesDirURL = imagesDir
            self.checkpointDirURL = checkpointDir

            var config = ObjectCaptureSession.Configuration()
            config.checkpointDirectory = checkpointDir
            config.isOverCaptureEnabled = true

            let newSession = ObjectCaptureSession()
            newSession.start(imagesDirectory: imagesDir, configuration: config)
            self.session = newSession

            // Watch session state transitions
            Task {
                for await state in newSession.stateUpdates {
                    if case .completed = state {
                        beginReconstruction()
                        break
                    } else if case .failed(let err) = state {
                        errorMessage = "Ошибка сессии: \(err.localizedDescription)"
                        break
                    }
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func beginReconstruction() {
        guard !isReconstructing, let imagesDirURL else { return }
        let shotsCount = session?.numberOfShotsTaken ?? 0
        session = nil
        isReconstructing = true
        reconstructionProgress = 0
        reconstructionStatus = "Анализ \(shotsCount) снимков и построение геометрии…"

        let folderURL = scansManager.scansRootURL.appendingPathComponent(scanFolderName, isDirectory: true)
        let outputUSDZ = folderURL.appendingPathComponent("object_scan.usdz")
        let ckpt = checkpointDirURL
        let keepRaw = keepRawPhotosForPC

        reconstructionTask = Task {
            do {
                var config = PhotogrammetrySession.Configuration()
                config.checkpointDirectory = ckpt
                let pgSession = try PhotogrammetrySession(input: imagesDirURL, configuration: config)
                try pgSession.process(requests: [.modelFile(url: outputUSDZ, detail: .reduced)])

                for try await output in pgSession.outputs {
                    if Task.isCancelled {
                        pgSession.cancel()
                        return
                    }
                    switch output {
                    case .requestProgress(_, fractionComplete: let frac):
                        reconstructionProgress = max(0, min(1, frac))
                        if frac < 0.35 {
                            reconstructionStatus = "Выравнивание камер и облака точек…"
                        } else if frac < 0.75 {
                            reconstructionStatus = "Построение 3D-сетки…"
                        } else {
                            reconstructionStatus = "Запекание текстур и сохранение USDZ…"
                        }
                    case .requestError(_, let err):
                        throw err
                    case .processingComplete:
                        break
                    default:
                        break
                    }
                }

                // Clean up temporary checkpoints; optionally keep raw Images/ for PC photogrammetry
                if let ckpt {
                    try? FileManager.default.removeItem(at: ckpt)
                }

                let rawImagesFilesCount: Int
                if keepRaw {
                    let contents = (try? FileManager.default.contentsOfDirectory(atPath: imagesDirURL.path)) ?? []
                    rawImagesFilesCount = contents.filter { $0.lowercased().hasSuffix(".heic") || $0.lowercased().hasSuffix(".jpg") }.count
                } else {
                    try? FileManager.default.removeItem(at: imagesDirURL)
                    rawImagesFilesCount = 0
                }

                let saved = await scansManager.registerUSDZScan(
                    folderName: scanFolderName,
                    usdzFileName: "object_scan.usdz",
                    mode: .objectCapture,
                    defaultNamePrefix: "Объект",
                    rawImagesFolderName: keepRaw ? "Images" : nil,
                    rawImagesCount: rawImagesFilesCount,
                    notes: keepRaw ? "Object Capture (\(shotsCount) кадров, исходники для ПК сохранены)" : "Object Capture (\(shotsCount) кадров)"
                )

                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onSaved(saved)
                dismiss()
            } catch {
                if !Task.isCancelled {
                    isReconstructing = false
                    errorMessage = "Ошибка реконструкции: \(error.localizedDescription)"
                }
            }
        }
    }

    private func cleanupCurrentFolder() {
        guard !scanFolderName.isEmpty else { return }
        let url = scansManager.scansRootURL.appendingPathComponent(scanFolderName, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
    }

    private func localizedFeedback(_ feedback: Set<ObjectCaptureSession.Feedback>) -> String? {
        if feedback.contains(.environmentTooDark) { return "Слишком темно — добавьте освещение" }
        if feedback.contains(.environmentLowLight) { return "Слабый свет — лучше осветить объект" }
        if feedback.contains(.movingTooFast) { return "Двигайтесь медленнее" }
        if feedback.contains(.objectTooClose) { return "Отодвиньтесь чуть дальше" }
        if feedback.contains(.objectTooFar) { return "Подойдите чуть ближе" }
        if feedback.contains(.outOfFieldOfView) { return "Держите объект в центре кадра" }
        if feedback.contains(.overCapturing) { return "Достаточно снимков с этой стороны" }
        return nil
    }
}
