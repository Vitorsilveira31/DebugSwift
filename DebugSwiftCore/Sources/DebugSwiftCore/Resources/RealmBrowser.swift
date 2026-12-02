import Foundation

/// A Realm database file found in one of the app's folders.
public struct RealmFile: Equatable, Sendable {
    public let name: String
    public let path: String
    public let size: Int64

    public init(name: String, path: String, size: Int64) {
        self.name = name
        self.path = path
        self.size = size
    }
}

/// Finds Realm files, so the Realm browser lists them even when the host app registered nothing.
public enum RealmFileFinder {
    /// Every `.realm` file under the folders, searched recursively, sorted by name then path. A folder
    /// that does not exist is skipped, and a file reached through two folders is listed once.
    public static func find(in directories: [URL], fileManager: FileManager = .default) -> [RealmFile] {
        var seenPaths = Set<String>()
        var files: [RealmFile] = []
        for directory in directories {
            guard let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsPackageDescendants]
            ) else { continue }
            while let url = enumerator.nextObject() as? URL {
                guard url.pathExtension.lowercased() == "realm" else { continue }
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                let identity = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard seenPaths.insert(identity).inserted else { continue }
                files.append(RealmFile(name: url.lastPathComponent, path: url.path, size: Int64(values?.fileSize ?? 0)))
            }
        }
        return files.sorted { ($0.name, $0.path) < ($1.name, $1.path) }
    }
}

/// The Realm databases the host app registered for the Realm browser, each with the schema or rows
/// its snapshot returns now. The iOS and Android registration APIs both write here, and the shared
/// panel reads it on both platforms.
public final class RealmSnapshotRegistry: @unchecked Sendable {
    public static let shared = RealmSnapshotRegistry()

    private let lock = NSLock()
    private var providers: [(name: String, snapshot: () -> String)] = []

    private init() {}

    /// Lists a database under `name`. Registering a name again replaces its snapshot and keeps its place.
    public func register(name: String, snapshot: @escaping () -> String) {
        lock.lock()
        defer { lock.unlock() }
        if let index = providers.firstIndex(where: { $0.name == name }) {
            providers[index] = (name: name, snapshot: snapshot)
        } else {
            providers.append((name: name, snapshot: snapshot))
        }
    }

    /// Each registered database with what its snapshot reports now. The snapshots run outside the lock.
    public func entries() -> [(name: String, snapshot: String)] {
        lock.lock()
        let current = providers
        lock.unlock()
        return current.map { (name: $0.name, snapshot: $0.snapshot()) }
    }
}
