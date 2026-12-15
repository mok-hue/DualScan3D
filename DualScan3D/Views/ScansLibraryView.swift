import SwiftUI

struct ScansLibraryView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @State private var selectedFilter: ScanMode? = nil

    private var filteredScans: [ScanRecord] {
        guard let selectedFilter else { return scansManager.scans }
        return scansManager.scans.filter { $0.mode == selectedFilter }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterChip(title: "Все", mode: nil)
                        filterChip(title: "Маленькие", mode: .smallObject)
                        filterChip(title: "LiDAR Сетка", mode: .lidarMesh)
                        filterChip(title: "План комнаты", mode: .roomPlan)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                }

                if filteredScans.isEmpty {
                    ContentUnavailableView(
                        "Моделей пока нет",
                        systemImage: "cube.transparent",
                        description: Text("Перейдите на вкладку «Сканировать», чтобы создать первую 3D-модель. Все файлы также доступны в приложении «Файлы» → На iPhone → DualScan3D.")
                    )
                } else {
                    List {
                        ForEach(filteredScans) { record in
                            NavigationLink(destination: ScanDetailView(record: record)) {
                                HStack(spacing: 14) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 12)
                                            .fill(record.mode.accentColor.opacity(0.18))
                                            .frame(width: 48, height: 48)
                                        Image(systemName: record.mode.iconName)
                                            .font(.title3)
                                            .foregroundColor(record.mode.accentColor)
                                    }

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(record.name)
                                            .font(.headline)
                                            .lineLimit(1)

                                        HStack(spacing: 8) {
                                            Text(record.mode.shortBadge)
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(record.mode.accentColor.opacity(0.2), in: Capsule())
                                                .foregroundColor(record.mode.accentColor)

                                            Text(record.createdAt, style: .date)
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                scansManager.deleteScan(filteredScans[idx])
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Модели")
            .onAppear {
                scansManager.loadScans()
            }
        }
    }

    private func filterChip(title: String, mode: ScanMode?) -> some View {
        let isSelected = selectedFilter == mode
        return Button {
            selectedFilter = mode
        } label: {
            Text(title)
                .font(.caption.bold())
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(isSelected ? Color.cyan : Color(.secondarySystemBackground), in: Capsule())
                .foregroundColor(isSelected ? .black : .primary)
        }
    }
}

struct ScanDetailView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @Environment(\.dismiss) private var dismiss

    let record: ScanRecord
    @State private var previewURL: URL?
    @State private var shareURL: URL?
    @State private var isConverting = false
    @State private var statusMessage: String?
    @State private var isEditingName = false
    @State private var editedName = ""

    private var scanFiles: [ScanFile] {
        scansManager.files(for: record)
    }

    private var hasUSDZ: Bool {
        scanFiles.contains { $0.fileExtension == "USDZ" }
    }

    private var hasOBJOrSTL: Bool {
        scanFiles.contains { $0.fileExtension == "OBJ" || $0.fileExtension == "STL" }
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14)
                            .fill(record.mode.accentColor.opacity(0.2))
                            .frame(width: 56, height: 56)
                        Image(systemName: record.mode.iconName)
                            .font(.title2)
                            .foregroundColor(record.mode.accentColor)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.name)
                            .font(.title3.bold())
                        Text(record.mode.title)
                            .font(.subheadline)
                            .foregroundColor(record.mode.accentColor)
                        Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 4)

                if let notes = record.notes, !notes.isEmpty {
                    LabeledContent("Детали", value: notes)
                }
                if let faces = record.faceCount {
                    LabeledContent("Полигоны", value: faces.formatted())
                }
                if let verts = record.vertexCount {
                    LabeledContent("Вершины", value: verts.formatted())
                }
            }

            Section("Просмотр и конвертация") {
                if let url = scansManager.primaryPreviewURL(for: record) {
                    Button {
                        previewURL = url
                    } label: {
                        Label("Открыть 3D / AR просмотр", systemImage: "arkit")
                            .font(.headline)
                            .foregroundColor(.cyan)
                    }
                }

                if hasUSDZ && !hasOBJOrSTL {
                    Button {
                        convertUSDZ()
                    } label: {
                        if isConverting {
                            HStack {
                                ProgressView()
                                Text("Конвертация в OBJ / STL...")
                            }
                        } else {
                            Label("Конвертировать USDZ → OBJ / STL", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(isConverting)
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section("Файлы для экспорта") {
                ForEach(scanFiles) { file in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.url.lastPathComponent)
                                .font(.subheadline.monospaced())
                            Text("\(file.fileExtension) • \(file.formattedSize)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button {
                            shareURL = file.url
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.headline)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            Section {
                Button {
                    editedName = record.name
                    isEditingName = true
                } label: {
                    Label("Переименовать", systemImage: "pencil")
                }

                Button(role: .destructive) {
                    scansManager.deleteScan(record)
                    dismiss()
                } label: {
                    Label("Удалить скан", systemImage: "trash")
                }
            }
        }
        .navigationTitle("Детали скана")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: Binding(
            get: { previewURL != nil },
            set: { if !$0 { previewURL = nil } }
        )) {
            if let url = previewURL {
                QuickLookPreview(url: url).ignoresSafeArea()
            }
        }
        .sheet(isPresented: Binding(
            get: { shareURL != nil },
            set: { if !$0 { shareURL = nil } }
        )) {
            if let url = shareURL {
                ActivityView(activityItems: [url])
            }
        }
        .alert("Переименовать скан", isPresented: $isEditingName) {
            TextField("Название", text: $editedName)
            Button("Сохранить") {
                scansManager.renameScan(record, newName: editedName)
            }
            Button("Отмена", role: .cancel) {}
        }
    }

    private func convertUSDZ() {
        guard let usdzFile = scanFiles.first(where: { $0.fileExtension == "USDZ" }) else { return }
        isConverting = true
        statusMessage = nil

        let outDir = scansManager.folderURL(for: record)
        let baseName = usdzFile.url.deletingPathExtension().lastPathComponent

        Task.detached(priority: .userInitiated) {
            do {
                let created = try MeshExporter.convertUSDZ(
                    at: usdzFile.url,
                    outputDirectory: outDir,
                    baseName: baseName
                )
                await MainActor.run {
                    scansManager.loadScans()
                    let exts = created.map { $0.pathExtension.uppercased() }.joined(separator: ", ")
                    statusMessage = "Готово! Созданы файлы: \(exts)"
                    isConverting = false
                }
            } catch {
                await MainActor.run {
                    statusMessage = "Ошибка конвертации: \(error.localizedDescription)"
                    isConverting = false
                }
            }
        }
    }
}
