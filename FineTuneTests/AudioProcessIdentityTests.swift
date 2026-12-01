import XCTest
@testable import FineTune

nonisolated final class AudioProcessIdentityTests: XCTestCase {
    func testPrefersResolvedApplicationMetadata() throws {
        let metadata = try XCTUnwrap(AudioProcessMonitor.processMetadata(
            appName: "Player", appBundleID: "com.example.player", audioBundleID: "com.example.helper",
            processName: nil
        ))
        XCTAssertEqual(metadata.name, "Player")
        XCTAssertEqual(metadata.bundleID, "com.example.player")
    }

    func testFallsBackToCoreAudioWhenResolvedMetadataIsEmpty() throws {
        let metadata = try XCTUnwrap(AudioProcessMonitor.processMetadata(
            appName: "", appBundleID: "", audioBundleID: "com.example.player", processName: nil
        ))
        XCTAssertEqual(metadata.name, "player")
        XCTAssertEqual(metadata.bundleID, "com.example.player")
    }

    func testEmptyCoreAudioBundleUsesExecutableNameWithoutAValidBundleID() throws {
        let metadata = try XCTUnwrap(AudioProcessMonitor.processMetadata(
            appName: nil, appBundleID: nil, audioBundleID: "", processName: "player"
        ))
        XCTAssertEqual(metadata.name, "player")
        XCTAssertNil(metadata.bundleID)
    }

    func testAnonymousProcessesAreOmitted() {
        XCTAssertNil(AudioProcessMonitor.processMetadata(
            appName: "", appBundleID: "", audioBundleID: "", processName: nil
        ))
    }
}
