import SwiftUI
import UIKit

struct TrueDepthScannerView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @Environment(\.dismiss) private var dismiss

    @StateObject private var vm = TrueDepthViewModel()
    @State private var showSettingsSheet = false
    @State private var isSaving = false

    let onSaved: (ScanItem) -> Void

    var body: some View {
        ZStack {
            // Strictly screen-bounded camera layer so scaledToFill never pushes HUD off-screen
            GeometryReader { geo in
                ZStack {
                    Color.black
                    if let img = vm.previewImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    } else {
                        VStack(spacing: 12) {
                            ProgressView()
                                .tint(.mint)
                                .scaleEffect(1.3)
                            Text("Инициализация TrueDepth…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()

            // Center Crosshair + Laser Rangefinder
            if vm.countdownRemaining == 0 && !vm.isCapturing && !vm.isProcessing {
                VStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .stroke(Color.mint.opacity(0.85), lineWidth: 1.5)
                            .frame(width: 40, height: 40)
                        Circle()
                            .fill(Color.mint)
                            .frame(width: 5, height: 5)
                    }
                    if let mm = vm.centerDepthMM {
                        let inRange = Double(mm) >= vm.minDepthCM * 10 && Double(mm) <= vm.maxDepthCM * 10
                        Text("\(mm) мм")
                            .font(.caption.bold().monospacedDigit())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                            .foregroundStyle(inRange ? Color.mint : Color.orange)
                    }
                }
                .allowsHitTesting(false)
            }

            // Countdown Overlay
            if vm.countdownRemaining > 0 {
                ZStack {
                    Color.black.opacity(0.45).ignoresSafeArea()
                    VStack(spacing: 12) {
                        Text("\(vm.countdownRemaining)")
                            .font(.system(size: 96, weight: .bold, design: .rounded))
                            .foregroundStyle(.mint)
                        Text("Держите объект неподвижно")
                            .font(.headline)
                            .foregroundStyle(.white)
                    }
                }
            }

            // Capturing / Processing Overlay
            if vm.isCapturing || vm.isProcessing || isSaving {
                ZStack {
                    Color.black.opacity(0.55).ignoresSafeArea()
                    VStack(spacing: 16) {
                        if vm.isCapturing {
                            ZStack {
                                Circle()
                                    .stroke(Color.white.opacity(0.2), lineWidth: 8)
                                    .frame(width: 96, height: 96)
                                Circle()
                                    .trim(from: 0, to: vm.captureProgress)
                                    .stroke(Color.mint, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .frame(width: 96, height: 96)
                                Text("\(Int(vm.captureProgress * 100))%")
                                    .font(.headline.monospacedDigit())
                                    .foregroundStyle(.white)
                            }
                            Text("Усреднение 20 кадров + фототекстура…")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                        } else {
                            ProgressView()
                                .tint(.mint)
                                .scaleEffect(1.5)
                            Text(isSaving ? "Запекание текстуры в USDZ / OBJ / STL / PLY…" : "Построение точной 3D-сетки…")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(28)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                }
            }

            // Top & Bottom HUD — safely constrained inside iPhone safe area
            VStack(spacing: 0) {
                topBar
                Spacer()
                bottomControls
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { vm.startCamera() }
        .onDisappear { vm.stopCamera() }
        .alert("TrueDepth", isPresented: Binding(
            get: { vm.errorMessage != nil },
            set: { if !$0 { vm.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(vm.errorMessage ?? "")
        }
        .sheet(isPresented: $showSettingsSheet) {
            settingsSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                vm.cancelActiveScan()
                vm.stopCamera()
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

            HStack(spacing: 6) {
                Circle()
                    .fill(vm.validPixelPercent > 5 ? Color.mint : Color.orange)
                    .frame(width: 8, height: 8)
                Text("\(vm.resolutionText) • \(vm.validPixelPercent)%")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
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

    private var bottomControls: some View {
        VStack(spacing: 12) {
            // Quick Mode Pills
            HStack(spacing: 8) {
                quickTogglePill(
                    title: vm.showHeatmap ? "Теплокарта" : "Камера",
                    icon: "flame.fill",
                    active: vm.showHeatmap
                ) { vm.showHeatmap.toggle() }

                quickTogglePill(
                    title: vm.solidBaseMode ? "Твёрдое STL" : "Поверхность",
                    icon: vm.solidBaseMode ? "cube.fill" : "square.3.layers.3d",
                    active: vm.solidBaseMode
                ) { vm.solidBaseMode.toggle() }

                quickTogglePill(
                    title: "Таймер 3с",
                    icon: "timer",
                    active: vm.useTimer3s
                ) { vm.useTimer3s.toggle() }
            }

            // Distance Clipping Sliders
            VStack(spacing: 8) {
                HStack {
                    Text("Глубина сканирования (отсечение фона):")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 6)
                    Text("\(Int(vm.minDepthCM))–\(Int(vm.maxDepthCM)) см")
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(.mint)
                }

                HStack(spacing: 8) {
                    Text("От")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, alignment: .leading)
                    Slider(value: $vm.minDepthCM, in: 10...45, step: 1)
                        .tint(.mint)
                        .onChange(of: vm.minDepthCM) { _, newVal in
                            if vm.maxDepthCM < newVal + 6 {
                                vm.maxDepthCM = min(100, newVal + 6)
                            }
                        }
                    Text("\(Int(vm.minDepthCM)) см")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }

                HStack(spacing: 8) {
                    Text("До")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, alignment: .leading)
                    Slider(value: $vm.maxDepthCM, in: 18...100, step: 1)
                        .tint(.cyan)
                        .onChange(of: vm.maxDepthCM) { _, newVal in
                            if vm.minDepthCM > newVal - 6 {
                                vm.minDepthCM = max(10, newVal - 6)
                            }
                        }
                    Text("\(Int(vm.maxDepthCM)) см")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
            .padding(12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            // Main Scan Trigger Button
            Button {
                if vm.countdownRemaining > 0 || vm.isCapturing {
                    vm.cancelActiveScan()
                } else {
                    vm.triggerScan { mesh in
                        saveTrueDepthMesh(mesh)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: (vm.countdownRemaining > 0 || vm.isCapturing) ? "stop.fill" : "viewfinder.circle.fill")
                        .font(.title3)
                    Text((vm.countdownRemaining > 0 || vm.isCapturing) ? "Отмена" : "Сканировать с текстурой")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background((vm.countdownRemaining > 0 || vm.isCapturing) ? Color.red : Color.mint)
                .foregroundStyle((vm.countdownRemaining > 0 || vm.isCapturing) ? .white : .black)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .disabled(vm.isProcessing || isSaving)
        }
    }

    private func quickTogglePill(title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(active ? Color.mint.opacity(0.25) : Color.black.opacity(0.45), in: Capsule())
            .overlay(Capsule().stroke(active ? Color.mint : Color.white.opacity(0.2), lineWidth: 1))
            .foregroundStyle(active ? Color.mint : .white)
        }
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("Качество сетки") {
                    Picker("Плотность вершин", selection: $vm.strideStep) {
                        Text("Максимум (1:1)").tag(1)
                        Text("Средняя (1:2)").tag(2)
                        Text("Лёгкая (1:3)").tag(3)
                    }
                    Toggle("Сглаживание шума (с сохранением граней)", isOn: $vm.smoothFilter)
                }

                Section("Геометрия для 3D-печати") {
                    Toggle("Замкнутое твёрдое тело (барельеф +4 мм)", isOn: $vm.solidBaseMode)
                    Text("Включите, чтобы закрыть заднюю стенку — полученный STL можно сразу отправлять в слайсер.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Совет по точности и текстуре") {
                    Text("Оптимальная дистанция для ИК-проектора TrueDepth — 18–35 см. Хорошее равномерное освещение сделает фототекстуру чёткой и без теней.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Настройки TrueDepth")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") { showSettingsSheet = false }
                }
            }
        }
    }

    private func saveTrueDepthMesh(_ mesh: RawMeshData) {
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                let note = vm.solidBaseMode
                    ? "TrueDepth (20 кадров + HD-текстура, твёрдое тело +4 мм, зона \(Int(vm.minDepthCM))–\(Int(vm.maxDepthCM)) см)"
                    : "TrueDepth (20 кадров + HD-текстура, поверхность, зона \(Int(vm.minDepthCM))–\(Int(vm.maxDepthCM)) см)"
                let item = try await scansManager.saveMeshScan(
                    mesh: mesh,
                    mode: .trueDepth,
                    defaultNamePrefix: "TrueDepth",
                    baseFileName: "truedepth_scan",
                    notes: note
                )
                vm.stopCamera()
                onSaved(item)
                dismiss()
            } catch {
                vm.errorMessage = error.localizedDescription
            }
        }
    }
}
