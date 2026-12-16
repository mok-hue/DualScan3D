<div align="center">
  <img src="DualScan3D/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png" alt="DualScan3D Icon" width="128" height="128" style="border-radius: 26px;" />

  <h1>DualScan3D</h1>

  <p>
    <strong>Мощный локальный 3D-сканер для iPhone и iPad с пятью режимами съёмки, поддержкой поворотного столика, 4K/HD-текстурами и экспортом для 3D-печати и CAD.</strong>
  </p>

  <p>
    <a href="https://github.com/mok-hue/DualScan3D/actions/workflows/build-ipa.yml">
      <img src="https://github.com/mok-hue/DualScan3D/actions/workflows/build-ipa.yml/badge.svg" alt="Build IPA" />
    </a>
    <img src="https://img.shields.io/badge/iOS-17.0%2B-0A84FF?style=flat&logo=apple&logoColor=white" alt="iOS 17+" />
    <img src="https://img.shields.io/badge/Swift-5-F05138?style=flat&logo=swift&logoColor=white" alt="Swift 5" />
    <img src="https://img.shields.io/badge/Version-2.6.0-38D4F5?style=flat" alt="Version 2.6.0" />
    <img src="https://img.shields.io/badge/Cloud_Build-GitHub_Actions-2088FF?style=flat&logo=githubactions&logoColor=white" alt="GitHub Actions" />
  </p>

  <p>
    <a href="#-возможности">Возможности</a> •
    <a href="#-режимы-сканирования">Режимы</a> •
    <a href="#-форматы-экспорта">Экспорт</a> •
    <a href="#-сборка-и-установка">Установка</a> •
    <a href="#-структура-проекта">Структура</a>
  </p>
</div>

---

**DualScan3D** — полностью автономное iOS-приложение на чистом Swift (без облачных подписок, водяных знаков и сторонних движков), созданное для быстрого и точного 3D-сканирования как мелких деталей на поворотном столике или с рук под 3D-печать и реверс-инжиниринг, так и целых помещений.

Проект собирается в готовый `.ipa` прямо в облаке через **GitHub Actions + XcodeGen** — Mac для сборки не требуется.

---

## ✨ Возможности

* **5 специализированных режимов сканирования** — ручной обход (Object Capture), **Поворотный столик (телефон на штативе)**, фронтальный ИК-проектор Face ID (TrueDepth), 4K LiDAR и архитектурный RoomPlan.
* **Режим поворотного столика с AI-маской фона** — автоматическая интервальная съёмка (0.6–3.0 с) и ручной спуск, блокировка фокуса/экспозиции/ББ, отсечение неподвижного фона через Apple Vision (`VNGenerateForegroundInstanceMaskRequest`) и локальная 3D-сборка + экспорт исходных 12MP кадров в `.zip` для ПК.
* **HD и 4K-текстурирование без «мыла»** — захват в 4K (на поддерживаемых моделях), отбор резких кадров по Лапласиану, мультиматериалы с обрезкой пустых областей UV, выравнивание экспозиции на швах (Gain Compensation) и аппаратное повышение резкости `CIUnsharpMask`.
* **Встроенный 3D-вьюер и AR QuickLook** — осмотр готовой модели прямо в карточке скана (вращение, сетка полигонов `Wireframe`, студийный свет 360°) и полноценный просмотр в дополненной реальности iOS.
* **Реальные физические размеры** — автоматический расчёт габаритов `Ш × В × Г` в миллиметрах и сантиметрах, а также количества вершин и треугольников.
* **Готовность к 3D-печати и CAD** — мгновенный экспорт в **STL (×1000 в миллиметрах)**, **OBJ + MTL + текстуры**, **PLY** и **USDZ**, а также режим замкнутого твёрдого тела (+4 мм) для TrueDepth.
* **Прямой доступ через «Файлы» iOS** — все сканы, текстуры и исходники открыты в системе по пути `Файлы → На iPhone → DualScan3D → Scans`.

---

## 🎯 Режимы сканирования

| Режим | Технология | Ориентировочная точность | Для чего лучше всего подходит |
| :--- | :--- | :---: | :--- |
| **Объекты (Фото)** | `ObjectCaptureSession` + `PhotogrammetrySession` | **~1–2 мм** *(на ПК до 0.3 мм)* | Полноценные 360° модели обходом камеры вокруг предмета + экспорт исходников `.zip` |
| **Поворотный столик** | `AVFoundation` (LiDAR Depth HEIC) + Vision AI Mask + `PhotogrammetrySession` | **~0.5–1.5 мм** *(на ПК до 0.2 мм)* | Статичный телефон на штативе, деталь крутится на платформе (автоинтервал, AF/AE lock, маска фона) |
| **Фронтальная TrueDepth** | ИК-проектор Face ID (`AVFoundation Depth`) | **~0.5–1.5 мм** | Мелкие детали (14–45 см), рельефы, слепки с Full-Res фототекстурой и режимом твёрдого STL |
| **LiDAR 3D-сетка** | `ARKit Mesh` + 4K Multi-Material Baker | **~1–3 см** | Крупные объекты, мебель, комнаты в цвете (4K/HD Фото / Цвет вершин / Чистая сетка) |
| **План комнаты** | Apple `RoomPlan` | **План ±2 см** | Автоматическое распознавание стен, дверей, окон и расстановки мебели в чистый 3D-план |

> [!TIP]
> **Совет для поворотного столика:** поставьте телефон на штатив, тапните по детали для фокусировки, используйте однотонный матовый фон и мягкий свет без жёстких теней. После первого круга (36–48 кадров) нажмите паузу, поднимите камеру под углом ~45° и снимите второй круг — геометрия верха получится идеально чистой.

---

## 📦 Форматы экспорта

В карточке любого скана доступен переключатель масштаба — **ММ (×1000, для слайсеров и CAD)** или **Метры (1:1)** — и выгрузка в нужный формат:

* **`.usdz`** — нативный формат Apple со встроенными текстурами и материалами для iOS QuickLook и AR.
* **`.stl`** *(Binary)* — компактный бинарный STL, готовый для загрузки в OrcaSlicer, PrusaSlicer, Bambu Studio и CAD-системы.
* **`.obj` + `.mtl` + `.jpg/.png`** — стандарт для Blender, MeshLab и 3D-редакторов (включая мультиматериалы с обрезанными HD-текстурами).
* **`.ply`** — сетка с нормалями и попиксельным RGB-цветом вершин для CloudCompare и MeshLab.
* **`.zip` (Исходники для ПК)** — в режимах *Объекты* и *Поворотный столик* сохраняет полную серию 12MP кадров с метаданными и глубиной для высокоточной реконструкции в RealityCapture или Meshroom.

> [!NOTE]
> Чтобы открыть мультиматериальный LiDAR-скан в **Blender** со всеми текстурами, скопируйте всю папку конкретного скана целиком из приложения **Файлы → На iPhone → DualScan3D → Scans** (вместе с `.obj`, `.mtl` и файлами `*_mat_X.jpg`).

---

## 🛠 Требования

* **Устройство:** iPhone или iPad с **iOS 17.0+**
  * *LiDAR, Object Capture, RoomPlan, локальная 3D-сборка столика:* модели Pro с датчиком LiDAR (iPhone 12 Pro / 13 Pro / 14 Pro / 15 Pro / 16 Pro и новее, iPad Pro с LiDAR).
  * *Фронтальная TrueDepth:* любые iPhone / iPad с Face ID.
  * *Поворотный столик (съёмка фото для ПК):* любой iPhone / iPad с iOS 17+.
* **Для установки на устройство:** бесплатный [AltStore / AltServer](https://altstore.io/) (Windows / macOS) или Xcode.

---

## 🚀 Сборка и установка

### 1. Сборка `.ipa` в облаке (без Mac)
1. Сделайте форк репозитория или перейдите на вкладку **Actions** → **Build DualScan3D Unsigned IPA**.
2. Откройте последний успешный запуск (зелёная галочка) или запустите вручную кнопкой **Run workflow**.
3. Внизу страницы в разделе **Artifacts** скачайте архив **`DualScan3D-unsigned-ipa`** и распакуйте `DualScan3D.ipa`.

### 2. Установка на iPhone через AltServer
1. Подключите и разблокируйте iPhone по USB-кабелю, убедитесь, что запущен **AltServer**.
2. Зажмите **`Shift`** (Windows) или **`Option`** (macOS) и кликните по иконке **AltServer** в трее / строке меню.
3. Выберите **Sideload .ipa...** → ваш iPhone → распакованный файл `DualScan3D.ipa`.
4. При первом запуске подтвердите профиль в **Настройки → Основные → VPN и управление устройством** и включите **Режим разработчика** (*Настройки → Конфиденциальность и безопасность*).

> [!TIP]
> При обновлении приложения поверх старой версии сохраняется прежний Bundle ID (`com.dualscan3d.app`), поэтому переустановка **не расходует дополнительные слоты App ID** на бесплатном Apple ID.

---

## 📂 Структура проекта

<details>
<summary>Развернуть дерево файлов репозитория</summary>

```text
DualScan3D/
├── .github/workflows/
│   └── build-ipa.yml                  # Автосборка unsigned .ipa на macOS 15
├── project.yml                        # Конфигурация XcodeGen (iOS 17+, Info.plist)
└── DualScan3D/
    ├── App/
    │   └── DualScan3DApp.swift        # Точка входа SwiftUI
    ├── Models/
    │   └── ScanModels.swift           # Модели сканов, форматы, проверка датчиков
    ├── Services/
    │   ├── TurntableEngine.swift      # Съёмка на столике, AF/AE lock, Vision AI-маска фона
    │   ├── LidarColorizer.swift       # 4K-рекордер, Laplacian, Multi-Material & Gain Solver
    │   ├── TrueDepthEngine.swift      # 20-кадровое усреднение, Full-Res фото, Solid STL
    │   ├── MeshExporter.swift         # Экспорт USDZ, Binary STL, Multi-OBJ/MTL, PLY
    │   ├── ScansManager.swift         # Библиотека сканов, быстрый замер ModelIO
    │   └── SimpleZipper.swift         # Встроенный PKZIP-архиватор исходников для ПК
    ├── Views/
    │   ├── ContentView.swift          # Навигация между Сканером и Библиотекой
    │   ├── ScannerHomeView.swift      # Главный экран выбора режимов
    │   ├── ObjectCaptureScannerView.swift
    │   ├── TurntableScannerView.swift # Студийный интерфейс поворотного столика
    │   ├── TrueDepthScannerView.swift
    │   ├── LidarMeshScannerView.swift
    │   ├── RoomPlanScannerView.swift
    │   ├── LibraryView.swift          # Поиск и фильтрация сохранённых сканов
    │   ├── ScanDetailView.swift       # Карточка скана, QuickLook AR, экспорт
    │   └── InteractiveSceneView.swift # Встроенный 3D-просмотрщик SceneKit
    └── Resources/
        └── Assets.xcassets/           # Иконка приложения и акцентный цвет
```

</details>

---

<div align="center">
  <sub>Сделано на SwiftUI, ARKit, RealityKit, RoomPlan, Vision, SceneKit и CoreImage.</sub>
</div>
