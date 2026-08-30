import XCTest
@testable import MultiASRApp

final class ModelManagementTests: XCTestCase {
    func testUnverifiedDisabledModelCanStillBeDownloaded() {
        let model = ASRModel(
            id: "unverified-model",
            displayName: "Unverified model",
            kind: "asr",
            downloadState: "not_downloaded",
            validationState: "unverified",
            expectedDownloadBytes: 1,
            enabled: false,
            supportsStreaming: true,
            roles: []
        )

        XCTAssertTrue(ModelManagementDownloadPolicy.canOfferDownload(model))
    }

    func testIncompleteModelOffersContinueDownload() {
        let model = ASRModel(
            id: "incomplete-model",
            displayName: "Incomplete model",
            kind: "asr",
            downloadState: "incomplete",
            validationState: "smoke_passed",
            expectedDownloadBytes: 1,
            enabled: true,
            supportsStreaming: true,
            roles: []
        )

        XCTAssertTrue(ModelManagementDownloadPolicy.canOfferDownload(model))
    }
}
