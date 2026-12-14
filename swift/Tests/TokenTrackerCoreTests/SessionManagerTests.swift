import XCTest
@testable import TokenTrackerCore

final class SessionManagerTests: XCTestCase {
    func testSpeedSamplesUseLast32TimedOutputsInOrder() throws {
        let db = try UsageStore(path: ":memory:")
        for n in 1...35 {
            try db.putEvent(tool: "codex", srcKey: String(n), sessionID: "same", ts: Int64(n),
                            output: Int64(n), durationMs: 500)
        }
        try db.putEvent(tool: "codex", srcKey: "missing", sessionID: "same", ts: 36, output: 33)
        try db.putEvent(tool: "pi", srcKey: "other", sessionID: "same", ts: 37, output: 1)
        XCTAssertTrue(try db.sessions().allSatisfy { $0.speedSamples.isEmpty })
        let rows = try db.sessions(includeSpeedSamples: true)
        XCTAssertEqual(rows.first { $0.tool == "codex" }?.speedSamples, (4...35).map { Double($0 * 2) })
        XCTAssertEqual(rows.first { $0.tool == "pi" }?.speedSamples, [])
    }

    func testHandoffOnlyUsesRecentConversation() {
        var entries = (0...8).map { TranscriptEntry(id: $0, kind: .user, text: "line-\($0)") }
        entries.append(TranscriptEntry(id: 9, kind: .assistant, text: "reply"))
        for kind in [TranscriptEntry.Kind.system, .toolCall, .toolResult, .thinking] {
            entries.append(TranscriptEntry(id: entries.count, kind: kind, text: "excluded"))
        }
        let draft = Resume.handoffText(entries)
        XCTAssertTrue(draft.hasPrefix("user: line-2"))
        XCTAssertTrue(draft.hasSuffix("assistant: reply"))
        XCTAssertFalse(draft.contains("excluded"))
    }

    func testNewAgentCommandHasNoSessionOrPrompt() {
        let resume = Resume(cliResolver: { "/bin/" + $0 })
        XCTAssertEqual(resume.newAgentCommand(tool: "codex", directory: "/tmp/a b"), "cd '/tmp/a b' && /bin/codex")
        XCTAssertNil(resume.newAgentCommand(tool: "unknown", directory: ""))
        XCTAssertNil(resume.newAgentCommand(tool: "pi", directory: "relative"))
    }
}
