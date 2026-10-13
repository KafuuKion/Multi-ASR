import Foundation
import XCTest
@testable import MultiASRApp

final class BackendNumericValidationTests: XCTestCase {
    func testOversizedAndFractionalProtocolCountsAreUnavailableInsteadOfTrapping() throws {
        for value in ["1e300", "-1e300", "1.5"] {
            let message = try JSONDecoder().decode(BackendMessage.self, from: Data("{\"event\":\"file.probe.result\",\"count\":\(value)}".utf8))
            XCTAssertNil(message["count"]?.intValue)
        }
    }

    func testOrdinaryIntegerProtocolCountsRemainAvailable() throws {
        let message = try JSONDecoder().decode(BackendMessage.self, from: Data(#"{"event":"file.probe.result","audioStreamCount":2,"videoStreamCount":0}"#.utf8))
        XCTAssertEqual(message["audioStreamCount"]?.intValue, 2)
        XCTAssertEqual(message["videoStreamCount"]?.intValue, 0)
    }
}
