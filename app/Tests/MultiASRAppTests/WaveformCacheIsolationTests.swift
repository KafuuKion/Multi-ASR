import Foundation
import XCTest
@testable import MultiASRApp

@MainActor
final class WaveformCacheIsolationTests: XCTestCase {
    func testDisabledDiskCacheLeavesExpiredFilesUntouched() throws {
        let root = try makeTemporaryRoot()
        let directory = root.appending(path: "disabled-cache", directoryHint: .isDirectory)
        let sentinel = try writeExpiredSentinel(in: directory)
        let preferences = try makeIsolatedAppPreferences()
        preferences.waveformDiskCacheEnabled = false
        preferences.waveformDiskCacheRetentionDays = 1

        _ = WaveformCache(preferences: preferences, cacheDirectory: directory)

        XCTAssertEqual(try Data(contentsOf: sentinel), Data("retain this fixture".utf8))
    }

    func testInjectedViewModelCacheCleansOnlyItsOwnDirectory() throws {
        let root = try makeTemporaryRoot()
        let directory = root.appending(path: "injected-cache", directoryHint: .isDirectory)
        let otherDirectory = root.appending(path: "unrelated-cache", directoryHint: .isDirectory)
        let expired = try writeExpiredSentinel(in: directory)
        let unrelated = try writeExpiredSentinel(in: otherDirectory)
        let preferences = try makeIsolatedAppPreferences()
        preferences.waveformDiskCacheEnabled = true
        preferences.waveformDiskCacheRetentionDays = 1
        let backend = BackendClient(configuration: BackendConfiguration(
            projectRoot: root,
            pythonURL: root.appending(path: "no-backend-executable"),
            pythonPath: root.path
        ))

        let viewModel = AppViewModel(
            backend: backend,
            store: try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3")),
            preferences: preferences,
            waveformCacheDirectory: directory
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("retain this fixture".utf8))
        withExtendedLifetime(viewModel) {}
    }

    private func makeTemporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-cache-isolation-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func writeExpiredSentinel(in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "expired.fixture")
        try Data("retain this fixture".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3 * 86_400)],
            ofItemAtPath: file.path
        )
        return file
    }
}
