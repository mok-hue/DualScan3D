import SwiftUI
import RealityKit

#if !targetEnvironment(simulator)
@MainActor
final class SmallObjectScanViewModel: ObservableObject {
    @Published var session: ObjectCaptureSession?
    @Published var captureState: ObjectCaptureSession.CaptureState = .initializing
    @Published var feedbackMessages: [String] = []
    @Published var shotsTaken: Int = 0
    @Published var completedPass: Bool = false

    @Published var isReconstructing: Bool = false
    @Published var reconstructionProgress: Double = 0.0
    @Published var reconstructionStatus: String = "Подготовка модели..."
    @Published var errorMessage: String?
    @Published var finishedRecord: ScanRecord?

    private var imagesDir: URL?
    private var checkpointsDir: URL?
    private var outputDir: URL?
    private var outputFolderName: String = ""
    private var photogrammetrySession: PhotogrammetrySession?
    private var monitorTask: Task<Void, Never>?
    private var reconstructionTask: Task<Void, Never>?
    private var didTriggerReconstruction = false

    func startSession(scansManager: ScansManager) {
        guard DeviceCapabilities.supportsObjectCapture else {
            errorMessage = "Для режима «Маленький объект» требуется iPhone Pro / iPad Pro с LiDAR и iOS 17+."
            return
        }

        stopMonitor()
        errorMessage = nil
        finishedRecord = nil
        isReconstructing = false
        didTriggerReconstruction = false
        reconstructionProgress = 0
        shotsTaken = 0
        completedPass = false

        let created = scansManager.createScanDirectory(prefix: "Object")
        outputFolderName = created.folderName
        outputDir = created.url

        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("DualScan3D_\(UUID().uuidString)", isDirectory: true)
        let imgDir = tempBase.appendingPathComponent("Images", isDirectory: true)
        let chkDir = tempBase.appendingPathComponent("Checkpoints", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: chkDir, withIntermediateDirectories: true)
        } catch {
            errorMessage = "Не удалось создать временные папки: \(error.localizedDescription)"
            return
        }

        imagesDir = imgDir
        checkpointsDir = chkDir

        let newSession = ObjectCaptureSession()
        var config = ObjectCaptureSession.Configuration()
        config.checkpointDirectory = chkDir
        config.isOverCaptureEnabled = true

        newSession.start(imagesDirectory: imgDir, configuration: config)
        session = newSession

        startMonitoring(newSession, scansManager: scansManager)
    }

    private func startMonitoring(_ activeSession: ObjectCaptureSession, scansManager: ScansManager) {
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }

                let currentState = activeSession.state
                self.captureState = currentState
                self.shotsTaken = activeSession.numberOfShotsTaken
                self.completedPass = activeSession.userCompletedScanPass
                self.feedbackMessages = activeSession.feedback.compactMap { Self.localizedFeedback($0) }

                switch currentState {
                case .completed:
                    if !self.didTriggerReconstruction {
                        self.didTriggerReconstruction = true
                        self.beginReconstruction(scansManager: scansManager)
                    }
                    return
                case .failed(let err):
                    self.errorMessage = "Ошибка сканирования: \(err.localizedDescription)"
                    return
                default:
                    break
                }

                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    func startDetecting() {
        guard let session else { return }
        let ok = session.startDetecting()
        if !ok {
            errorMessage = "Наведите камеру прямо на объект на хорошо освещённой поверхности и попробуйте снова."
        } else {
            errorMessage = nil
        }
    }

    func resetDetection() {
        session?.resetDetection()
    }

    func startCapturing() {
        errorMessage = nil
        session?.startCapturing()
    }

    func beginNewPass() {
        session?.beginNewScanPass()
    }

    func beginPassAfterFlip() {
        session?.beginNewScanPassAfterFlip()
    }

    func finishCapture() {
        session?.finish()
    }

    func cancelAll() {
        stopMonitor()
        reconstructionTask?.cancel()
        photogrammetrySession?.cancel()
        photogrammetrySession = nil
        session?.cancel()
        session = nil
        cleanupTempFiles()
    }

    private func beginReconstruction(scansManager: ScansManager) {
        stopMonitor()
        // Release ObjectCaptureSession before creating PhotogrammetrySession
        session = nil

        guard let imgDir = imagesDir, let outDir = outputDir else {
            errorMessage = "Не найдены исходные снимки для сборки модели."
            return
        }

        isReconstructing = true
        reconstructionProgress = 0.0
        reconstructionStatus = "Запуск фотограмметрии на iPhone..."

        let usdzName = "object_model.usdz"
        let modelURL = outDir.appendingPathComponent(usdzName)
        let chkDir = checkpointsDir

        reconstructionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)

            guard let self else { return }
            do {
                var config = PhotogrammetrySession.Configuration()
                if let chkDir {
                    config.checkpointDirectory = chkDir
                }

                let pgSession = try PhotogrammetrySession(input: imgDir, configuration: config)
                self.photogrammetrySession = pgSession

                let request = PhotogrammetrySession.Request.modelFile(url: modelURL)
                try pgSession.process(requests: [request])

                for try await output in pgSession.outputs {
                    if Task.isCancelled { break }
                    switch output {
                    case .requestProgress(_, let fraction):
                        self.reconstructionProgress = fraction
                        let percent = Int(fraction * 100)
                        self.reconstructionStatus = "Сборка 3D-модели: \(percent)%"
                    case .requestComplete(_, let result):
                        if case .modelFile = result {
                            self.reconstructionProgress = 1.0
                            self.reconstructionStatus = "Модель готова!"
                        }
                    case .requestError(_, let err):
                        self.errorMessage = "Ошибка сборки: \(err.localizedDescription)"
                        self.isReconstructing = false
                    case .processingComplete:
                        self.photogrammetrySession = nil
                        self.cleanupTempFiles()
                        if FileManager.default.fileExists(atPath: modelURL.path) {
                            let formatter = DateFormatter()
                            formatter.dateFormat = "dd.MM HH:mm"
                            let record = ScanRecord(
                                id: UUID(),
                                name: "Объект \(formatter.string(from: Date()))",
                                mode: .smallObject,
                                createdAt: Date(),
                                folderName: self.outputFolderName,
                                primaryFileName: usdzName,
                                vertexCount: nil,
                                faceCount: nil,
                                notes: "Снимков использовано: \(self.shotsTaken)"
                            )
                            scansManager.registerScan(record)
                            self.finishedRecord = record
                        }
                        self.isReconstructing = false
                    case .processingCancelled:
                        self.isReconstructing = false
                    case .invalidSample, .skippedSample, .automaticDownsampling:
                        break
                    @unknown default:
                        break
                    }
                }
            } catch {
                self.errorMessage = "Не удалось собрать 3D-модель: \(error.localizedDescription)"
                self.isReconstructing = false
            }
        }
    }

    private func stopMonitor() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    private func cleanupTempFiles() {
        if let parent = imagesDir?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: parent)
        }
        imagesDir = nil
        checkpointsDir = nil
    }

    private static func localizedFeedback(_ feedback: ObjectCaptureSession.Feedback) -> String? {
        switch feedback {
        case .objectTooClose:
            return "Отойдите немного дальше от объекта"
        case .objectTooFar:
            return "Подойдите ближе к объекту"
        case .movingTooFast:
            return "Двигайте iPhone медленнее"
        case .environmentLowLight:
            return "Недостаточно света — включите освещение"
        case .environmentTooDark:
            return "Слишком темно для сканирования"
        case .outOfFieldOfView:
            return "Удерживайте объект в центре кадра"
        @unknown default:
            return nil
        }
    }
}
#endif

struct SmallObjectScannerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var scansManager: ScansManager

    #if !targetEnvironment(simulator)
    @StateObject private var vm = SmallObjectScanViewModel()
    #endif
    @State private var previewURL: URL?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            #if !targetEnvironment(simulator)
            if !DeviceCapabilities.supportsObjectCapture {
                unsupportedView
            } else if vm.isReconstructing {
                reconstructionOverlay
            } else if let record = vm.finishedRecord {
                completedOverlay(record: record)
            } else if let session = vm.session {
                ObjectCaptureView(session: session)
                    .ignoresSafeArea()

                scannerHUD
            } else {
                ProgressView("Запуск Object Capture...")
                    .tint(.cyan)
                    .foregroundColor(.white)
            }
            #else
            unsupportedView
            #endif
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            #if !targetEnvironment(simulator)
            vm.startSession(scansManager: scansManager)
            #endif
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            #if !targetEnvironment(simulator)
            vm.cancelAll()
            #endif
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

    #if !targetEnvironment(simulator)
    private var scannerHUD: some View {
        VStack(spacing: 12) {
            HStack {
                Button {
                    vm.cancelAll()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundColor(.white)
                        .padding(12)
                        .background(.ultraThinMaterial, in: Circle())
                }

                Spacer()

                VStack(spacing: 2) {
                    Text(stageTitle)
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                    if vm.shotsTaken > 0 {
                        Text("Снимков: \(vm.shotsTaken)")
                            .font(.caption)
                            .foregroundColor(.cyan)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())

                Spacer()

                Color.clear.frame(width: 40, height: 40)
            }
            .padding(.horizontal)
            .padding(.top, 8)

            if let msg = vm.feedbackMessages.first {
                Label(msg, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.yellow, in: Capsule())
                    .transition(.opacity)
            }

            if let err = vm.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.white)
                    .padding(10)
                    .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
            }

            Spacer()

            VStack(spacing: 10) {
                Text(stageHint)
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.55), in: Capsule())

                actionButtons
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch vm.captureState {
        case .ready:
            Button {
                vm.startDetecting()
            } label: {
                Label("Найти объект", systemImage: "viewfinder")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .foregroundColor(.black)

        case .detecting:
            HStack(spacing: 12) {
                Button {
                    vm.resetDetection()
                } label: {
                    Text("Сбросить")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
                .tint(.white)

                Button {
                    vm.startCapturing()
                } label: {
                    Label("Начать съёмку", systemImage: "camera.aperture")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .foregroundColor(.black)
            }

        case .capturing:
            VStack(spacing: 10) {
                if vm.completedPass {
                    HStack(spacing: 10) {
                        Button {
                            vm.beginNewPass()
                        } label: {
                            Label("Ещё круг", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                        .tint(.cyan)

                        Button {
                            vm.beginPassAfterFlip()
                        } label: {
                            Label("Перевернуть", systemImage: "arrow.up.and.down.circle")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)
                    }
                }

                Button {
                    vm.finishCapture()
                } label: {
                    Label("Завершить и собрать 3D", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(vm.completedPass ? .green : .indigo)
                .disabled(vm.shotsTaken < 10)
            }

        case .finishing:
            ProgressView("Завершение съёмки...")
                .tint(.cyan)
                .foregroundColor(.white)
                .padding()
                .background(.ultraThinMaterial, in: Capsule())

        default:
            EmptyView()
        }
    }

    private var stageTitle: String {
        switch vm.captureState {
        case .initializing: return "Инициализация..."
        case .ready: return "Шаг 1: Наведите на объект"
        case .detecting: return "Шаг 2: Настройте рамку"
        case .capturing: return "Шаг 3: Обход по кругу"
        case .finishing: return "Завершение..."
        case .completed: return "Сборка 3D"
        case .failed: return "Ошибка"
        @unknown default: return "Сканирование"
        }
    }

    private var stageHint: String {
        switch vm.captureState {
        case .ready:
            return "Поставьте объект на ровную поверхность с хорошим светом и нажмите «Найти объект»."
        case .detecting:
            return "Потяните за грани рамки, чтобы объект полностью оказался внутри, затем начните съёмку."
        case .capturing:
            if vm.completedPass {
                return "Первый круг готов! Можно перевернуть объект для сканирования дна или сразу собрать 3D."
            }
            return "Медленно обходите объект со всех сторон, пока кольцо захвата не заполнится."
        default:
            return "Подготовка камеры и LiDAR..."
        }
    }

    private var reconstructionOverlay: some View {
        VStack(spacing: 24) {
            Image(systemName: "cube.transparent.fill")
                .font(.system(size: 64))
                .foregroundStyle(.cyan)

            Text("Сборка 3D-модели")
                .font(.title2.bold())
                .foregroundColor(.white)

            Text(vm.reconstructionStatus)
                .font(.subheadline)
                .foregroundColor(.secondary)

            ProgressView(value: vm.reconstructionProgress, total: 1.0)
                .progressViewStyle(.linear)
                .tint(.cyan)
                .padding(.horizontal, 40)

            Text("Не сворачивайте приложение. Обычно обработка занимает 1–3 минуты.")
                .font(.caption)
                .foregroundColor(.gray)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button(role: .destructive) {
                vm.cancelAll()
                dismiss()
            } label: {
                Text("Отменить")
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.bordered)
        }
        .padding()
    }

    private func completedOverlay(record: ScanRecord) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 68))
                .foregroundColor(.green)

            Text("3D-модель готова!")
                .font(.title2.bold())
                .foregroundColor(.white)

            Text("Сохранено в библиотеку как «\(record.name)» (.USDZ). В разделе «Модели» вы можете экспортировать её или конвертировать в OBJ / STL.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            if let url = scansManager.primaryPreviewURL(for: record) {
                Button {
                    previewURL = url
                } label: {
                    Label("Посмотреть в 3D / AR", systemImage: "arkit")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .foregroundColor(.black)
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
    #endif

    private var unsupportedView: some View {
        VStack(spacing: 18) {
            Image(systemName: "iphone.slash")
                .font(.system(size: 56))
                .foregroundColor(.orange)

            Text("Object Capture недоступен")
                .font(.title3.bold())
                .foregroundColor(.white)

            Text("Для сканирования маленьких объектов прямо на устройстве требуется iPhone Pro (12 Pro и новее) или iPad Pro со сканером LiDAR и iOS 17+.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            Button("Закрыть") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .foregroundColor(.black)
        }
    }
}
