import SwiftUI
import UIKit
import QuickLook

struct ScanDetailView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @Environment(\.dismiss) private var dismiss

    let scanID: UUID

    // Native SwiftUI QuickLook state — closes cleanly via system ✕ every time!
    @State private var quickLookURL: URL?

    // Embedded 3D viewport controls
    @State private var wireframe = false
    @State private var autoRotate = true

    // Export state
    @State private var exportScale: ExportUnitScale = .millimeters
    @State private var busyFormat: String?
    @State private var shareURL: URL?
    @State private var showShareSheet = false
    @State private var exportError: String?

    // Rename & delete state
    @State private var showRenameAlert = false
    @State private var renameText = ""
    @State private var showDeleteConfirm = false

    private var scan: ScanItem? {
        scansManager.scans.first { $0.id == scanID }
    }

    var body: some View {
        Group {
            if let scan {
                contentView(for: scan)
            } else {
                ContentUnavailableView("Скан не найден", systemImage: "cube.transparent")
            }
        }
        .background(Color(red: 0.05, green: 0.07, blue: 0.11).ignoresSafeArea())
        // Native QuickLook modifier — eliminates stuck ✕ button completely!
        .quickLookPreview($quickLookURL)
        .sheet(isPresented: $showShareSheet) {
            if let shareURL {
                ShareSheet(items: [shareURL])
            }
        }
        .alert("Переименовать скан", isPresented: $showRenameAlert) {
            TextField("Название", text: $renameText)
            Button("Сохранить") {
                scansManager.renameScan(id: scanID, newName: renameText)
            }
            Button("Отмена", role: .cancel) {}
        }
        .alert("Удалить скан?", isPresented: $showDeleteConfirm) {
            Button("Удалить", role: .destructive) {
                if let scan {
                    scansManager.deleteScan(scan)
                }
                dismiss()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Все файлы этой 3D-модели будут удалены с устройства.")
        }
        .alert("Ошибка экспорта", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
    }

    @ViewBuilder
    private func contentView(for scan: ScanItem) -> some View {
        let previewFile = scansManager.primaryPreviewURL(for: scan)
            ?? scansManager.fileURL(for: scan, fileName: scan.objFileName)
            ?? scansManager.fileURL(for: scan, fileName: scan.stlFileName)

        ScrollView {
            VStack(spacing: 18) {
                // 1. Embedded Interactive 3D Viewport
                ZStack(alignment: .topTrailing) {
                    if let previewFile {
                        InteractiveSceneView(
                            modelURL: previewFile,
                            wireframe: wireframe,
                            autoRotate: autoRotate
                        )
                        .frame(height: 310)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(scan.mode.accentColor.opacity(0.35), lineWidth: 1)
                        )
                    } else {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                            .frame(height: 200)
                            .overlay(
                                VStack(spacing: 8) {
                                    Image(systemName: scan.rawImagesFolderName != nil ? "photo.stack.fill" : "cube.transparent")
                                        .font(.largeTitle)
                                        .foregroundStyle(scan.mode.accentColor)
                                    Text(scan.rawImagesFolderName != nil
                                         ? "Набор исходных фото для ПК (\(scan.rawImagesCount) кадров)"
                                         : "3D-файл предпросмотра отсутствует")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                    if scan.rawImagesFolderName != nil {
                                        Text("Выгрузите .ZIP ниже для RealityCapture или Meshroom")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding()
                            )
                    }

                    // Overlay toolbar over 3D viewport
                    if previewFile != nil {
                    HStack(spacing: 8) {
                        Button {
                            wireframe.toggle()
                        } label: {
                            Image(systemName: wireframe ? "grid.circle.fill" : "grid.circle")
                                .font(.title3)
                                .foregroundStyle(wireframe ? scan.mode.accentColor : .white)
                                .padding(8)
                                .background(.ultraThinMaterial, in: Circle())
                        }

                        Button {
                            autoRotate.toggle()
                        } label: {
                            Image(systemName: autoRotate ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath.circle")
                                .font(.title3)
                                .foregroundStyle(autoRotate ? scan.mode.accentColor : .white)
                                .padding(8)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                    .padding(12)
                    }
                }

                // 2. Primary AR / QuickLook Button
                if previewFile != nil {
                Button {
                    openQuickLook(for: scan)
                } label: {
                    HStack(spacing: 10) {
                        if busyFormat == "USDZ_PREVIEW" {
                            ProgressView()
                                .tint(.black)
                        } else {
                            Image(systemName: "arkit")
                                .font(.headline)
                        }
                        Text("Открыть 3D / AR просмотр (QuickLook)")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(scan.mode.accentColor)
                    .foregroundStyle(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .disabled(busyFormat != nil)
                }

                // 3. Metrics & Real-World Dimensions Card
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(scan.mode.title, systemImage: scan.mode.systemImage)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(scan.mode.accentColor)
                        Spacer()
                        Text(scansManager.folderSizeString(for: scan))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if let dim = scan.dimensions, dim.isValid {
                        HStack(spacing: 12) {
                            Image(systemName: "ruler.fill")
                                .foregroundStyle(scan.mode.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Габариты (Ш × В × Г)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("\(dim.formattedMM)   (\(dim.formattedCM))")
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                    }

                    HStack(spacing: 12) {
                        statPill(title: "Треугольники", value: formatCount(scan.triangleCount))
                        statPill(title: "Вершины", value: formatCount(scan.vertexCount))
                    }

                    if let notes = scan.notes, !notes.isEmpty {
                        Text(notes)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                // 4. Export Section (STL mm/m, OBJ, PLY, USDZ)
                VStack(alignment: .leading, spacing: 14) {
                    Text("Экспорт 3D-модели")
                        .font(.headline)

                    if previewFile != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Масштаб для STL / OBJ / PLY")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("Масштаб", selection: $exportScale) {
                            ForEach(ExportUnitScale.allCases) { scale in
                                Text(scale.title).tag(scale)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        ForEach(ExportFormat.allCases) { format in
                            Button {
                                exportAndShare(scan: scan, format: format)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(format.title)
                                            .font(.headline)
                                            .foregroundStyle(.white)
                                        Spacer()
                                        if busyFormat == format.rawValue {
                                            ProgressView().scaleEffect(0.8)
                                        } else {
                                            Image(systemName: "square.and.arrow.up")
                                                .font(.subheadline)
                                                .foregroundStyle(scan.mode.accentColor)
                                        }
                                    }
                                    Text(format.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .disabled(busyFormat != nil)
                        }
                    }

                    }

                    // Raw Photos ZIP Export for PC Photogrammetry (RealityCapture / Meshroom)
                    if scan.rawImagesFolderName != nil {
                        if previewFile != nil {
                            Divider().overlay(Color.white.opacity(0.1))
                        }
                        Button {
                            exportRawPhotosZip(scan: scan)
                        } label: {
                            HStack(spacing: 10) {
                                if busyFormat == "RAW_ZIP" {
                                    ProgressView()
                                } else {
                                    Image(systemName: "photo.stack.fill")
                                        .foregroundStyle(.cyan)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Экспорт исходных фото для ПК (.ZIP)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                    Text("Для RealityCapture / Meshroom (\(scan.rawImagesCount) кадров + глубина)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.down.doc.fill")
                                    .foregroundStyle(.cyan)
                            }
                            .padding(12)
                            .background(Color.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .disabled(busyFormat != nil)
                    }
                }
                .padding(16)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                Text("Все файлы также доступны напрямую в приложении «Файлы» → На iPhone → DualScan3D → Scans.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 12)
            }
            .padding()
        }
        .navigationTitle(scan.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    renameText = scan.name
                    showRenameAlert = true
                } label: {
                    Image(systemName: "pencil")
                }

                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func statPill(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private func formatCount(_ count: Int) -> String {
        if count <= 0 { return "—" }
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        nf.groupingSeparator = " "
        return nf.string(from: NSNumber(value: count)) ?? "\(count)"
    }

    private func openQuickLook(for scan: ScanItem) {
        if let usdz = scansManager.primaryPreviewURL(for: scan) {
            quickLookURL = usdz
            return
        }
        busyFormat = "USDZ_PREVIEW"
        Task {
            defer { busyFormat = nil }
            do {
                let url = try await scansManager.ensureExportFile(for: scan, format: .usdz, scale: .meters)
                quickLookURL = url
            } catch {
                exportError = error.localizedDescription
            }
        }
    }

    private func exportAndShare(scan: ScanItem, format: ExportFormat) {
        busyFormat = format.rawValue
        Task {
            defer { busyFormat = nil }
            do {
                let url = try await scansManager.ensureExportFile(for: scan, format: format, scale: exportScale)
                shareURL = url
                showShareSheet = true
            } catch {
                exportError = error.localizedDescription
            }
        }
    }

    private func exportRawPhotosZip(scan: ScanItem) {
        busyFormat = "RAW_ZIP"
        Task {
            defer { busyFormat = nil }
            do {
                let zipURL = try await scansManager.createRawPhotosZip(for: scan)
                shareURL = zipURL
                showShareSheet = true
            } catch {
                exportError = error.localizedDescription
            }
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
