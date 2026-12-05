import XCTest
@testable import Citadel

/// 补丁⑩：PTY 输出读取背压水位（REMOTE_TEST_ISSUES-20261205 P1-01）
final class TTYInboundFlowControlTests: XCTestCase {
    func testPausesAtHighWatermarkAndResumesAtLowWatermark() {
        var marks = TTYInboundWatermarks(highWatermark: 1024 * 1024, lowWatermark: 256 * 1024)

        XCTAssertFalse(marks.received(600 * 1024))
        XCTAssertTrue(marks.received(424 * 1024), "达到高水位应暂停读取")
        XCTAssertFalse(marks.received(64 * 1024), "已暂停时不重复暂停")
        XCTAssertEqual(marks.bufferedBytes, 1088 * 1024)

        XCTAssertFalse(marks.consumed(512 * 1024), "仍高于低水位时不得恢复")
        XCTAssertTrue(marks.paused)
        XCTAssertTrue(marks.consumed(320 * 1024), "降到低水位应恢复")
        XCTAssertFalse(marks.paused)
        XCTAssertEqual(marks.bufferedBytes, 256 * 1024)
        XCTAssertFalse(marks.consumed(1), "未暂停时不重复恢复")

        XCTAssertTrue(marks.received(800 * 1024), "恢复后再次越过高水位重新暂停")
    }

    func testConsumedNeverGoesNegative() {
        var marks = TTYInboundWatermarks(highWatermark: 10, lowWatermark: 5)
        _ = marks.received(3)
        XCTAssertFalse(marks.consumed(100))
        XCTAssertEqual(marks.bufferedBytes, 0)
    }

    func testUnattachedFlowControlIsNoOp() {
        let flow = TTYInboundFlowControl()
        flow.received(10)
        flow.consumed(10)
        XCTAssertEqual(flow.windowSize, 1024 * 1024)
    }
}
