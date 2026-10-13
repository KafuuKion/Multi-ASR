import XCTest
@testable import MultiASRApp

@MainActor
final class AppPreferencesTests: XCTestCase {
    func testDefaultsMatchAcceptedWorkbenchBehavior() throws {
        let suiteName = "AppPreferencesTests.defaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = AppPreferences(defaults: defaults)

        XCTAssertFalse(preferences.useSystemAccentColor)
        XCTAssertTrue(preferences.clickStartsPlayback)
        XCTAssertTrue(preferences.selectionMovesPlaybackPosition)
        XCTAssertEqual(preferences.paragraphClickOffsetSeconds, -0.5)
        XCTAssertEqual(preferences.sentenceClickOffsetSeconds, -0.5)
        XCTAssertEqual(preferences.wordClickOffsetSeconds, -0.5)
        XCTAssertTrue(preferences.autoGenerateWordTimings)
        XCTAssertEqual(preferences.realtimeRecordingFormat, "wav")
        XCTAssertTrue(preferences.realtimeKeepRecordingMaster)
        XCTAssertEqual(preferences.exportFormat, "txt_timed")
        XCTAssertEqual(preferences.exportTimeline, "source")
        XCTAssertNil(preferences.exportDirectoryPath)
        XCTAssertEqual(preferences.controlTintNSColor, AppPreferences.brandAccentNSColor)
    }

    func testPreferencesPersistAcrossInstances() throws {
        let suiteName = "AppPreferencesTests.persistence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = AppPreferences(defaults: defaults)
        first.useSystemAccentColor = true
        first.clickStartsPlayback = false
        first.selectionMovesPlaybackPosition = false
        first.paragraphClickOffsetSeconds = -1.2
        first.sentenceClickOffsetSeconds = -0.8
        first.wordClickOffsetSeconds = -0.3
        first.autoGenerateWordTimings = false
        first.realtimeRecordingFormat = "flac"
        first.realtimeKeepRecordingMaster = false
        let exportDirectory = URL(fileURLWithPath: "/tmp/accepted-export", isDirectory: true)
        first.recordSuccessfulExport(
            format: "srt",
            timeline: "selection",
            parentDirectory: exportDirectory
        )

        let second = AppPreferences(defaults: defaults)
        XCTAssertTrue(second.useSystemAccentColor)
        XCTAssertFalse(second.clickStartsPlayback)
        XCTAssertFalse(second.selectionMovesPlaybackPosition)
        XCTAssertEqual(second.paragraphClickOffsetSeconds, -1.2)
        XCTAssertEqual(second.sentenceClickOffsetSeconds, -0.8)
        XCTAssertEqual(second.wordClickOffsetSeconds, -0.3)
        XCTAssertFalse(second.autoGenerateWordTimings)
        XCTAssertEqual(second.realtimeRecordingFormat, "flac")
        XCTAssertFalse(second.realtimeKeepRecordingMaster)
        XCTAssertEqual(second.exportFormat, "srt")
        XCTAssertEqual(second.exportTimeline, "selection")
        XCTAssertEqual(second.exportDirectoryPath, "/tmp/accepted-export")
        XCTAssertEqual(second.controlTintNSColor, NSColor.controlAccentColor)
    }
}
