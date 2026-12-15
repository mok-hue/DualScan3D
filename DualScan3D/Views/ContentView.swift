import SwiftUI

enum LargeScanSubMode: String, CaseIterable, Identifiable {
    case lidarMesh = "3D-сетка (OBJ/STL)"
    case roomPlan = "План комнаты"

    var id: String { rawValue }
}

struct ContentView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @State private var activeScanner: ScanMode?
    @State private var largeSubMode: LargeScanSubMode = .lidarMesh

    var body: some View {
        TabView {
            homeScanView
                .tabItem {
                    Label("Сканировать", systemImage: "viewfinder")
                }

            ScansLibraryView()
                .tabItem {
                    Label("Модели (\(scansManager.scans.count))", systemImage: "cube.box")
                }
        }
        .tint(.cyan)
        .fullScreenCover(item: $activeScanner) { mode in
            switch mode {
            case .smallObject:
                SmallObjectScannerView()
            case .lidarMesh:
                LidarMeshScannerView()
            case .roomPlan:
                RoomPlanScannerView()
            }
        }
    }

    private var homeScanView: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    deviceStatusCard

                    // MODE 1: Small Objects
                    scanModeCard(
                        badge: "РЕЖИМ 1 • ДО 1.5 МЕТРА",
                        title: "Маленькие объекты",
                        subtitle: "Фотограмметрия + LiDAR (Object Capture). Высокая детализация, точный масштаб и текстуры. Экспорт в USDZ + конвертация в OBJ / STL.",
                        icon: "cube.transparent.fill",
                        color: .cyan,
                        isSupported: DeviceCapabilities.supportsObjectCapture,
                        buttonTitle: "Сканировать объект"
                    ) {
                        activeScanner = .smallObject
                    }

                    // MODE 2: Large Objects & Rooms
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("РЕЖИМ 2 • КРУПНЫЕ ОБЪЕКТЫ И КОМНАТЫ")
                                .font(.caption2.bold())
                                .foregroundColor(.indigo)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.indigo.opacity(0.18), in: Capsule())

                            Spacer()

                            Image(systemName: largeSubMode == .lidarMesh ? "viewfinder.rectangular" : "house.and.flag")
                                .font(.title2)
                                .foregroundColor(largeSubMode == .lidarMesh ? .indigo : .mint)
                        }

                        Text("Большие объекты и комнаты")
                            .font(.title3.bold())
                            .foregroundColor(.white)

                        Picker("Тип большого скана", selection: $largeSubMode) {
                            ForEach(LargeScanSubMode.allCases) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)

                        Text(largeSubMode == .lidarMesh
                             ? "Сплошная 3D-сетка LiDAR в реальном времени. Подходит для комнат, мебели, техники и любых крупных объектов. Сразу сохраняет OBJ, STL и USDZ."
                             : "Архитектурный план помещения (Apple RoomPlan): автоматически распознаёт стены, окна, двери и мебель в чистый USDZ.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        let canLaunch = largeSubMode == .lidarMesh
                            ? DeviceCapabilities.supportsLidarMesh
                            : DeviceCapabilities.supportsRoomPlan

                        Button {
                            activeScanner = (largeSubMode == .lidarMesh) ? .lidarMesh : .roomPlan
                        } label: {
                            HStack {
                                Image(systemName: largeSubMode == .lidarMesh ? "camera.metering.matrix" : "house.fill")
                                Text(largeSubMode == .lidarMesh ? "Сканировать 3D-сетку" : "Сканировать план комнаты")
                            }
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(largeSubMode == .lidarMesh ? .indigo : .mint)
                        .foregroundColor(largeSubMode == .lidarMesh ? .white : .black)

                        if !canLaunch {
                            Text("Требуется iPhone Pro / iPad Pro с LiDAR")
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                    }
                    .padding(18)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22)
                            .stroke(Color.indigo.opacity(0.35), lineWidth: 1)
                    )

                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "folder.fill")
                            .foregroundColor(.cyan)
                        Text("Все готовые модели (.USDZ, .OBJ, .STL) доступны прямо в системном приложении «Файлы» → На iPhone → DualScan3D.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                }
                .padding()
            }
            .navigationTitle("DualScan3D")
        }
    }

    private var deviceStatusCard: some View {
        HStack(spacing: 12) {
            Image(systemName: DeviceCapabilities.supportsLidarMesh ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundColor(DeviceCapabilities.supportsLidarMesh ? .green : .orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(DeviceCapabilities.supportsLidarMesh ? "LiDAR-сканер активен" : "LiDAR не обнаружен")
                    .font(.subheadline.bold())
                Text(DeviceCapabilities.supportsLidarMesh
                     ? "Доступны оба режима: Object Capture, LiDAR Mesh и RoomPlan"
                     : "Для 3D-сканирования требуется iPhone Pro (12 Pro+) или iPad Pro")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func scanModeCard(
        badge: String,
        title: String,
        subtitle: String,
        icon: String,
        color: Color,
        isSupported: Bool,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(badge)
                    .font(.caption2.bold())
                    .foregroundColor(color)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(color.opacity(0.18), in: Capsule())

                Spacer()

                Image(systemName: icon)
                    .font(.title2)
                    .foregroundColor(color)
            }

            Text(title)
                .font(.title3.bold())
                .foregroundColor(.white)

            Text(subtitle)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(action: action) {
                HStack {
                    Image(systemName: "camera.viewfinder")
                    Text(buttonTitle)
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(color)
            .foregroundColor(.black)

            if !isSupported {
                Text("Требуется iPhone Pro / iPad Pro с LiDAR и iOS 17+")
                    .font(.caption)
                    .foregroundColor(.orange)
            }
        }
        .padding(18)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22))
        .overlay(
            RoundedRectangle(cornerRadius: 22)
                .stroke(color.opacity(0.35), lineWidth: 1)
        )
    }
}
