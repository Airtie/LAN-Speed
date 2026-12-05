import SwiftData
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct LANSpeedApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("LAN Speed", id: "main") {
            RootView()
                .environment(model)
                .modelContainer(model.container)
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Uninstall App…") { Uninstaller.confirmAndRun(model: model) }
            }
        }
    }
}

private enum Tab: String, CaseIterable, Identifiable {
    case test = "Speed Test", host = "Host / Pair", history = "History"
    var id: Self { self }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = Tab.test

    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding([.horizontal, .top], 16)

            switch tab {
            case .test: DashboardView()
            case .host: HostView()
            case .history: HistoryView()
            }
        }
        .frame(width: 460, height: 640)
        .task { model.network.browse() }
    }
}
