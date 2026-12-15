import Foundation
import SwiftUI
import ARKit
import RealityKit
import RoomPlan

enum ScanMode: String, Codable, CaseIterable, Identifiable {
    case smallObject
    case lidarMesh
    case roomPlan

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smallObject:
            return "Маленький объект"
        case .lidarMesh:
            return "Большой объект / Комната"
        case .roomPlan:
            return "План комнаты (RoomPlan)"
        }
    }

    var shortBadge: String {
        switch self {
        case .smallObject:
            return "Объект"
        case .lidarMesh:
            return "LiDAR Сетка"
        case .roomPlan:
            return "План комнаты"
        }
    }

    var iconName: String {
        switch self {
        case .smallObject:
            return "cube.transparent"
        case .lidarMesh:
            return "viewfinder.rectangular"
        case .roomPlan:
            return "house.and.flag"
        }
    }

    var accentColor: Color {
        switch self {
        case .smallObject:
            return .cyan
        case .lidarMesh:
            return .indigo
        case .roomPlan:
            return .mint
        }
    }
}

struct ScanFile: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let fileExtension: String
    let sizeBytes: Int64

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

struct ScanRecord: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    let mode: ScanMode
    let createdAt: Date
    let folderName: String
    var primaryFileName: String
    var vertexCount: Int?
    var faceCount: Int?
    var notes: String?
}
@MainActor
struct DeviceCapabilities {
    static var supportsLidarMesh: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    static var supportsObjectCapture: Bool {
        #if !targetEnvironment(simulator)
        return ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported
        #else
        return false
        #endif
    }

    static var supportsRoomPlan: Bool {
        #if !targetEnvironment(simulator)
        return RoomCaptureSession.isSupported
        #else
        return false
        #endif
    }
}
