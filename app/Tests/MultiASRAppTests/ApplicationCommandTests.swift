import AppKit
import XCTest
@testable import MultiASRApp

final class ApplicationCommandTests: XCTestCase {
    @MainActor
    func testCommandArrowAndInsertBindings() {
        XCTAssertEqual(
            ApplicationCommandShortcutManager.action(
                keyCode: 123,
                modifiers: .command,
                isTextInputFocused: false
            ),
            .selectPreviousItem
        )
        XCTAssertEqual(
            ApplicationCommandShortcutManager.action(
                keyCode: 124,
                modifiers: .command,
                isTextInputFocused: false
            ),
            .selectNextItem
        )
        XCTAssertEqual(
            ApplicationCommandShortcutManager.action(
                keyCode: 34,
                modifiers: .command,
                isTextInputFocused: false
            ),
            .insertItemAfter
        )
    }

    @MainActor
    func testCommandArrowIsNotClaimedWhileEditingText() {
        XCTAssertNil(
            ApplicationCommandShortcutManager.action(
                keyCode: 123,
                modifiers: .command,
                isTextInputFocused: true
            )
        )
        XCTAssertNil(
            ApplicationCommandShortcutManager.action(
                keyCode: 124,
                modifiers: .command,
                isTextInputFocused: true
            )
        )
    }
    @MainActor
    func testUndoAndRedoBindingsOnlyApplyOutsideTextInput() {
        XCTAssertEqual(
            ApplicationCommandShortcutManager.action(
                keyCode: 6,
                modifiers: .command,
                isTextInputFocused: false
            ),
            .undo
        )
        XCTAssertEqual(
            ApplicationCommandShortcutManager.action(
                keyCode: 6,
                modifiers: [.command, .shift],
                isTextInputFocused: false
            ),
            .redo
        )
        XCTAssertNil(
            ApplicationCommandShortcutManager.action(
                keyCode: 6,
                modifiers: .command,
                isTextInputFocused: true
            )
        )
        XCTAssertNil(
            ApplicationCommandShortcutManager.action(
                keyCode: 6,
                modifiers: [.command, .option],
                isTextInputFocused: false
            )
        )
    }

}
