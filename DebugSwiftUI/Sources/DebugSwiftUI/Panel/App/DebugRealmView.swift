import DebugSwiftCore
import SwiftUI

struct DebugRealmProvider: Decodable {
    let name: String
    let snapshot: String
}

struct DebugRealmFile: Decodable {
    let name: String
    let path: String
    let size: Int64
}

/// The `app.realm` answer: the databases the Android host registered from Kotlin, and the Realm files
/// in the app's folders. iOS answers with files only; its registrations are read from the Swift registry.
struct DebugRealmState: Decodable {
    let providers: [DebugRealmProvider]
    let files: [DebugRealmFile]?
}

/// The Realm Browser on both platforms. Realm schemas and rows come from the host app's registrations
/// (`DebugSwift.Resources.shared.registerRealm(named:snapshot:)`, or `DebugSwiftRealmRegistry` from Kotlin).
/// Realm files in the app's folders are listed even when nothing is registered, but not opened.
struct DebugRealmView: View {
    @State var providers: [DebugRealmProvider] = []
    @State var files: [DebugRealmFile] = []
    @State var failure = ""

    var body: some View {
        List {
            if !failure.isEmpty {
                Text(verbatim: failure).foregroundColor(Color.red)
            }
            if providers.isEmpty && failure.isEmpty {
                Section {
                    Text(verbatim: "No Realm database is registered.")
                        .foregroundColor(Color.secondary)
                    Text(verbatim: "Register one with DebugSwift.Resources.shared.registerRealm(named:snapshot:), returning the schema or rows to show.")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundColor(Color.secondary)
                    #if os(Android)
                    Text(verbatim: "Kotlin hosts can also call DebugSwiftRealmRegistry.register(name) { ... }.")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundColor(Color.secondary)
                    #endif
                }
            }
            if !providers.isEmpty {
                Section("Registered databases") {
                    ForEach(0..<providers.count, id: \.self) { index in
                        NavigationLink {
                            DebugTextDetailView(title: providers[index].name, text: providers[index].snapshot)
                        } label: {
                            Text(verbatim: providers[index].name)
                        }
                    }
                }
            }
            if !files.isEmpty {
                Section("Realm files") {
                    ForEach(0..<files.count, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: files[index].name)
                            Text(verbatim: "\(debugByteCount(Int(files[index].size))) · \(files[index].path)")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundColor(Color.secondary)
                        }
                    }
                    Text(verbatim: "These files are listed, not opened. The host app must register the database to browse its contents.")
                        .font(.footnote)
                        .foregroundColor(Color.secondary)
                }
            }
            Section {
                Button("Refresh") { load() }
            }
        }
        .navigationTitle("Realm Browser")
        .onAppear { load() }
    }

    func load() {
        var loadedProviders: [DebugRealmProvider] = []
        var loadedFiles: [DebugRealmFile] = []
        switch DebugResourceClient.fetch("app.realm", as: DebugRealmState.self) {
        case let .success(value):
            loadedProviders = value.providers
            loadedFiles = value.files ?? []
            failure = ""
        case let .failure(error):
            failure = error.message
        }
        // Databases the host registered in Swift, on both platforms, after any registered from Kotlin.
        loadedProviders += RealmSnapshotRegistry.shared.entries().map { entry in
            DebugRealmProvider(name: entry.name, snapshot: entry.snapshot)
        }
        providers = loadedProviders
        files = loadedFiles
    }
}
