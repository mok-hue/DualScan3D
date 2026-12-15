import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var scansManager: ScansManager
    @State private var selectedTab: Int = 0
    @State private var libraryPath = NavigationPath()

    var body: some View {
        TabView(selection: $selectedTab) {
            ScannerHomeView { savedScan in
                selectedTab = 1
                libraryPath = NavigationPath()
                libraryPath.append(savedScan.id)
            }
            .tabItem {
                Label("Сканер", systemImage: "viewfinder.circle.fill")
            }
            .tag(0)

            LibraryView(navigationPath: $libraryPath)
                .tabItem {
                    Label("Библиотека", systemImage: "cube.fill")
                }
                .badge(scansManager.scans.count)
                .tag(1)
        }
        .tint(.cyan)
    }
}
