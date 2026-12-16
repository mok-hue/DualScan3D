import SwiftUI
import UIKit
import RealityKit

struct TurntableScannerView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @Environment(\.dismiss) private var dismiss

    @StateObject private var vm = TurntableViewModel()

    @State private var scanFolderName: String = ""
    @State private var imagesDirURL: URL?
    @State private var showSettingsSheet = false

    @State private var isReconstructing = false
    @State private var didSaveSuccessfully = false
    @State private var reconstructionProgress: Double = 0
    @State private var reconstructionStageTitle = "Подготовка…"
    @State private var reconstructionStatus = ""
    @State private var reconstructionTask: Task<Void, Never>?
    @State private var errorMessage: String?

    let onSaved: (ScanItem) -> Void

    private var accent: Color { ScanMode.turntable.accentColor }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if isReconstructing {
                reconstructionOverlay
            } else {
                cameraCaptureLayer
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            initializeScanFolderAndCamera()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            reconstructionTask?.cancel()
            vm.shutdownCamera()
        }
        .sheet(isPresented: $showSettingsSheet) {
            settingsSheet
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .alert("Поворотный столик", isPresented: Binding(
            get: { errorMessage != nil || vm.errorMessage != nil },
            set: { if !$0 { errorMessage = nil; vm.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? vm.errorMessage ?? "")
        }
    }

    // MARK: - Live Turntable Capture View
    private var cameraCaptureLayer: some View {
        ZStack {
            // Strictly screen-bounded camera layer so HUD never overflows on iPhone 14 Pro
            GeometryReader { geo in
                ZStack {
                    TurntableCameraPreview(session: vm.captureSession) { devPt, viewPt in
                        vm.handleTapFocus(devicePoint: devPt, viewPoint: viewPt)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()

                    // Shutter Flash Feedback
                    Color.white
                        .opacity(vm.shutterFlashOpacity)
                        .allowsHitTesting(false)

                    // Subtle Center Alignment Guide for Turntable
                    turntableAlignmentOverlay
                        .allowsHitTesting(false)

                    // Tap-to-focus yellow reticle
                    if let pt = vm.focusIndicatorPoint {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.yellow, lineWidth: 2)
                            .frame(width: 68, height: 68)
                            .position(pt)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()

            // Countdown Overlay (3-2-1 before auto shooting starts)
            if vm.countdownRemaining > 0 {
                ZStack {
                    Color.black.opacity(0.45).ignoresSafeArea()
                    VStack(spacing: 12) {
                        Text("\(vm.countdownRemaining)")
                            .font(.system(size: 96, weight: .bold, design: .rounded))
                            .foregroundStyle(accent)
                        Text("Запустите вращение столика")
                            .font(.headline)
                            .foregroundStyle(.white)
                    }
                }
            }

            // Safe-area-constrained Top & Bottom HUD
            VStack(spacing: 0) {
                topBar
                Spacer()
                bottomHUD
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var turntableAlignmentOverlay: some View {
        ZStack {
            Circle()
                .stroke(style: StrokeStyle(lineWidth: 1.2, dash: [6, 6]))
                .foregroundStyle(Color.white.opacity(0.32))
                .frame(width: 240, height: 240)
            Rectangle()
                .fill(Color.white.opacity(0.28))
                .frame(width: 24, height: 1)
            Rectangle()
                .fill(Color.white.opacity(0.28))
                .frame(width: 1, height: 24)
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                vm.shutdownCamera()
                cleanupCurrentFolderIfUnsaved()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .layoutPriority(1)

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                Circle()
                    .fill(vm.isAutoShooting ? Color.red : (vm.shotCount >= 12 ? Color.green : accent))
                    .frame(width: 8, height: 8)

                if vm.targetShotsPerRing > 0 {
                    Text("\(vm.shotCount) / \(vm.targetShotsPerRing) кадр.")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                } else {
                    Text("Кадров: \(vm.shotCount)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                }

                if vm.isAEAFLocked {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())

            Spacer(minLength: 4)

            Button {
                showSettingsSheet = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .layoutPriority(1)
        }
    }

    private var bottomHUD: some View {
        VStack(spacing: 10) {
            // Last photo preview + Undo button + Tip banner
            HStack(alignment: .bottom, spacing: 10) {
                if let thumb = vm.lastThumbnail {
                    HStack(spacing: 8) {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.35), lineWidth: 1))

                        Button {
                            vm.deleteLastShot()
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                }

                Spacer()

                if vm.shotCount == 0 {
                    Text("Тапните по объекту для фокуса • Однотонный фон даст лучший 3D")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                } else if vm.isAutoShooting {
                    Text("Интервал \(String(format: "%.1f", vm.intervalSeconds))с • Не двигайте штатив")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.55), in: Capsule())
                }
            }

            // Quick Studio Controls Row
            HStack(spacing: 6) {
                quickPill(
                    title: vm.isAEAFLocked ? "Блок AF/AE" : "Авто AF/AE",
                    icon: vm.isAEAFLocked ? "lock.fill" : "lock.open",
                    active: vm.isAEAFLocked,
                    activeColor: .yellow
                ) { vm.toggleAEAFLock() }

                quickPill(
                    title: String(format: "%.1f×", vm.zoomFactor),
                    icon: "magnifyingglass",
                    active: vm.zoomFactor > 1.05,
                    activeColor: .cyan
                ) { vm.cycleZoom() }

                quickPill(
                    title: vm.useVisionBackgroundMask ? "AI Маска" : "Без маски",
                    icon: "person.and.background.dotted",
                    active: vm.useVisionBackgroundMask,
                    activeColor: accent
                ) { vm.useVisionBackgroundMask.toggle() }

                if vm.hasTorch {
                    quickPill(
                        title: "Свет",
                        icon: vm.torchOn ? "flashlight.on.fill" : "flashlight.off.fill",
                        active: vm.torchOn,
                        activeColor: .orange
                    ) { vm.toggleTorch() }
                }
            }

            // Interval & Primary Action Bar
            HStack(spacing: 10) {
                // Single Manual Shot (great for hand-turned tables)
                Button {
                    vm.takeManualShot()
                } label: {
                    Image(systemName: "camera.fill")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .disabled(vm.isAutoShooting || vm.countdownRemaining > 0)

                // Start / Pause Automatic Interval Capture
                Button {
                    vm.toggleAutoShooting()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: (vm.isAutoShooting || vm.countdownRemaining > 0) ? "pause.fill" : "play.fill")
                            .font(.headline)
                        Text(autoButtonTitle)
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background((vm.isAutoShooting || vm.countdownRemaining > 0) ? Color.red : accent)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                // Finish & Reconstruct 3D (or Save PC Photos)
                if vm.shotCount >= (vm.pcPhotosOnlyMode ? 3 : 12) {
                    Button {
                        finishAndProcess()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: vm.pcPhotosOnlyMode ? "tray.and.arrow.down.fill" : "cube.fill")
                            Text(vm.pcPhotosOnlyMode ? "Сохранить" : "3D")
                                .font(.headline)
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 52)
                        .background(Color.cyan)
                        .foregroundStyle(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .disabled(vm.isAutoShooting || vm.countdownRemaining > 0)
                }
            }
        }
    }

    private var autoButtonTitle: String {
        if vm.countdownRemaining > 0 { return "Отмена" }
        if vm.isAutoShooting { return "Пауза (\(vm.shotCount))" }
        return vm.shotCount == 0 ? "Старт (\(String(format: "%.1f", vm.intervalSeconds))с)" : "Ещё круг"
    }

    private func quickPill(
        title: String,
        icon: String,
        active: Bool,
        activeColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .background(active ? activeColor.opacity(0.24) : Color.black.opacity(0.45), in: Capsule())
            .overlay(Capsule().stroke(active ? activeColor : Color.white.opacity(0.18), lineWidth: 1))
            .foregroundStyle(active ? activeColor : .white)
        }
    }

    // MARK: - Settings Sheet
    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("Интервальная съёмка") {
                    Picker("Интервал между кадрами", selection: $vm.intervalSeconds) {
                        Text("0.6 сек (быстрый столик)").tag(0.6)
                        Text("0.8 сек").tag(0.8)
                        Text("1.0 сек (стандарт)").tag(1.0)
                        Text("1.5 сек").tag(1.5)
                        Text("2.0 сек (медленный)").tag(2.0)
                        Text("3.0 сек (вручную)").tag(3.0)
                    }

                    Picker("Автостоп за 1 круг", selection: $vm.targetShotsPerRing) {
                        Text("24 кадра (шаг 15°)").tag(24)
                        Text("36 кадров (шаг 10°)").tag(36)
                        Text("48 кадров (шаг 7.5°)").tag(48)
                        Text("60 кадров (шаг 6°)").tag(60)
                        Text("80 кадров (максимум)").tag(80)
                        Text("Без лимита (стоп вручную)").tag(0)
                    }

                    Toggle("Таймер 3 сек перед стартом", isOn: $vm.useStartTimer3s)
                    Toggle("Автоблок фокуса, света и ББ", isOn: $vm.autoLockOnStart)
                }

                Section("Отсечение фона и реконструкция") {
                    Toggle("AI-маска фона (Apple Vision)", isOn: $vm.useVisionBackgroundMask)
                    Text("Удаляет неподвижную комнату/стол за вращающимся объектом, чтобы фотограмметрия корректно вычисляла углы поворота. Исходники для ПК всегда сохраняются без обрезки.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Высокая чувствительность (гладкие детали)", isOn: $vm.highFeatureSensitivity)
                    Toggle("Сохранять исходные 12MP фото для ПК (.ZIP)", isOn: $vm.keepRawPhotosForPC)
                    Toggle("Только сохранить фото для ПК (без сборки на iPhone)", isOn: $vm.pcPhotosOnlyMode)
                }

                Section("Как получить идеальный 3D-скан на столике") {
                    Text("1. Поставьте iPhone на штатив и наведите на центр объекта.\n2. Позади объекта желателен однотонный матовый фон и мягкий рассеянный свет без жёстких теней.\n3. Снимите 1-й круг (36–48 кадров) сбоку, поставьте на паузу, поднимите штатив повыше под углом ~45° и нажмите «Ещё круг» для верхней части детали.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Поворотный столик")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") { showSettingsSheet = false }
                }
            }
        }
    }

    // MARK: - Reconstruction Progress Overlay
    private var reconstructionOverlay: some View {
        VStack(spacing: 22) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.15), lineWidth: 10)
                    .frame(width: 120, height: 120)
                Circle()
                    .trim(from: 0, to: reconstructionProgress)
                    .stroke(accent, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 120, height: 120)
                Text("\(Int(reconstructionProgress * 100))%")
                    .font(.title2.bold().monospacedDigit())
                    .foregroundStyle(.white)
            }

            VStack(spacing: 8) {
                Text(reconstructionStageTitle)
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text(reconstructionStatus)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text("Не сворачивайте приложение до завершения")
                    .font(.caption2)
                    .foregroundStyle(accent.opacity(0.85))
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

    // MARK: - Lifecycle & Reconstruction Logic
    private func initializeScanFolderAndCamera() {
        do {
            let (folderName, folderURL) = try scansManager.createScanDirectory(prefix: "turntable")
            let imagesDir = folderURL.appendingPathComponent("Images", isDirectory: true)
            try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
            self.scanFolderName = folderName
            self.imagesDirURL = imagesDir
            vm.prepare(imagesDir: imagesDir)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func finishAndProcess() {
        guard !isReconstructing, let imagesDirURL else { return }
        let shotURLs = vm.capturedURLs
        guard !shotURLs.isEmpty else { return }

        vm.shutdownCamera()

        let pcOnly = vm.pcPhotosOnlyMode || !DeviceCapabilities.supportsOnDevicePhotogrammetry
        let useMask = vm.useVisionBackgroundMask
        let highSens = vm.highFeatureSensitivity
        let keepRaw = vm.keepRawPhotosForPC || pcOnly
        let isSingleContinuousPass = !vm.didTakeMultiplePasses

        isReconstructing = true
        reconstructionProgress = 0
        reconstructionStageTitle = pcOnly ? "Сохранение фотосерии для ПК" : "3D-сборка с поворотного столика"
        reconstructionStatus = pcOnly ? "Регистрация \(shotURLs.count) снимков…" : "Освобождение памяти камеры…"

        let folderURL = scansManager.scansRootURL.appendingPathComponent(scanFolderName, isDirectory: true)
        let maskedDirURL = folderURL.appendingPathComponent("MaskedImages", isDirectory: true)
        let outputUSDZ = folderURL.appendingPathComponent("turntable_scan.usdz")

        reconstructionTask = Task {
            do {
                if pcOnly {
                    let saved = scansManager.registerRawPhotosOnlyScan(
                        folderName: scanFolderName,
                        mode: .turntable,
                        defaultNamePrefix: "Столик (Фото)",
                        rawImagesFolderName: "Images",
                        rawImagesCount: shotURLs.count,
                        notes: "Поворотный столик — \(shotURLs.count) исходных 12MP кадров для ПК (RealityCapture / Meshroom)"
                    )
                    didSaveSuccessfully = true
                    UIApplication.shared.isIdleTimerDisabled = false
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        onSaved(saved)
                    }
                    return
                }

                // Wait briefly for AVCaptureSession hardware buffers to release cleanly
                try? await Task.sleep(nanoseconds: 450_000_000)
                if Task.isCancelled { return }

                // Step 1: Optional Vision AI background masking (removes static room/desk behind object)
                var inputForPhotogrammetry = imagesDirURL
                var maskedNote = "без AI-маски"

                if useMask {
                    reconstructionStageTitle = "AI-отсечение фона (Vision)"
                    reconstructionStatus = "Обработка 0 из \(shotURLs.count) фото…"

                    let maskedCount = try await Task.detached(priority: .userInitiated) {
                        try TurntableBackgroundMasker.maskDirectory(
                            inputURLs: shotURLs,
                            outputDir: maskedDirURL
                        ) { done, total in
                            Task { @MainActor in
                                reconstructionProgress = (Double(done) / Double(max(1, total))) * 0.30
                                reconstructionStatus = "Маскирование фона: \(done) / \(total) фото…"
                            }
                        }
                    }.value

                    inputForPhotogrammetry = maskedDirURL
                    maskedNote = "AI-маска фона (\(maskedCount)/\(shotURLs.count))"
                }

                if Task.isCancelled { return }

                // Step 2: On-device PhotogrammetrySession reconstruction
                reconstructionStageTitle = "3D-реконструкция на iPhone"
                reconstructionStatus = "Сопоставление \(shotURLs.count) ракурсов…"

                var config = PhotogrammetrySession.Configuration()
                config.isObjectMaskingEnabled = true
                config.sampleOrdering = isSingleContinuousPass ? .sequential : .unordered
                config.featureSensitivity = highSens ? .high : .normal

                let pgSession = try PhotogrammetrySession(input: inputForPhotogrammetry, configuration: config)
                try pgSession.process(requests: [.modelFile(url: outputUSDZ, detail: .reduced)])

                let baseOffset = useMask ? 0.30 : 0.0
                let span = 1.0 - baseOffset
                var producedModelURL: URL? = nil

                outputLoop: for try await output in pgSession.outputs {
                    if Task.isCancelled {
                        pgSession.cancel()
                        return
                    }
                    switch output {
                    case .requestProgress(_, fractionComplete: let frac):
                        let clamped = max(0, min(1, frac))
                        reconstructionProgress = baseOffset + clamped * span
                        if clamped < 0.35 {
                            reconstructionStatus = "Выравнивание камер по кругу…"
                        } else if clamped < 0.75 {
                            reconstructionStatus = "Построение 3D-сетки…"
                        } else if clamped < 0.99 {
                            reconstructionStatus = "Запекание фототекстур…"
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

                // Clean up temporary masked folder regardless of outcome
                try? FileManager.default.removeItem(at: maskedDirURL)

                // Verify USDZ exists and is non-empty
                let finalURL = producedModelURL ?? outputUSDZ
                let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path)
                let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                guard FileManager.default.fileExists(atPath: finalURL.path), fileSize > 0 else {
                    throw NSError(
                        domain: "DualScan3D.Turntable",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Не удалось собрать 3D-модель (мало совпадений между кадрами или виден неподвижный фон). Совет: включите AI-маску фона, сделайте 36–60 кадров при мягком свете на однотонном фоне — или выберите «Только фото для ПК»."]
                    )
                }

                reconstructionProgress = 1.0
                reconstructionStatus = "Сохранение в библиотеку…"

                if !keepRaw {
                    try? FileManager.default.removeItem(at: imagesDirURL)
                }

                let saved = await scansManager.registerUSDZScan(
                    folderName: scanFolderName,
                    usdzFileName: finalURL.lastPathComponent,
                    mode: .turntable,
                    defaultNamePrefix: "Столик",
                    rawImagesFolderName: keepRaw ? "Images" : nil,
                    rawImagesCount: keepRaw ? shotURLs.count : 0,
                    notes: "Поворотный столик (\(shotURLs.count) кадров, \(maskedNote))"
                )

                didSaveSuccessfully = true
                UIApplication.shared.isIdleTimerDisabled = false
                UINotificationFeedbackGenerator().notificationOccurred(.success)

                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    onSaved(saved)
                }
            } catch {
                try? FileManager.default.removeItem(at: maskedDirURL)
                UIApplication.shared.isIdleTimerDisabled = false
                if !Task.isCancelled {
                    isReconstructing = false
                    // Keep captured photos so user can retry or switch to PC-only export!
                    vm.resume(imagesDir: imagesDirURL, existingURLs: shotURLs)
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
}
