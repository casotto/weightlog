import SwiftData
import SwiftUI

@main
struct WeightLogApp: App {
    @State private var health = HealthKitBridge()
    @State private var sync: ServerSync
    private let container: ModelContainer

    init() {
        // UI tests pass -uiTestReset to start from an empty, throwaway store.
        let reset = ProcessInfo.processInfo.arguments.contains("-uiTestReset")
        if reset, let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
            Keychain.delete("server.token")
        }
        _sync = State(initialValue: ServerSync())
        do {
            container = try ModelContainer(
                for: WeightEntry.self, CheckIn.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: reset)
            )
        } catch {
            fatalError("Could not open the weight store: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            WeightLogView()
                .environment(health)
                .environment(sync)
        }
        .modelContainer(container)
    }
}
