import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @Binding var navigationPath: NavigationPath

    @State private var selectedFilter: ScanMode? = nil
    @State private var searchText = ""

    private var filteredScans: [ScanItem] {
        scansManager.scans.filter { item in
            let matchesMode = (selectedFilter == nil || item.mode == selectedFilter)
            let matchesSearch = searchText.trimmingCharacters(in: .whitespaces).isEmpty
                || item.name.localizedCaseInsensitiveContains(searchText)
                || item.mode.title.localizedCaseInsensitiveContains(searchText)
            return matchesMode && matchesSearch
        }
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            VStack(spacing: 0) {
                // Mode Filter Chips
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterChip(title: "Все (\(scansManager.scans.count))", isSelected: selectedFilter == nil, color: .cyan) {
                            selectedFilter = nil
                        }
                        ForEach(ScanMode.allCases) { mode in
                            let count = scansManager.scans.filter { $0.mode == mode }.count
                            filterChip(title: "\(mode.shortTitle) (\(count))", isSelected: selectedFilter == mode, color: mode.accentColor) {
                                selectedFilter = (selectedFilter == mode) ? nil : mode
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                }

                if filteredScans.isEmpty {
                    ContentUnavailableView(
                        scansManager.scans.isEmpty ? "Пока нет сканов" : "Ничего не найдено",
                        systemImage: "cube.transparent",
                        description: Text(scansManager.scans.isEmpty
                                          ? "Перейдите на вкладку «Сканер» и сделайте первую 3D-модель."
                                          : "Попробуйте сбросить фильтр или изменить запрос.")
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    List {
                        ForEach(filteredScans) { scan in
                            NavigationLink(value: scan.id) {
                                scanRow(scan)
                            }
                            .listRowBackground(Color.white.opacity(0.05))
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                scansManager.deleteScan(filteredScans[idx])
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Color(red: 0.05, green: 0.07, blue: 0.11).ignoresSafeArea())
            .navigationTitle("Библиотека")
            .searchable(text: $searchText, prompt: "Поиск сканов")
            .navigationDestination(for: UUID.self) { scanID in
                ScanDetailView(scanID: scanID)
            }
        }
    }

    private func filterChip(title: String, isSelected: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(isSelected ? color.opacity(0.22) : Color.white.opacity(0.06), in: Capsule())
                .overlay(Capsule().stroke(isSelected ? color : Color.white.opacity(0.1), lineWidth: 1))
                .foregroundStyle(isSelected ? color : .secondary)
        }
    }

    private func scanRow(_ scan: ScanItem) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(scan.mode.accentColor.opacity(0.16))
                    .frame(width: 46, height: 46)
                Image(systemName: scan.mode.systemImage)
                    .font(.title3)
                    .foregroundStyle(scan.mode.accentColor)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(scan.name)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Text(scan.mode.shortTitle)
                        .font(.caption2.bold())
                        .foregroundStyle(scan.mode.accentColor)
                    if let dim = scan.dimensions, dim.isValid {
                        Text("• \(dim.formattedMM)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if scan.triangleCount > 0 {
                        Text("• \(scan.triangleCount) полиг.")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Text(scan.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
