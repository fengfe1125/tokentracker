import XCTest
@testable import TokenTrackerApp
import TokenTrackerCore

final class SessionTranscriptStateTests: XCTestCase {
    func testEmptyPathWaitsOnlyUntilDetailQueryFinishes() {
        let pending = SessionTranscriptSource(tool: "claude", sessionID: "B", filePath: "", pathResolved: false)
        let missing = SessionTranscriptSource(tool: "claude", sessionID: "B", filePath: "", pathResolved: true)
        XCTAssertNil(pending.load())
        XCTAssertEqual(missing.load()?.status, .missingSource)
    }

    func testEachSessionGetsDistinctPreviewIdentity() {
        let first = SessionTranscriptSource(tool: "claude", sessionID: "A", filePath: "/tmp/a.jsonl", pathResolved: true)
        let second = SessionTranscriptSource(tool: "claude", sessionID: "B", filePath: "/tmp/a.jsonl", pathResolved: true)
        XCTAssertNotEqual(first, second)
    }
}
