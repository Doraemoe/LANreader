// Created 3/12/20
import ComposableArchitecture
import SwiftUI
import Logging

@Reducer public struct DatabaseSettingsFeature {
    private let logger = Logger(label: "DatabaseSettingsFeature")

    @ObservableState
    public struct State: Equatable {
        @Shared(.appStorage(SettingsKey.lastTagRefresh)) var lastTagRefresh = 0.0
        var size = ""
    }

    public enum Action: Equatable {
        case setDatabaseSize
        case clearDatabase
    }

    @Dependency(\.appDatabase) var database

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .setDatabaseSize:
                do {
                    guard let dbSize = try database.databaseSize() else {
                        state.size = String(localized: "settings.database.error")
                        return .none
                    }
                    let bcf = ByteCountFormatter()
                    bcf.allowedUnits = [.useMB]
                    state.size = bcf.string(fromByteCount: Int64(dbSize))
                } catch {
                    state.size = String(localized: "settings.database.error")
                }
                return .none
            case .clearDatabase:
                do {
                    try database.clearDatabase()
                    state.$lastTagRefresh.withLock { $0 = 0 }
                } catch {
                    logger.error("failed to clear database. \(error)")
                }
                return .run { send in
                    await send(.setDatabaseSize)
                }
            }
        }
    }

}

struct DatabaseSettings: View {

    let store: StoreOf<DatabaseSettingsFeature>

    var body: some View {
        Button(role: .destructive, action: {
            store.send(.clearDatabase)
        }, label: {
            HStack {
                Text("settings.database.clear")
                Spacer()
                Text(store.size)
                    .foregroundStyle(Color.secondary)
            }
            .padding()
        })
        .onAppear {
            store.send(.setDatabaseSize)
        }
    }
}
