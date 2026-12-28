import SwiftUI

@main
struct MWBApp: App {
    static let testing =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    private let settings: SettingsStore
    private let coordinator: AppCoordinator

    init() {
        let store = SettingsStore(testing: Self.testing)
        let coord = AppCoordinator(settings: store)
        self.settings = store
        self.coordinator = coord
        AppDelegate.coordinator = coord
    }

    var body: some Scene {
        Window("MWB Client", id: "settings") {
            SettingsWindow()
                .environment(coordinator)
                .environment(settings)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
