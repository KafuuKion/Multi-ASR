import AppKit
import XCTest
@testable import MultiASRApp

final class ApplicationShortcutTests: XCTestCase {
    func testDefaultBindingsUseUniquePhysicalKeyCombinations() {
        let bindings = ApplicationShortcutAction.allCases.map { action in
            let definition = action.defaultDefinition
            return "\(definition.keyCode):\(definition.modifiers)"
        }

        XCTAssertEqual(Set(bindings).count, bindings.count)
    }

    func testRequestedWaveformAndFilePositionBindingsStayExact() {
        XCTAssertEqual(ApplicationShortcutAction.zoomOut.defaultDefinition, definition(27, "-"))
        XCTAssertEqual(ApplicationShortcutAction.zoomIn.defaultDefinition, definition(24, "="))
        XCTAssertEqual(ApplicationShortcutAction.zoomOutLarge.defaultDefinition, definition(27, "-", shift: true))
        XCTAssertEqual(ApplicationShortcutAction.zoomInLarge.defaultDefinition, definition(24, "=", shift: true))
        XCTAssertEqual(ApplicationShortcutAction.zoomToSelection.defaultDefinition, definition(29, "0"))
        XCTAssertEqual(ApplicationShortcutAction.jumpToFileStart.defaultDefinition, definition(50, "`"))

        let numberKeyCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
        let jumpActions: [ApplicationShortcutAction] = [
            .jump10, .jump20, .jump30, .jump40, .jump50,
            .jump60, .jump70, .jump80, .jump90,
        ]
        for (index, action) in jumpActions.enumerated() {
            XCTAssertEqual(action.defaultDefinition, definition(numberKeyCodes[index], String(index + 1)))
        }
    }

    @MainActor
    func testResetToDefaultRefusesPhysicalBindingConflict() throws {
        let suiteName = "ApplicationShortcutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let manager = ApplicationShortcutManager(defaults: defaults)
        let zoomOutDefault = ApplicationShortcutAction.zoomOut.defaultDefinition

        XCTAssertTrue(manager.update(.zoomOut, definition: nil))
        XCTAssertTrue(
            manager.update(
                .zoomIn,
                definition: ApplicationShortcutDefinition(
                    keyCode: zoomOutDefault.keyCode,
                    modifiers: zoomOutDefault.modifiers,
                    displayLabel: "自定义标签"
                )
            )
        )

        manager.resetToDefault(.zoomOut)

        XCTAssertNil(manager.definition(for: .zoomOut))
        XCTAssertEqual(manager.definition(for: .zoomIn)?.keyCode, zoomOutDefault.keyCode)
        XCTAssertNotNil(manager.errorMessage)
    }

    @MainActor
    func testManyShortcutRecordersRenderWithoutManualTextDrawingCrash() throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 32 * 24))
        for index in 0..<24 {
            let recorder = ShortcutRecorderNSView(
                frame: NSRect(x: 8, y: CGFloat(index * 32), width: 304, height: 28)
            )
            recorder.definition = ApplicationShortcutAction.allCases[index].defaultDefinition
            container.addSubview(recorder)
        }

        let bitmap = try XCTUnwrap(container.bitmapImageRepForCachingDisplay(in: container.bounds))
        container.cacheDisplay(in: container.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
    }

    private func definition(
        _ keyCode: UInt16,
        _ label: String,
        shift: Bool = false
    ) -> ApplicationShortcutDefinition {
        ApplicationShortcutDefinition(
            keyCode: keyCode,
            modifiers: shift ? NSEvent.ModifierFlags.shift.rawValue : 0,
            displayLabel: (shift ? "⇧" : "") + label
        )
    }
}

final class WorkbenchInputPolicyTests: XCTestCase {
    func testTimestampInputNormalizesSupportedFullWidthCharactersAndFiltersOthers() {
        XCTAssertEqual(
            AppViewModel.normalizeTimestampInput("０１：２３：４５。６７８abc９"),
            "01:23:45.678"
        )
        XCTAssertEqual(AppViewModel.normalizeTimestampInput("1::2．34"), "1::2.34")
    }

    func testWaveformSampleCountPreservesShortAudioDetailWithinSafetyCap() {
        XCTAssertEqual(AppViewModel.waveformSampleCount(forDuration: 1), 2_048)
        XCTAssertEqual(AppViewModel.waveformSampleCount(forDuration: 4.773_061), 4_774)
        XCTAssertEqual(AppViewModel.waveformSampleCount(forDuration: 60), 32_768)
        XCTAssertEqual(AppViewModel.waveformSampleCount(forDuration: 3_600), 32_768)
    }
}
