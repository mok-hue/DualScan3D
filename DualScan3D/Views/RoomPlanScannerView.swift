import SwiftUI
import RoomPlan
import UIKit
private struct RoomCaptureContainer: UIViewRepresentable {
    @Binding var isScanning: Bool
    var onFinished: (CapturedRoom) -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinished: onFinished, onError: onError)
    }

    func makeUIView(context: Context) -> RoomCaptureView {
        let view = RoomCaptureView(frame: .zero)
        view.delegate = context.coordinator
        context.coordinator.roomView = view
        let config = RoomCaptureSession.Configuration()
        view.captureSession.run(configuration: config)
        return view
    }

    func updateUIView(_ uiView: RoomCaptureView, context: Context) {
        if !isScanning && !context.coordinator.didStop {
            context.coordinator.didStop = true
            uiView.captureSession.stop()
        }
    }

    static func dismantleUIView(_ uiView: RoomCaptureView, coordinator: Coordinator) {
        if !coordinator.didStop {
            coordinator.didStop = true
            uiView.captureSession.stop()
        }
    }

    @objc(DualScan3DRoomCaptureCoordinator)
    final class Coordinator: NSObject, RoomCaptureViewDelegate {
        let onFinished: (CapturedRoom) -> Void
        let onError: (String) -> Void
        weak var roomView: RoomCaptureView?
        var didStop = false

        init(onFinished: @escaping (CapturedRoom) -> Void, onError: @escaping (String) -> Void) {
            self.onFinished = onFinished
            self.onError = onError
        }
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func encode(with coder: NSCoder) {}
        func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool {
            if let error {
                Task { @MainActor in
                    self.onError(error.localizedDescription)
                }
                return false
            }
            return true
        }

        func captureView(didPresent processedResult: CapturedRoom, error: Error?) {
            if let error {
                Task { @MainActor in
                    self.onError(error.localizedDescription)
                }
                return
            }
            Task { @MainActor in
                self.onFinished(processedResult)
            }
        }
    }
}

struct RoomPlanScannerView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @Environment(\.dismiss) private var dismiss

    @State private var isScanning = true
    @State private var isSaving = false
    @State private var errorMessage: String?

    let onSaved: (ScanItem) -> Void

    var body: some View {
        ZStack {
            RoomCaptureContainer(
                isScanning: $isScanning,
                onFinished: { capturedRoom in
                    saveRoom(capturedRoom)
                },
                onError: { msg in
                    errorMessage = msg
                }
            )
            .ignoresSafeArea()

            VStack {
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
                    Text("План комнаты (RoomPlan)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                    Color.clear.frame(width: 38, height: 38)
                }

                Spacer()

                if isScanning {
                    Button {
                        isScanning = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                            Text("Завершить план")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color.orange)
                        .foregroundStyle(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
            }
            .padding()

            if isSaving {
                ZStack {
                    Color.black.opacity(0.6).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.orange)
                            .scaleEffect(1.4)
                        Text("Сохранение 3D-плана…")
                            .font(.headline)
                            .foregroundStyle(.white)
                    }
                    .padding(26)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                }
            }
        }
        .alert("RoomPlan", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func saveRoom(_ room: CapturedRoom) {
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                let (folderName, folderURL) = try scansManager.createScanDirectory(prefix: "room")
                let usdzName = "room_plan.usdz"
                let usdzURL = folderURL.appendingPathComponent(usdzName)
                try room.export(to: usdzURL, exportOptions: .mesh)

                let summary = "Стены: \(room.walls.count) • Двери: \(room.doors.count) • Окна: \(room.windows.count) • Объекты: \(room.objects.count)"
                let saved = await scansManager.registerUSDZScan(
                    folderName: folderName,
                    usdzFileName: usdzName,
                    mode: .roomPlan,
                    defaultNamePrefix: "Комната",
                    notes: summary
                )
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onSaved(saved)
                dismiss()
            } catch {
                errorMessage = "Не удалось сохранить план: \(error.localizedDescription)"
            }
        }
    }
}
