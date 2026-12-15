import SwiftUI
import UIKit
import SceneKit
import ModelIO
import SceneKit.ModelIO

struct InteractiveSceneView: UIViewRepresentable {
    let modelURL: URL
    var wireframe: Bool
    var autoRotate: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> SCNView {
        let scnView = SCNView()
        scnView.backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.13, alpha: 1.0)
        scnView.allowsCameraControl = true
        scnView.autoenablesDefaultLighting = false
        scnView.antialiasingMode = .multisampling4X
        scnView.rendersContinuously = false

        loadModel(into: scnView, coordinator: context.coordinator)
        applyVisualFlags(to: scnView, coordinator: context.coordinator)
        return scnView
    }

    func updateUIView(_ scnView: SCNView, context: Context) {
        if context.coordinator.loadedURL != modelURL {
            loadModel(into: scnView, coordinator: context.coordinator)
        }
        applyVisualFlags(to: scnView, coordinator: context.coordinator)
    }

    private func loadModel(into scnView: SCNView, coordinator: Coordinator) {
        coordinator.loadedURL = modelURL

        let loadedScene: SCNScene
        if let s = try? SCNScene(url: modelURL, options: nil) {
            loadedScene = s
        } else {
            let asset = MDLAsset(url: modelURL)
            asset.loadTextures()
            loadedScene = SCNScene(mdlAsset: asset)
        }

        let scene = SCNScene()
        let contentRoot = SCNNode()
        contentRoot.name = "ModelRoot"

        for child in loadedScene.rootNode.childNodes {
            contentRoot.addChildNode(child.clone())
        }

        // Center model at origin and auto-fit camera to bounding sphere
        let (minB, maxB) = contentRoot.boundingBox
        let center = SCNVector3(
            (minB.x + maxB.x) * 0.5,
            (minB.y + maxB.y) * 0.5,
            (minB.z + maxB.z) * 0.5
        )
        let size = SCNVector3(maxB.x - minB.x, maxB.y - minB.y, maxB.z - minB.z)
        let radius = max(0.05, sqrt(size.x * size.x + size.y * size.y + size.z * size.z) * 0.5)

        let pivotContainer = SCNNode()
        pivotContainer.name = "SpinNode"
        contentRoot.position = SCNVector3(-center.x, -center.y, -center.z)
        pivotContainer.addChildNode(contentRoot)
        scene.rootNode.addChildNode(pivotContainer)
        coordinator.spinNode = pivotContainer

        // Balanced 360-degree studio lighting for textured & vertex-colored models
        let ambientNode = SCNNode()
        ambientNode.light = SCNLight()
        ambientNode.light?.type = .ambient
        ambientNode.light?.intensity = 720
        ambientNode.light?.color = UIColor(white: 0.96, alpha: 1.0)
        scene.rootNode.addChildNode(ambientNode)

        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 820
        keyLight.light?.color = UIColor.white
        keyLight.eulerAngles = SCNVector3(-Float.pi / 4, Float.pi / 4, 0)
        scene.rootNode.addChildNode(keyLight)

        let fillLight = SCNNode()
        fillLight.light = SCNLight()
        fillLight.light?.type = .directional
        fillLight.light?.intensity = 480
        fillLight.light?.color = UIColor(red: 0.85, green: 0.93, blue: 1.0, alpha: 1.0)
        fillLight.eulerAngles = SCNVector3(Float.pi / 6, -Float.pi * 0.75, 0)
        scene.rootNode.addChildNode(fillLight)

        let backRimLight = SCNNode()
        backRimLight.light = SCNLight()
        backRimLight.light?.type = .directional
        backRimLight.light?.intensity = 380
        backRimLight.light?.color = UIColor(white: 0.95, alpha: 1.0)
        backRimLight.eulerAngles = SCNVector3(-Float.pi / 6, Float.pi, 0)
        scene.rootNode.addChildNode(backRimLight)

        // Auto-fitted camera
        let cameraNode = SCNNode()
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.automaticallyAdjustsZRange = true
        cameraNode.camera?.fieldOfView = 45
        let dist = radius * 2.45
        cameraNode.position = SCNVector3(0, radius * 0.25, dist)
        cameraNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(cameraNode)

        scnView.scene = scene
        scnView.pointOfView = cameraNode
    }

    private func applyVisualFlags(to scnView: SCNView, coordinator: Coordinator) {
        if wireframe {
            scnView.debugOptions.insert(.renderAsWireframe)
        } else {
            scnView.debugOptions.remove(.renderAsWireframe)
        }

        guard let spinNode = coordinator.spinNode else { return }
        if autoRotate {
            if spinNode.action(forKey: "autoSpin") == nil {
                let rot = SCNAction.repeatForever(SCNAction.rotateBy(x: 0, y: CGFloat.pi * 2, z: 0, duration: 14))
                spinNode.runAction(rot, forKey: "autoSpin")
            }
        } else {
            spinNode.removeAction(forKey: "autoSpin")
        }
    }

    final class Coordinator {
        var loadedURL: URL?
        weak var spinNode: SCNNode?
    }
}
