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

    func testInvalidOrOversizedTimesAreVisibleInsteadOfTrapping() {
        for value in [Double.nan, .infinity, -.infinity, 1e300] {
            XCTAssertEqual(AppViewModel.formatTimestamp(value), "时间无效")
        }
        XCTAssertEqual(AppViewModel.formatTimestamp(-1), "00:00:00.000")
        XCTAssertEqual(AppViewModel.formatTimestamp(3_661.25), "01:01:01.250")
    }

    func testWaveformDensityClampsBeforeIntegerConversion() {
        for value in [Double.nan, .infinity, -.infinity, -100] {
            XCTAssertEqual(AppViewModel.waveformSampleCount(forDuration: value), 2_048)
        }
        XCTAssertEqual(AppViewModel.waveformSampleCount(forDuration: 1e300), 32_768)
        XCTAssertEqual(AppViewModel.waveformSampleCount(forDuration: 4.773061), 4_774)
    }

    @MainActor
    func testTimestampParsingRejectsNonFiniteAndUnrepresentableHours() {
        for value in ["inf:00:00", "nan:00:00", "1e300:00:00", "1e20:00:00"] {
            XCTAssertNil(AppViewModel.parseTimestamp(value))
        }
        XCTAssertEqual(AppViewModel.parseTimestamp("25:01:01.250"), 90_061.25)
    }
}
