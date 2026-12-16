import SwiftUI
import UIKit

struct ScannerHomeView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @State private var activeMode: ScanMode?
    @State private var unsupportedAlertMode: ScanMode?

    let onOpenScan: (ScanItem) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Header Hero
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("DualScan3D")
                                .font(.largeTitle.bold())
                                .foregroundStyle(.white)
                            Spacer()
                            Text("v2.6")
                                .font(.caption.bold().monospaced())
                                .foregroundStyle(.cyan)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.cyan.opacity(0.16), in: Capsule())
                        }
                        Text("Выберите режим 3D-сканирования под задачу и размер объекта")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    // 5 Mode Cards
                    VStack(spacing: 13) {
                        ForEach(ScanMode.allCases) { mode in
                            modeCard(mode)
                        }
                    }

                    // Pro Tip Card
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Как получить максимальную точность", systemImage: "sparkles")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.cyan)
                        Text("• Вращающаяся платформа: выберите «Поворотный столик» (телефон на штативе + однотонный фон + AI-маска фона).\n• Мелкие детали с рук: «Объекты» (360°) или «Фронтальная TrueDepth» (0.5–1.5 мм, режим твёрдого STL).\n• Комнаты и крупные объекты: «LiDAR 3D-сетка» (4K Фото) или «План комнаты».")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(16)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    )
                }
                .padding()
            }
            .background(Color(red: 0.05, green: 0.07, blue: 0.11).ignoresSafeArea())
            .navigationBarHidden(true)
            .fullScreenCover(item: $activeMode) { mode in
                switch mode {
                case .objectCapture:
                    ObjectCaptureScannerView { saved in onOpenScan(saved) }
                        .environmentObject(scansManager)
                case .turntable:
                    TurntableScannerView { saved in onOpenScan(saved) }
                        .environmentObject(scansManager)
                case .trueDepth:
                    TrueDepthScannerView { saved in onOpenScan(saved) }
                        .environmentObject(scansManager)
                case .lidarMesh:
                    LidarMeshScannerView { saved in onOpenScan(saved) }
                        .environmentObject(scansManager)
                case .roomPlan:
                    RoomPlanScannerView { saved in onOpenScan(saved) }
                        .environmentObject(scansManager)
                }
            }
            .alert("Режим недоступен", isPresented: Binding(
                get: { unsupportedAlertMode != nil },
                set: { if !$0 { unsupportedAlertMode = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                if let mode = unsupportedAlertMode {
                    Text("Устройство не поддерживает необходимые датчики для режима «\(mode.title)».")
                }
            }
        }
    }

    private func modeCard(_ mode: ScanMode) -> some View {
        let supported = DeviceCapabilities.isSupported(mode)

        return Button {
            if supported {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                activeMode = mode
            } else {
                unsupportedAlertMode = mode
            }
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(mode.accentColor.opacity(supported ? 0.18 : 0.07))
                        .frame(width: 56, height: 56)
                    Image(systemName: mode.systemImage)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(supported ? mode.accentColor : .gray)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(mode.title)
                            .font(.headline)
                            .foregroundStyle(supported ? .white : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Spacer(minLength: 4)
                        Text(supported ? mode.accuracyBadge : "Недоступно")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                (supported ? mode.accentColor : Color.gray).opacity(0.18),
                                in: Capsule()
                            )
                            .foregroundStyle(supported ? mode.accentColor : .gray)
                            .lineLimit(1)
                    }

                    Text(mode.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                }
            }
            .padding(14)
            .background(
                LinearGradient(
                    colors: [
                        Color.white.opacity(supported ? 0.07 : 0.03),
                        Color.white.opacity(supported ? 0.04 : 0.02)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(supported ? mode.accentColor.opacity(0.28) : Color.white.opacity(0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}
