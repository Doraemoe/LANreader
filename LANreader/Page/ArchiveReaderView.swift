import ComposableArchitecture
import SwiftUI

struct ArchiveReader: View {
    @Bindable var store: StoreOf<ArchiveReaderFeature>

    var body: some View {
        let flip = store.readDirection == ReadDirection.rightLeft.rawValue
        GeometryReader { geometry in
            Group {
                if store.readDirection == ReadDirection.upDown.rawValue {
                    UIPageCollection(store: store)
                } else {
                    UIPageCollection(store: store)
                        .environment(\.layoutDirection, flip ? .rightToLeft : .leftToRight)
                }
            }
            .overlay(alignment: .bottom) {
                if !store.controlUiHidden {
                    ReaderBottomToolbar(store: store, readerSize: geometry.size)
                        .environment(\.layoutDirection, flip ? .rightToLeft : .leftToRight)
                }
            }
            .overlay {
                if store.extracting {
                    LoadingView(geometry: geometry)
                }
            }
        }
        .alert(
            $store.scope(\.$alert, action: \.alert)
        )
        .alert(
            store.chapter.editingTarget == nil
                ? "archive.reader.chapter.add"
                : "archive.reader.chapter.edit.title",
            isPresented: Binding(
                get: { store.chapter.creationTarget != nil || store.chapter.editingTarget != nil },
                set: { isPresented in
                    if !isPresented, store.chapter.creationTarget != nil || store.chapter.editingTarget != nil {
                        store.send(.chapter(.cancelMutation))
                    }
                }
            )
        ) {
            TextField(
                "archive.reader.chapter.title.placeholder",
                text: Binding(
                    get: { store.chapter.title },
                    set: { store.send(.chapter(.titleChanged($0))) }
                )
            )
            if store.chapter.editingTarget != nil {
                Button("delete", role: .destructive) {
                    store.send(.chapter(.confirmDeletion))
                }
            }
            Button("cancel", role: .cancel) {
                store.send(.chapter(.cancelMutation))
            }
            Button("save") {
                store.send(.chapter(.confirmMutation))
            }
            .disabled(store.chapter.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert(
            store.stamp.mutation.isEditing
                ? "archive.reader.stamp.edit.title"
                : "archive.reader.stamp.add.title",
            isPresented: Binding(
                get: { store.stamp.mutation.isDraftPresented },
                set: { isPresented in
                    if !isPresented, store.stamp.mutation.isDraftPresented {
                        store.send(.stamp(.cancelMutation))
                    }
                }
            )
        ) {
            TextField(
                "archive.reader.stamp.text.placeholder",
                text: Binding(
                    get: { store.stamp.mutation.text },
                    set: { store.send(.stamp(.textChanged($0))) }
                )
            )
            if store.stamp.mutation.isEditing {
                Button("delete", role: .destructive) {
                    store.send(.stamp(.confirmDeletion))
                }
            }
            Button("cancel", role: .cancel) {
                store.send(.stamp(.cancelMutation))
            }
            Button("save") {
                store.send(.stamp(.confirmMutation))
            }
            .disabled(store.stamp.mutation.trimmedText.isEmpty)
        }
        .overlay(content: {
            store.showAutoPageConfig ? AutomaticPageConfig(
                store: store.scope(\.autoPage, action: \.autoPage)
            ) : nil
        })
        .task {
            if store.pages.isEmpty {
                if store.cached {
                    store.send(.loadCached)
                } else {
                    store.send(.extractArchive)
                }
            }
            guard let currentArchive = store.allArchives[id: store.currentArchiveId] else { return }
            if currentArchive.wrappedValue.extension == "rar" || currentArchive.wrappedValue.extension == "cbr" {
                store.send(.showFileTypeWarning)
            }
        }
    }
}
