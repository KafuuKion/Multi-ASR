import Foundation
import XCTest
@testable import MultiASRApp

extension XCTestCase {
    @MainActor
    func makeIsolatedAppPreferences() throws -> AppPreferences {
        let suiteName = "MultiASRAppTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return AppPreferences(defaults: defaults)
    }
}
