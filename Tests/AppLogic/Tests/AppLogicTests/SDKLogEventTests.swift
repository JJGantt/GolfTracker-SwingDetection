import XCTest
@testable import AppLogic

/// Which client_events name a Supabase SDK log line is written under.
final class SDKLogEventTests: XCTestCase {
    func testEmptyKeychainIsSignedOutNotAFailure() {
        let name = SDKLogEvent.name(level: "error",
            message: "Failed to retrieve session: errSecItemNotFound: The item cannot be found.")
        XCTAssertEqual(name, "auth.noStoredSession")
        // The failure rule (docs/FAILURE_REPORTING.md): a name ending in
        // failed/error/crashed/broken is reported.
        let lower = name.lowercased()
        XCTAssertFalse(["failed", "error", "crashed", "broken"].contains { lower.hasSuffix($0) })
    }

    func testOtherKeychainErrorsStayErrors() {
        XCTAssertEqual(SDKLogEvent.name(level: "error",
            message: "Failed to retrieve session: errSecInteractionNotAllowed"), "sdk.error")
    }

    func testEverythingElseKeepsItsLevel() {
        XCTAssertEqual(SDKLogEvent.name(level: "error", message: "Response: Failure NSURLErrorDomain -1001"), "sdk.error")
        XCTAssertEqual(SDKLogEvent.name(level: "warning", message: "signOut called without a session"), "sdk.warning")
    }

    func testRawUploadConflictIsTheLateCopyAlreadyStored() {
        XCTAssertEqual(RawAccelUploadEvent.name(storageStatusCode: "409"), "swing.upload.raw.alreadyStored")
    }

    func testOtherRawUploadRefusalsStayFailures() {
        XCTAssertEqual(RawAccelUploadEvent.name(storageStatusCode: "403"), "swing.upload.raw.failed")
        XCTAssertEqual(RawAccelUploadEvent.name(storageStatusCode: nil), "swing.upload.raw.failed")
    }
}
