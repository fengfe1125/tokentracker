//
//  TimingFormattingTests.swift
//  TokenTrackerAppTests
//

import XCTest
@testable import TokenTrackerApp

final class TimingFormattingTests: XCTestCase {
    func testTokenSpeedFormatting() {
        XCTAssertEqual(UIFormat.tokenSpeed(nil), "—")
        XCTAssertEqual(UIFormat.tokenSpeed(0), "—")
        XCTAssertEqual(UIFormat.tokenSpeed(-12), "—")
        XCTAssertEqual(UIFormat.tokenSpeed(58.42), "58.4 tok/s")
        XCTAssertEqual(UIFormat.tokenSpeed(142.6), "143 tok/s")
    }

    func testTtftFormatting() {
        XCTAssertEqual(UIFormat.ttft(nil), "—")
        XCTAssertEqual(UIFormat.ttft(0), "—")
        XCTAssertEqual(UIFormat.ttft(420), "420ms")
        XCTAssertEqual(UIFormat.ttft(1_820), "1.82s")
        XCTAssertEqual(UIFormat.ttft(12_400), "12.4s")
        XCTAssertEqual(UIFormat.ttft(90_000), "1.5m")
    }

    func testElapsedSecondsFormatting() {
        XCTAssertEqual(UIFormat.elapsedSeconds(0), "0s")
        XCTAssertEqual(UIFormat.elapsedSeconds(14.9), "14s")
        XCTAssertEqual(UIFormat.elapsedSeconds(125), "2m 05s")
    }

    func testPerformanceSummaryAndTooltips() {
        let previous = L10n.language
        defer { L10n.setLanguage(previous) }
        L10n.setLanguage("zh-Hans")

        XCTAssertNil(UIFormat.performanceCompact(speed: nil, ttftMs: nil))
        XCTAssertEqual(UIFormat.performanceCompact(speed: 112.2, ttftMs: 1_800), "112 tok/s · 首帧 1.80s")
        XCTAssertEqual(UIFormat.performanceCompact(speed: 45.5, ttftMs: nil), "45.5 tok/s")

        XCTAssertTrue(UIFormat.speedTooltip(timedEvents: 18, totalEvents: 20).contains("18 / 20"))
        XCTAssertTrue(UIFormat.ttftTooltip(ttftEvents: 0, totalEvents: 20).contains("无首帧"))
    }
}
