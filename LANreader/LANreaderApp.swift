// Created 20/9/20
import ComposableArchitecture
import SwiftUI
import Logging
import Puppy
import GRDBQuery
import Dependencies

@main
struct LANreaderApp: App {
    @Environment(\.scenePhase) var scenePhase
    @Dependency(\.lanraragiService) var lanraragiService

    let store: StoreOf<AppFeature>

    private let transactionObserver = TransactionObserver()

    init() {
        do {
            let staleItems = PageStorage.takeStaleItems(
                temporaryFolder: FileManager.default.temporaryDirectory,
                sessionFolder: LANraragiService.downloadPath,
                legacySessionFolder: PageStorage.legacySessionFolder
            )
            Task.detached(priority: .utility) {
                PageStorage.remove(staleItems)
            }
            if let cachePath = LANraragiService.cachePath {
                try? PageStorage.excludeFromBackup(cachePath)
            }

            let logFileURL = try LogStorage.prepareLogFileURL()
            let console = ConsoleLogger("com.jif.LANreader.console")
            let fileLogger = try LogStorage.makeFileRotationLogger(fileURL: logFileURL)

            var puppy = Puppy()
            puppy.add(console)
            puppy.add(fileLogger)

            LoggingSystem.bootstrap { [puppy] in
                var handler = PuppyLogHandler(label: $0, puppy: puppy)
                handler.logLevel = .info
                return handler
            }
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
            Logger(label: "LANreaderApp").info("App launched. version=\(version)-\(build)")
        } catch {
            fatalError("Unresolved error \(error)")
        }
        store = Store(initialState: AppFeature.State()) {
            AppFeature()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(store: self.store)
                .blur(radius: store.blurInterfaceWhenInactive && scenePhase != .active ? 200 : 0)
                .task { await transactionObserver.start() }
                .task { await lanraragiService.checkServerVersionAtStartup() }
        }
        .databaseContext(.readOnly { AppDatabase.shared.dbReader })
    }
}
