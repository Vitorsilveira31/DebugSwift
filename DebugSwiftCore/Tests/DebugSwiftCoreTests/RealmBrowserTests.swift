import Foundation
import Testing
@testable import DebugSwiftCore

struct RealmBrowserTests {
    private func makeFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func findsRealmFilesRecursivelyWithTheirSizes() throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(count: 10).write(to: root.appendingPathComponent("default.realm"))
        try Data(count: 4).write(to: nested.appendingPathComponent("Other.REALM"))
        try Data(count: 3).write(to: root.appendingPathComponent("default.realm.lock"))
        try Data(count: 2).write(to: root.appendingPathComponent("notes.txt"))

        let files = RealmFileFinder.find(in: [root])

        #expect(files.map(\.name) == ["Other.REALM", "default.realm"])
        #expect(files.map(\.size) == [4, 10])
        // The temporary folder can sit behind a symlink (/var is /private/var on macOS).
        let expected = nested.appendingPathComponent("Other.REALM").resolvingSymlinksInPath().path
        #expect(files.first.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path } == expected)
    }

    @Test func skipsMissingFoldersAndListsARepeatedFileOnce() throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(count: 7).write(to: root.appendingPathComponent("app.realm"))
        let missing = root.appendingPathComponent("missing", isDirectory: true)

        let files = RealmFileFinder.find(in: [root, root, missing])

        #expect(files.count == 1)
        #expect(files.first?.size == 7)
    }

    @Test func registrationReplacesASnapshotAndKeepsItsPlace() {
        let registry = RealmSnapshotRegistry.shared
        registry.register(name: "realm-browser-test-a") { "first" }
        registry.register(name: "realm-browser-test-b") { "second" }
        registry.register(name: "realm-browser-test-a") { "replaced" }

        let entries = registry.entries().filter { $0.name.hasPrefix("realm-browser-test-") }

        #expect(entries.map(\.name) == ["realm-browser-test-a", "realm-browser-test-b"])
        #expect(entries.map(\.snapshot) == ["replaced", "second"])
    }
}
