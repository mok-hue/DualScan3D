import Foundation
import SwiftUI

@MainActor
final class ScansManager: ObservableObject {
    @Published private(set) var scans: [ScanRecord] = []

    private let fileManager = FileManager.default
    private let metadataFileName = "metadata.json"

    var scansRootURL: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = docs.appendingPathComponent("Scans", isDirectory: true)
        if !fileManager.fileExists(atPath: root.path) {
            try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        }
        return root
    }

    init() {
        loadScans()
    }

    func createScanDirectory(prefix: String) -> (folderName: String, url: URL) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date())
        let folderName = "\(prefix)_\(stamp)"
        let dirURL = scansRootURL.appendingPathComponent(folderName, isDirectory: true)
        try? fileManager.createDirectory(at: dirURL, withIntermediateDirectories: true)
        return (folderName, dirURL)
    }

    func folderURL(for record: ScanRecord) -> URL {
        scansRootURL.appendingPathComponent(record.folderName, isDirectory: true)
    }

    func registerScan(_ record: ScanRecord) {
        let metaURL = folderURL(for: record).appendingPathComponent(metadataFileName)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(record) {
            try? data.write(to: metaURL)
        }
        loadScans()
    }

    func loadScans() {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: scansRootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            scans = []
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var loaded: [ScanRecord] = []
        for dir in contents {
            let metaURL = dir.appendingPathComponent(metadataFileName)
            if let data = try? Data(contentsOf: metaURL),
               let record = try? decoder.decode(ScanRecord.self, from: data) {
                loaded.append(record)
            }
        }
        scans = loaded.sorted { $0.createdAt > $1.createdAt }
    }

    func files(for record: ScanRecord) -> [ScanFile] {
        let dir = folderURL(for: record)
        guard let items = try? fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let allowedExts = Set(["usdz", "obj", "stl", "ply"])
        return items.compactMap { url in
            let ext = url.pathExtension.lowercased()
            guard allowedExts.contains(ext) else { return nil }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
            return ScanFile(url: url, fileExtension: ext.uppercased(), sizeBytes: size)
        }.sorted { a, b in
            let order = ["USDZ": 0, "OBJ": 1, "STL": 2, "PLY": 3]
            return (order[a.fileExtension] ?? 99) < (order[b.fileExtension] ?? 99)
        }
    }

    func primaryPreviewURL(for record: ScanRecord) -> URL? {
        let dir = folderURL(for: record)
        let primary = dir.appendingPathComponent(record.primaryFileName)
        if fileManager.fileExists(atPath: primary.path) {
            return primary
        }
        let available = files(for: record)
        if let usdz = available.first(where: { $0.fileExtension == "USDZ" }) {
            return usdz.url
        }
        return available.first?.url
    }

    func deleteScan(_ record: ScanRecord) {
        let dir = folderURL(for: record)
        try? fileManager.removeItem(at: dir)
        loadScans()
    }

    func renameScan(_ record: ScanRecord, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = record
        updated.name = trimmed
        registerScan(updated)
    }
}
