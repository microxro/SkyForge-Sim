import Testing
import Foundation
@testable import SFCareer

// Edge cases for crash-safe saves: oversized and garbage files must never wipe or crash a career.
@Suite struct SaveEdgeCaseTests {
    func tmpStore() -> SaveStore {
        SaveStore(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("sfsave-edge-\(UUID().uuidString)/career.json"))
    }

    @Test func oversizedMainWithoutBackupIsQuarantinedNotWiped() throws {
        let store = tmpStore()
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: SaveStore.maxFileBytes + 1).write(to: store.url)
        #expect(throws: SaveStore.SaveError.unreadable) { try store.load() }
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        #expect(FileManager.default.fileExists(atPath: store.quarantineURL.path))
    }

    @Test func freshSaveAfterQuarantineWorks() throws {
        let store = tmpStore()
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("junk".utf8).write(to: store.url)
        #expect(throws: SaveStore.SaveError.unreadable) { try store.load() }
        var s = CareerState(); s.xp = 42
        try store.save(s)
        #expect(try store.load().xp == 42)
    }
}
