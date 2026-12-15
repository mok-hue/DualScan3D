import SwiftUI
import UIKit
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
    @State private var didSaveSuccessfully = false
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
            UIApplication.shared.isIdleTimerDisabled = false
            reconstructionTask?.cancel()
            session?.cancel()
        }
        .alert("Object Capture", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {
                if !didSaveSuccessfully && !isReconstructing {
                    cleanupCurrentFolderIfUnsaved()
                    dismiss()
                }
            }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func topHUD(session: ObjectCaptureSession) -> some View {
        HStack {
            Button {
                session.cancel()
                cleanupCurrentFolderIfUnsaved()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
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
                            session.beginNewScanPass()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text("Ещё круг")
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

            VStack(spacing: 8) {
                Text("3D-реконструкция на iPhone")
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                Text(reconstructionStatus)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text("Не сворачивайте приложение до завершения")
                    .font(.caption2)
                    .foregroundStyle(.cyan.opacity(0.8))
            }

            Button(role: .destructive) {
                reconstructionTask?.cancel()
                cleanupCurrentFolderIfUnsaved()
                dismiss()
            } label: {
                Text("Отменить")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .background(Color.white.opacity(0.1), in: Capsule())
            }
            .disabled(didSaveSuccessfully)
        }
        .padding(32)
    }

    private func startNewCaptureSession() {
        UIApplication.shared.isIdleTimerDisabled = true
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
        // Release capture session first so camera & GPU memory are freed for PhotogrammetrySession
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
                // Give ARKit/ObjectCaptureView a moment to release camera & GPU buffers
                try? await Task.sleep(nanoseconds: 450_000_000)
                if Task.isCancelled { return }

                var config = PhotogrammetrySession.Configuration()
                config.checkpointDirectory = ckpt
                let pgSession = try PhotogrammetrySession(input: imagesDirURL, configuration: config)
                try pgSession.process(requests: [.modelFile(url: outputUSDZ, detail: .reduced)])

                var producedModelURL: URL? = nil

                outputLoop: for try await output in pgSession.outputs {
                    if Task.isCancelled {
                        pgSession.cancel()
                        return
                    }
                    switch output {
                    case .requestProgress(_, fractionComplete: let frac):
                        let clamped = max(0, min(1, frac))
                        reconstructionProgress = clamped
                        if clamped < 0.35 {
                            reconstructionStatus = "Выравнивание камер и облака точек…"
                        } else if clamped < 0.75 {
                            reconstructionStatus = "Построение 3D-сетки…"
                        } else if clamped < 0.99 {
                            reconstructionStatus = "Запекание текстур…"
                        } else {
                            reconstructionStatus = "Финальная упаковка USDZ (может занять до 1 мин)…"
                        }
                    case .requestComplete(_, let result):
                        if case .modelFile(let url) = result {
                            producedModelURL = url
                        }
                    case .requestError(_, let err):
                        throw err
                    case .processingCancelled:
                        throw CancellationError()
                    case .processingComplete:
                        break outputLoop
                    default:
                        break
                    }
                }

                // Strictly verify that the USDZ file actually exists and is non-empty!
                let finalURL = producedModelURL ?? outputUSDZ
                let fileAttrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path)
                let fileSize = (fileAttrs?[.size] as? NSNumber)?.int64Value ?? 0
                guard FileManager.default.fileExists(atPath: finalURL.path), fileSize > 0 else {
                    throw NSError(
                        domain: "DualScan3D.ObjectCapture",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Движок Apple завершил работу, но не смог собрать 3D-файл (слишком мало чётких совпадений или нехватка памяти). Попробуйте сделать больше плавных кадров вокруг объекта при хорошем свете."]
                    )
                }

                reconstructionProgress = 1.0
                reconstructionStatus = "Сохранение в библиотеку…"

                // Clean up temporary checkpoints; optionally keep raw Images/ for PC photogrammetry
                if let ckpt {
                    try? FileManager.default.removeItem(at: ckpt)
                }

                let rawImagesFilesCount: Int
                if keepRaw {
                    let contents = (try? FileManager.default.contentsOfDirectory(atPath: imagesDirURL.path)) ?? []
                    rawImagesFilesCount = contents.filter {
                        let low = $0.lowercased()
                        return low.hasSuffix(".heic") || low.hasSuffix(".jpg") || low.hasSuffix(".jpeg")
                    }.count
                } else {
                    try? FileManager.default.removeItem(at: imagesDirURL)
                    rawImagesFilesCount = 0
                }

                let saved = await scansManager.registerUSDZScan(
                    folderName: scanFolderName,
                    usdzFileName: finalURL.lastPathComponent,
                    mode: .objectCapture,
                    defaultNamePrefix: "Объект",
                    rawImagesFolderName: keepRaw ? "Images" : nil,
                    rawImagesCount: rawImagesFilesCount,
                    notes: keepRaw ? "Object Capture (\(shotsCount) кадров, исходники для ПК сохранены)" : "Object Capture (\(shotsCount) кадров)"
                )

                didSaveSuccessfully = true
                UIApplication.shared.isIdleTimerDisabled = false
                UINotificationFeedbackGenerator().notificationOccurred(.success)

                // Dismiss fullScreenCover FIRST, then navigate to the saved scan cleanly
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    onSaved(saved)
                }
            } catch {
                UIApplication.shared.isIdleTimerDisabled = false
                if !Task.isCancelled {
                    isReconstructing = false
                    cleanupCurrentFolderIfUnsaved()
                    errorMessage = "Ошибка реконструкции: \(error.localizedDescription)"
                }
            }
        }
    }

    private func cleanupCurrentFolderIfUnsaved() {
        guard !didSaveSuccessfully, !scanFolderName.isEmpty else { return }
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
        return nil
    }
}
