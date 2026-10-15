import Foundation
import XCTest
@testable import MultiASRApp

final class ModelSelectionPolicyTests: XCTestCase {
    func testAutomaticStaysWithVerifiedBalancedModelAtEveryPressureLevel() {
        let balanced = model()
        let high = model(id: "qwen3-asr-1.7b-fp16", roles: ["high-accuracy"])
        for pressure in [ModelMemoryPressureLevel.normal, .warning, .critical, .unknown] {
            let result = ModelSelectionPolicy.resolve(mode: .automatic, models: [high, balanced], usage: .file, pressure: pressure)
            XCTAssertEqual(result.modelID, balanced.id)
            XCTAssertEqual(result.availability, .available)
        }
    }

    func testAutomaticNeverFallsBackToUnverifiedOrHighAccuracyModel() {
        let unverified = model(validation: "unverified")
        let high = model(id: "qwen3-asr-1.7b-fp16", roles: ["high-accuracy"])
        let result = ModelSelectionPolicy.resolve(mode: .automatic, models: [unverified, high], usage: .file, pressure: .normal)
        XCTAssertNil(result.modelID)
        XCTAssertEqual(result.availability, .unavailable)
    }

    func testPresetRejectsNonASRMissingDisabledAndUnknownValidationStates() {
        let invalidCandidates = [
            model(kind: "aligner"),
            model(downloadState: "not_downloaded"),
            model(enabled: false),
            model(validation: "rejected"),
        ]
        for candidate in invalidCandidates {
            let result = ModelSelectionPolicy.resolve(mode: .balanced, models: [candidate], usage: .file, pressure: .normal)
            XCTAssertEqual(result.availability, .unavailable)
        }
    }

    func testRealtimeRequiresStreamingSupport() {
        let offline = model(streaming: false)
        let preset = ModelSelectionPolicy.resolve(mode: .automatic, models: [offline], usage: .realtime, pressure: .normal)
        let manual = ModelSelectionPolicy.resolve(mode: .manual, models: [offline], usage: .realtime, pressure: .normal, manualModelID: offline.id)
        XCTAssertEqual(preset.availability, .unavailable)
        XCTAssertEqual(manual.availability, .unavailable)
    }

    func testLowMemoryUnavailableUntilVerifiedCatalogCandidateExists() {
        let missing = ModelSelectionPolicy.resolve(mode: .lowMemory, models: [model()], usage: .file, pressure: .normal)
        XCTAssertNil(missing.modelID)
        XCTAssertEqual(missing.availability, .unavailable)
        XCTAssertTrue(missing.reason?.contains("8-bit") == true)

        let future = model(id: "future-low-memory", roles: ["low-memory"])
        let available = ModelSelectionPolicy.resolve(mode: .lowMemory, models: [model(), future], usage: .file, pressure: .warning)
        XCTAssertEqual(available.modelID, future.id)
        XCTAssertTrue(available.canStart)
    }

    func testUnverifiedLowMemoryCandidateDoesNotEnablePreset() {
        let future = model(id: "future-low-memory", validation: "unverified", roles: ["low-memory"])
        let result = ModelSelectionPolicy.resolve(mode: .lowMemory, models: [future], usage: .file, pressure: .normal)
        XCTAssertEqual(result.availability, .unavailable)
    }

    func testHighAccuracyPresetRequiresValidationAndNormalPressure() {
        let high = model(id: "qwen3-asr-1.7b-fp16", roles: ["high-accuracy"])
        let normal = ModelSelectionPolicy.resolve(mode: .highAccuracy, models: [high], usage: .file, pressure: .normal)
        XCTAssertEqual(normal.modelID, high.id)
        XCTAssertTrue(normal.canStart)
        for pressure in [ModelMemoryPressureLevel.warning, .critical] {
            let blocked = ModelSelectionPolicy.resolve(mode: .highAccuracy, models: [high], usage: .file, pressure: pressure)
            XCTAssertNil(blocked.modelID)
            XCTAssertEqual(blocked.availability, .unavailable)
        }
        let unverified = model(id: high.id, validation: "unverified", roles: ["high-accuracy"])
        XCTAssertEqual(ModelSelectionPolicy.resolve(mode: .highAccuracy, models: [unverified], usage: .file, pressure: .normal).availability, .unavailable)
    }

    func testManualUnverifiedHighAccuracyRequiresConfirmationAndCannotBypassPressure() {
        let high = model(id: "qwen3-asr-1.7b-fp16", validation: "unverified", enabled: false, roles: ["high-accuracy"])
        let manual = ModelSelectionPolicy.resolve(mode: .manual, models: [high], usage: .file, pressure: .normal, manualModelID: high.id)
        XCTAssertEqual(manual.modelID, high.id)
        XCTAssertEqual(manual.availability, .requiresConfirmation)
        XCTAssertFalse(manual.canStart)
        for pressure in [ModelMemoryPressureLevel.warning, .critical] {
            XCTAssertEqual(ModelSelectionPolicy.resolve(mode: .manual, models: [high], usage: .file, pressure: pressure, manualModelID: high.id).availability, .unavailable)
        }
    }

    func testUnknownPressureRequiresConfirmationForLargeModel() {
        let high = model(id: "qwen3-asr-1.7b-fp16", roles: ["high-accuracy"])
        let result = ModelSelectionPolicy.resolve(mode: .highAccuracy, models: [high], usage: .file, pressure: .unknown)
        XCTAssertEqual(result.modelID, high.id)
        XCTAssertTrue(result.requiresConfirmation)
    }

    func testManualCannotSelectUnknownMissingOrNonASRModel() {
        let missing = model(downloadState: "incomplete")
        let aligner = model(id: "aligner", kind: "aligner")
        for (models, id) in [([ASRModel](), "unknown"), ([missing], missing.id), ([aligner], aligner.id)] {
            XCTAssertEqual(ModelSelectionPolicy.resolve(mode: .manual, models: models, usage: .file, pressure: .normal, manualModelID: id).availability, .unavailable)
        }
    }

    @MainActor
    func testFileAndRealtimeModesPersistIndependentlyAndInvalidValueFallsBack() throws {
        let suite = "ModelSelectionPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = AppPreferences(defaults: defaults)
        XCTAssertEqual(original.fileModelSelectionMode, .automatic)
        XCTAssertEqual(original.realtimeModelSelectionMode, .automatic)
        original.fileModelSelectionMode = .manual
        original.realtimeModelSelectionMode = .lowMemory
        let reopened = AppPreferences(defaults: defaults)
        XCTAssertEqual(reopened.fileModelSelectionMode, .manual)
        XCTAssertEqual(reopened.realtimeModelSelectionMode, .lowMemory)
        defaults.set("unsupported", forKey: "preferences.fileModelSelectionMode")
        XCTAssertEqual(AppPreferences(defaults: defaults).fileModelSelectionMode, .automatic)
    }

    private func model(
        id: String = ModelSelectionPolicy.defaultBalancedModelID,
        kind: String = "asr",
        downloadState: String = "available",
        validation: String = "smoke_passed",
        enabled: Bool = true,
        streaming: Bool = true,
        roles: [String] = ["balanced"]
    ) -> ASRModel {
        ASRModel(id: id, displayName: id, kind: kind, downloadState: downloadState, validationState: validation, expectedDownloadBytes: 1, enabled: enabled, supportsStreaming: streaming, roles: roles)
    }
}
