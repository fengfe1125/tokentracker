import XCTest
@testable import TokenTrackerApp

final class SessionSpeedBarsTests: XCTestCase {
    private let size = CGSize(width: 76, height: 18)

    func testMissingOrInvalidSpeedsLeaveNoBars() {
        XCTAssertTrue(SessionSpeedBarLayout.bars(samples: [], size: size).isEmpty)
        let invalid: [Double] = [.nan, .infinity, -.infinity, -1, 0]
        XCTAssertTrue(SessionSpeedBarLayout.bars(samples: invalid, size: size).isEmpty)
        XCTAssertEqual(SessionSpeedBarLayout.displayedSamples([12] + invalid + [8]), [12, 8])
    }

    func testShortHistoryUsesSameNarrowRightAlignedSlotsAsFullHistory() throws {
        let one = SessionSpeedBarLayout.bars(samples: [12], size: size)
        let full = SessionSpeedBarLayout.bars(samples: Array(repeating: 12, count: 32), size: size)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(full.count, 15)
        let latest = try XCTUnwrap(one.first)
        XCTAssertEqual(latest.frame, full.last?.frame)
        XCTAssertEqual(latest.frame.width, 3)
        XCTAssertEqual(latest.frame.maxX, 74.5)
        XCTAssertEqual(full.first?.frame.minX, size.width - latest.frame.maxX)
        XCTAssertEqual(latest.opacity, 1)
        for (older, newer) in zip(full, full.dropFirst()) {
            XCTAssertEqual(newer.frame.minX - older.frame.maxX, 2)
            XCTAssertLessThan(older.opacity, newer.opacity)
        }
    }

    func testDenseHistoryRetainsActualExtremesInOrderAndTheFinalReading() {
        let samples: [Double] = [10, 100, 1, 11, 20, 2, 80, 22] + (1...24).map(Double.init)
        let result = SessionSpeedBarLayout.displayedSamples(samples)
        XCTAssertEqual(Array(result.prefix(4)), [100, 1, 2, 80])
        XCTAssertEqual(result.last, 24)
        for count in 1...32 {
            let history = (1...count).map(Double.init)
            let values = SessionSpeedBarLayout.displayedSamples(history)
            XCTAssertEqual(values.count, min(count, 15))
            XCTAssertEqual(values, values.sorted())
            XCTAssertEqual(Set(values).count, values.count)
            XCTAssertTrue(Set(values).isSubset(of: Set(history)))
            XCTAssertEqual(values.last, history.last)
        }
    }

    func testProportionsAndExtremeValuesStayWithinTheCanvas() {
        let bars = SessionSpeedBarLayout.bars(samples: [12, 24, 6], size: size)
        XCTAssertEqual(bars.map(\.frame.height), [8, 16, 4])
        XCTAssertEqual(bars.map(\.frame.maxY), [17, 17, 17])
        let extremes: [Double] = [.leastNonzeroMagnitude, .greatestFiniteMagnitude]
        for canvas in [size, CGSize(width: 12, height: 1)] {
            let bars = SessionSpeedBarLayout.bars(samples: extremes, size: canvas)
            XCTAssertEqual(bars.count, 2)
            XCTAssertTrue(bars.allSatisfy { CGRect(origin: .zero, size: canvas).contains($0.frame) })
        }
        for canvas in [CGSize.zero, CGSize(width: -1, height: 10), CGSize(width: CGFloat.infinity, height: 10)] {
            XCTAssertTrue(SessionSpeedBarLayout.bars(samples: [1], size: canvas).isEmpty)
        }
    }
}
