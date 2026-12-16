import Foundation
import SwiftUI
import ModelIO
import simd

@MainActor
final class ScansManager: ObservableObject {
    @Published private(set) var scans: [ScanItem] = []

    private let fileManager = FileManager.default
    private let indexFileName = "scans_index_v2.json"

    var scansRootURL: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = docs.appendingPathComponent("Scans", isDirectory: true)
        if !fileManager.fileExists(atPath: root.path) {
            try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        }
        return root
    }

    private var indexURL: URL {
        scansRootURL.appendingPathComponent(indexFileName)
    }

    init() {
        loadScans()
    }

    func folderURL(for item: ScanItem) -> URL {
        scansRootURL.appendingPathComponent(item.folderName, isDirectory: true)
    }

    func fileURL(for item: ScanItem, fileName: String?) -> URL? {
        guard let fileName else { return nil }
        let url = folderURL(for: item).appendingPathComponent(fileName)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    func primaryPreviewURL(for item: ScanItem) -> URL? {
        fileURL(for: item, fileName: item.usdzFileName)
    }

    func rawImagesURL(for item: ScanItem) -> URL? {
        guard let folder = item.rawImagesFolderName else { return nil }
        let url = folderURL(for: item).appendingPathComponent(folder, isDirectory: true)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    func createScanDirectory(prefix: String) throws -> (folderName: String, url: URL) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let folderName = "\(prefix)_\(formatter.string(from: Date()))_\(UUID().uuidString.prefix(4))"
        let url = scansRootURL.appendingPathComponent(folderName, isDirectory: true)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return (folderName, url)
    }

    func saveMeshScan(
        mesh: RawMeshData,
        mode: ScanMode,
        defaultNamePrefix: String,
        baseFileName: String,
        notes: String? = nil
    ) async throws -> ScanItem {
        let (folderName, folderURL) = try createScanDirectory(prefix: baseFileName)
        let exported = try await Task.detached(priority: .userInitiated) {
            try MeshExporter.exportAllFormats(
                mesh: mesh,
                baseName: baseFileName,
                directory: folderURL,
                stlScale: 1000.0
            )
        }.value

        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH:mm"
        let item = ScanItem(
            name: "\(defaultNamePrefix) \(formatter.string(from: Date()))",
            mode: mode,
            folderName: folderName,
            usdzFileName: exported.usdzFileName,
            objFileName: exported.objFileName,
            stlFileName: exported.stlFileName,
            plyFileName: exported.plyFileName,
            vertexCount: exported.vertexCount,
            triangleCount: exported.triangleCount,
            dimensions: exported.dimensions,
            notes: notes
        )

        scans.insert(item, at: 0)
        persistScans()
        return item
    }

    func registerUSDZScan(
        folderName: String,
        usdzFileName: String,
        mode: ScanMode,
        defaultNamePrefix: String,
        rawImagesFolderName: String? = nil,
        rawImagesCount: Int = 0,
        notes: String? = nil
    ) async -> ScanItem {
        let folderURL = scansRootURL.appendingPathComponent(folderName, isDirectory: true)
        let usdzURL = folderURL.appendingPathComponent(usdzFileName)

        // Lightweight ModelIO measurement (no texture decode or full SceneKit load -> instant, never stalls!)
        let metrics = await Task.detached(priority: .userInitiated) {
            Self.fastMeasureUSDZ(at: usdzURL)
        }.value

        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH:mm"
        let item = ScanItem(
            name: "\(defaultNamePrefix) \(formatter.string(from: Date()))",
            mode: mode,
            folderName: folderName,
            usdzFileName: usdzFileName,
            rawImagesFolderName: rawImagesFolderName,
            rawImagesCount: rawImagesCount,
            vertexCount: metrics.vertices,
            triangleCount: metrics.triangles,
            dimensions: metrics.dimensions,
            notes: notes
        )

        scans.insert(item, at: 0)
        persistScans()
        return item
    }


    func registerRawPhotosOnlyScan(
        folderName: String,
        mode: ScanMode,
        defaultNamePrefix: String,
        rawImagesFolderName: String,
        rawImagesCount: Int,
        notes: String? = nil
    ) -> ScanItem {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH:mm"
        let item = ScanItem(
            name: "\(defaultNamePrefix) \(formatter.string(from: Date()))",
            mode: mode,
            folderName: folderName,
            rawImagesFolderName: rawImagesFolderName,
            rawImagesCount: rawImagesCount,
            notes: notes
        )
        scans.insert(item, at: 0)
        persistScans()
        return item
    }

    nonisolated private static func fastMeasureUSDZ(at url: URL) -> (dimensions: ScanDimensions?, vertices: Int, triangles: Int) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return (nil, 0, 0)
        }
        let asset = MDLAsset(url: url)
        let bb = asset.boundingBox
        let size = bb.maxBounds - bb.minBounds
        let dim = ScanDimensions(
            widthMeters: max(0, size.x),
            heightMeters: max(0, size.y),
            depthMeters: max(0, size.z)
        )

        var totalVerts = 0
        var totalTris = 0

        func traverse(_ obj: MDLObject) {
            if let mesh = obj as? MDLMesh {
                totalVerts += mesh.vertexCount
                if let subs = mesh.submeshes as? [MDLSubmesh] {
                    for sub in subs {
                        if sub.geometryType == .triangles {
                            totalTris += sub.indexCount / 3
                        } else if sub.geometryType == .quads {
                            totalTris += (sub.indexCount / 4) * 2
                        }
                    }
                }
            }
            for child in obj.children.objects {
                traverse(child)
            }
        }

        for i in 0..<asset.count {
            traverse(asset.object(at: i))
        }

        return (dim.isValid ? dim : nil, totalVerts, totalTris)
    }

    func ensureExportFile(for item: ScanItem, format: ExportFormat, scale: ExportUnitScale) async throws -> URL {
        let dir = folderURL(for: item)

        // 1. USDZ is always native meters (contains embedded photo texture or baked LiDAR color atlas)
        if format == .usdz {
            if let existing = fileURL(for: item, fileName: item.usdzFileName) {
                return existing
            }
            guard let sourceURL = fileURL(for: item, fileName: item.objFileName) ?? fileURL(for: item, fileName: item.stlFileName) else {
                throw MeshExporterError.modelLoadFailed
            }
            let target = dir.appendingPathComponent("model.usdz")
            try await Task.detached(priority: .userInitiated) {
                guard let mesh = MeshExporter.extractMesh(fromModelURL: sourceURL) else {
                    throw MeshExporterError.modelLoadFailed
                }
                try MeshExporter.writeUSDZ(mesh: mesh, to: target)
            }.value
            updateItem(id: item.id) { $0.usdzFileName = target.lastPathComponent }
            return target
        }

        // 2. Reuse native pre-exported files when scale matches (keeps full vertex colors & photo MTL)
        if format == .stl && scale == .millimeters, let existingSTL = fileURL(for: item, fileName: item.stlFileName) {
            return existingSTL
        }
        if format == .ply && scale == .meters, let existingPLY = fileURL(for: item, fileName: item.plyFileName) {
            return existingPLY
        }
        if format == .obj && scale == .meters, let existingOBJ = fileURL(for: item, fileName: item.objFileName) {
            return existingOBJ
        }

        let cleanBase = sanitizeFilename(item.name)
        let targetName = "\(cleanBase)_\(scale.shortLabel).\(format.fileExtension)"
        let targetURL = dir.appendingPathComponent(targetName)

        if fileManager.fileExists(atPath: targetURL.path) {
            return targetURL
        }

        // Prefer USDZ (contains embedded texture/UVs) or OBJ as source
        guard let sourceURL = fileURL(for: item, fileName: item.usdzFileName)
                ?? fileURL(for: item, fileName: item.objFileName)
                ?? fileURL(for: item, fileName: item.stlFileName) else {
            throw MeshExporterError.modelLoadFailed
        }

        let multiplier = scale.multiplier
        try await Task.detached(priority: .userInitiated) {
            guard let mesh = MeshExporter.extractMesh(fromModelURL: sourceURL) else {
                throw MeshExporterError.modelLoadFailed
            }
            switch format {
            case .stl:
                try MeshExporter.writeBinarySTL(mesh: mesh, to: targetURL, scale: multiplier)
            case .obj:
                try MeshExporter.writeOBJ(mesh: mesh, to: targetURL, scale: multiplier)
            case .ply:
                try MeshExporter.writePLY(mesh: mesh, to: targetURL, scale: multiplier)
            case .usdz:
                try MeshExporter.writeUSDZ(mesh: mesh, to: targetURL)
            }
        }.value

        return targetURL
    }

    func createRawPhotosZip(for item: ScanItem) async throws -> URL {
        guard let rawDir = rawImagesURL(for: item) else {
            throw SimpleZipper.ZipError.emptyDirectory
        }
        let zipName = "\(sanitizeFilename(item.name))_raw_photos.zip"
        let destURL = folderURL(for: item).appendingPathComponent(zipName)
        if fileManager.fileExists(atPath: destURL.path) {
            return destURL
        }
        try await Task.detached(priority: .userInitiated) {
            try SimpleZipper.zipDirectory(at: rawDir, to: destURL)
        }.value
        return destURL
    }

    func folderSizeString(for item: ScanItem) -> String {
        let dir = folderURL(for: item)
        var total: Int64 = 0
        if let enumerator = fileManager.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    total += Int64(size)
                }
            }
        }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: total)
    }

    func renameScan(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updateItem(id: id) { $0.name = trimmed }
    }

    func deleteScan(_ item: ScanItem) {
        let dir = folderURL(for: item)
        try? fileManager.removeItem(at: dir)
        scans.removeAll { $0.id == item.id }
        persistScans()
    }

    private func updateItem(id: UUID, mutate: (inout ScanItem) -> Void) {
        guard let idx = scans.firstIndex(where: { $0.id == id }) else { return }
        mutate(&scans[idx])
        persistScans()
    }

    private func sanitizeFilename(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let mapped = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if result.isEmpty { return "scan_model" }
        if let first = result.first, first.isNumber {
            return "scan_\(result)"
        }
        return result
    }

    private func loadScans() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([ScanItem].self, from: data) else {
            scans = []
            return
        }
        scans = decoded.sorted { $0.createdAt > $1.createdAt }
    }

    private func persistScans() {
        if let data = try? JSONEncoder().encode(scans) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }
}
