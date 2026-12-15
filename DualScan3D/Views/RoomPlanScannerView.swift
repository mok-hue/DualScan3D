import SwiftUI
import RoomPlan

#if !targetEnvironment(simulator)
private struct RoomCaptureContainer: UIViewRepresentable {
    let shouldStop: Bool
    let onProcessed: (CapturedRoom?, Error?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onProcessed: onProcessed)
    }

    func makeUIView(context: Context) -> RoomCaptureView {
        let view = RoomCaptureView(frame: .zero)
        view.delegate = context.coordinator
        let config = RoomCaptureSession.Configuration()
        view.captureSession.run(configuration: config)
        return view
    }

    func updateUIView(_ uiView: RoomCaptureView, context: Context) {
        if shouldStop && !context.coordinator.didStop {
            context.coordinator.didStop = true
            uiView.captureSession.stop()
        }
    }
    @objc(DualScan3DRoomCaptureCoordinator)
    final class Coordinator: NSObject, RoomCaptureViewDelegate {
        var didStop = false
        let onProcessed: (CapturedRoom?, Error?) -> Void

        init(onProcessed: @escaping (CapturedRoom?, Error?) -> Void) {
            self.onProcessed = onProcessed
            super.init()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func encode(with coder: NSCoder) {}

        func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool {
            return true
        }

        func captureView(didPresent processedResult: CapturedRoom, error: Error?) {
            DispatchQueue.main.async {
                self.onProcessed(processedResult, error)
            }
        }
    }
}
#endif

struct RoomPlanScannerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var scansManager: ScansManager

    @State private var shouldStop = false
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var savedRecord: ScanRecord?
    @State private var previewURL: URL?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            #if !targetEnvironment(simulator)
            if !DeviceCapabilities.supportsRoomPlan {
                unsupportedView
            } else if let record = savedRecord {
                completedView(record: record)
            } else {
                RoomCaptureContainer(shouldStop: shouldStop) { room, error in
                    handleProcessedRoom(room: room, error: error)
                }
                .ignoresSafeArea()

                VStack {
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.headline)
                                .foregroundColor(.white)
                                .padding(12)
                                .background(.ultraThinMaterial, in: Circle())
                        }

                        Spacer()

                        Text("План комнаты (RoomPlan)")
                            .font(.subheadline.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())

                        Spacer()
                        Color.clear.frame(width: 40, height: 40)
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)

                    if let err = errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.white)
                            .padding(10)
                            .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
                            .padding(.horizontal)
                    }

                    Spacer()

                    if isSaving {
                        ProgressView("Сохранение плана комнаты...")
                            .tint(.mint)
                            .foregroundColor(.white)
                            .padding(16)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 28)
                    } else {
                        Button {
                            isSaving = true
                            shouldStop = true
                        } label: {
                            Label("Завершить и сохранить план", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.mint)
                        .foregroundColor(.black)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 24)
                    }
                }
            }
            #else
            unsupportedView
            #endif
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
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
    private func handleProcessedRoom(room: CapturedRoom?, error: Error?) {
        if let error {
            errorMessage = "Ошибка RoomPlan: \(error.localizedDescription)"
            isSaving = false
            return
        }
        guard let room else {
            errorMessage = "Не удалось получить геометрию комнаты."
            isSaving = false
            return
        }

        let created = scansManager.createScanDirectory(prefix: "RoomPlan")
        let fileName = "room_plan.usdz"
        let outputURL = created.url.appendingPathComponent(fileName)

        do {
            try room.export(to: outputURL)
            let formatter = DateFormatter()
            formatter.dateFormat = "dd.MM HH:mm"
            let wallsCount = room.walls.count
            let objectsCount = room.objects.count
            let record = ScanRecord(
                id: UUID(),
                name: "Комната \(formatter.string(from: Date()))",
                mode: .roomPlan,
                createdAt: Date(),
                folderName: created.folderName,
                primaryFileName: fileName,
                vertexCount: nil,
                faceCount: nil,
                notes: "Стен: \(wallsCount) • Объектов мебели: \(objectsCount)"
            )
            scansManager.registerScan(record)
            savedRecord = record
        } catch {
            errorMessage = "Ошибка экспорта USDZ: \(error.localizedDescription)"
        }
        isSaving = false
    }
    #endif

    private func completedView(record: ScanRecord) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "house.circle.fill")
                .font(.system(size: 68))
                .foregroundColor(.mint)

            Text("План комнаты готов!")
                .font(.title2.bold())
                .foregroundColor(.white)

            if let notes = record.notes {
                Text(notes)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            if let url = scansManager.primaryPreviewURL(for: record) {
                Button {
                    previewURL = url
                } label: {
                    Label("Открыть 3D-план", systemImage: "arkit")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.mint)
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

    private var unsupportedView: some View {
        VStack(spacing: 18) {
            Image(systemName: "house.slash")
                .font(.system(size: 56))
                .foregroundColor(.orange)

            Text("RoomPlan недоступен")
                .font(.title3.bold())
                .foregroundColor(.white)

            Text("Автоматический план комнаты требует iPhone Pro / iPad Pro со сканером LiDAR.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            Button("Закрыть") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(.mint)
            .foregroundColor(.black)
        }
    }
}
