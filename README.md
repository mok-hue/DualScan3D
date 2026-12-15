# DualScan3D (iOS 17+)

Двухрежимный 3D-сканер для iPhone Pro (LiDAR):

1. **Маленькие объекты** — `ObjectCaptureSession` + `PhotogrammetrySession` (высокодетализированная текстурированная 3D-модель `.usdz` с обработкой прямо на iPhone + конвертация в `.obj` / `.stl`).
2. **Большие объекты и комнаты** — два подрежима:
   - **3D-сетка LiDAR** (`ARWorldTrackingConfiguration` + `ARMeshAnchor`) — реальная 3D-сетка с экспортом в `.obj`, `.stl` и `.usdz`.
   - **План комнаты** (`RoomPlan`) — автоматическое распознавание стен, окон, дверей и мебели в `.usdz`.

## Сборка без macOS (GitHub Actions)

Проект автоматически генерирует `.xcodeproj` через **XcodeGen** (`project.yml`) и компилирует неподписанный `DualScan3D-unsigned.ipa` через `.github/workflows/build-ipa.yml`.
