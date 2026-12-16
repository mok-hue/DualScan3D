import Foundation
import SwiftUI
import ARKit
import RealityKit
import RoomPlan
import AVFoundation

enum ScanMode: String, Codable, CaseIterable, Identifiable {
    case objectCapture
    case turntable
    case trueDepth
    case lidarMesh
    case roomPlan

    var id: String { rawValue }

    var title: String {
        switch self {
        case .objectCapture: return "Объекты (Фото)"
        case .turntable: return "Поворотный столик"
        case .trueDepth: return "Фронтальная TrueDepth"
        case .lidarMesh: return "LiDAR 3D-сетка"
        case .roomPlan: return "План комнаты"
        }
    }

    var shortTitle: String {
        switch self {
        case .objectCapture: return "Объекты"
        case .turntable: return "Столик"
        case .trueDepth: return "TrueDepth"
        case .lidarMesh: return "LiDAR"
        case .roomPlan: return "Комната"
        }
    }

    var subtitle: String {
        switch self {
        case .objectCapture:
            return "Фотограмметрия 360° обходом камеры + экспорт исходников для ПК (RealityCapture / Meshroom)"
        case .turntable:
            return "Телефон на штативе, объект вращается: автоинтервал, блок фокуса/света, AI-маска фона и 3D-сборка"
        case .trueDepth:
            return "ИК-проектор Face ID: высокая точность для мелких деталей (14–45 см) + режим твёрдого тела для STL"
        case .lidarMesh:
            return "4K/HD-фототекстуры и быстрая 3D-сетка крупных объектов и помещений с фильтром дистанции"
        case .roomPlan:
            return "Автоматическое распознавание стен, дверей, окон и мебели в чистый 3D-план"
        }
    }

    var accuracyBadge: String {
        switch self {
        case .objectCapture: return "~1–2 мм (ПК: 0.3 мм)"
        case .turntable: return "~0.5–1.5 мм (ПК: 0.2 мм)"
        case .trueDepth: return "~0.5–1.5 мм"
        case .lidarMesh: return "~1–3 см (4K Фото)"
        case .roomPlan: return "План ±2 см"
        }
    }

    var systemImage: String {
        switch self {
        case .objectCapture: return "cube.transparent.fill"
        case .turntable: return "rotate.3d"
        case .trueDepth: return "faceid"
        case .lidarMesh: return "skew"
        case .roomPlan: return "square.split.bottomrightquarter"
        }
    }

    var accentColor: Color {
        switch self {
        case .objectCapture: return Color(red: 0.22, green: 0.83, blue: 0.96)
        case .turntable: return Color(red: 0.96, green: 0.38, blue: 0.62)
        case .trueDepth: return Color(red: 0.20, green: 0.86, blue: 0.60)
        case .lidarMesh: return Color(red: 0.55, green: 0.52, blue: 0.98)
        case .roomPlan: return Color(red: 0.98, green: 0.68, blue: 0.26)
        }
    }
}

struct ScanDimensions: Codable, Hashable {
    var widthMeters: Float
    var heightMeters: Float
    var depthMeters: Float

    var isValid: Bool {
        widthMeters > 0.0001 || heightMeters > 0.0001 || depthMeters > 0.0001
    }

    var formattedMM: String {
        let w = Int((widthMeters * 1000).rounded())
        let h = Int((heightMeters * 1000).rounded())
        let d = Int((depthMeters * 1000).rounded())
        return "\(w) × \(h) × \(d) мм"
    }

    var formattedCM: String {
        String(format: "%.1f × %.1f × %.1f см",
               widthMeters * 100,
               heightMeters * 100,
               depthMeters * 100)
    }
}

enum ExportUnitScale: String, CaseIterable, Identifiable {
    case millimeters
    case meters

    var id: String { rawValue }

    var multiplier: Float {
        switch self {
        case .millimeters: return 1000.0
        case .meters: return 1.0
        }
    }

    var title: String {
        switch self {
        case .millimeters: return "ММ (×1000, для печати/CAD)"
        case .meters: return "Метры (1:1)"
        }
    }

    var shortLabel: String {
        switch self {
        case .millimeters: return "mm"
        case .meters: return "m"
        }
    }
}

enum ExportFormat: String, CaseIterable, Identifiable {
    case usdz
    case stl
    case obj
    case ply

    var id: String { rawValue }

    var fileExtension: String { rawValue }

    var title: String {
        switch self {
        case .usdz: return "USDZ"
        case .stl: return "STL"
        case .obj: return "OBJ"
        case .ply: return "PLY"
        }
    }

    var subtitle: String {
        switch self {
        case .usdz: return "iOS AR / QuickLook"
        case .stl: return "Слайсеры / 3D-печать"
        case .obj: return "Blender / CAD"
        case .ply: return "Цвет + нормали / MeshLab"
        }
    }
}

struct ScanItem: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    let mode: ScanMode
    let createdAt: Date
    let folderName: String
    var usdzFileName: String?
    var objFileName: String?
    var stlFileName: String?
    var plyFileName: String?
    var rawImagesFolderName: String?
    var rawImagesCount: Int
    var vertexCount: Int
    var triangleCount: Int
    var dimensions: ScanDimensions?
    var notes: String?

    init(
        id: UUID = UUID(),
        name: String,
        mode: ScanMode,
        createdAt: Date = Date(),
        folderName: String,
        usdzFileName: String? = nil,
        objFileName: String? = nil,
        stlFileName: String? = nil,
        plyFileName: String? = nil,
        rawImagesFolderName: String? = nil,
        rawImagesCount: Int = 0,
        vertexCount: Int = 0,
        triangleCount: Int = 0,
        dimensions: ScanDimensions? = nil,
        notes: String? = nil
    ) {
        self.id = id
        self.name = name
        self.mode = mode
        self.createdAt = createdAt
        self.folderName = folderName
        self.usdzFileName = usdzFileName
        self.objFileName = objFileName
        self.stlFileName = stlFileName
        self.plyFileName = plyFileName
        self.rawImagesFolderName = rawImagesFolderName
        self.rawImagesCount = rawImagesCount
        self.vertexCount = vertexCount
        self.triangleCount = triangleCount
        self.dimensions = dimensions
        self.notes = notes
    }
}

@MainActor
struct DeviceCapabilities {
    static var supportsObjectCapture: Bool {
        ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported
    }

    static var supportsTurntable: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }

    static var supportsOnDevicePhotogrammetry: Bool {
        PhotogrammetrySession.isSupported
    }

    static var supportsTrueDepth: Bool {
        AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil
    }

    static var supportsLidarMesh: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    static var supportsRoomPlan: Bool {
        RoomCaptureSession.isSupported
    }

    static func isSupported(_ mode: ScanMode) -> Bool {
        switch mode {
        case .objectCapture: return supportsObjectCapture
        case .turntable: return supportsTurntable
        case .trueDepth: return supportsTrueDepth
        case .lidarMesh: return supportsLidarMesh
        case .roomPlan: return supportsRoomPlan
        }
    }
}
