import XCTest
@testable import V2GEvcc

/// The unit of -20's time stamps, and what this car makes of a station that stamps seconds. The same cases
/// as the C# `SeccTimeTests`; the session corpus holds the bytes.
final class SeccTimeTests: XCTestCase {

    private let seconds: UInt64      = 1_767_225_600          // 2026-01-01T00:00:00Z
    private let microseconds: UInt64 = 1_767_225_600_700_123  // a moment between two seconds

    func testEachHeaderIsStampedInMicrosecondsAndLaterThanTheOneBefore() {
        let frozen  = microseconds
        let context = SessionContext(clock: { frozen })
        let stamps: [UInt64] = [context.toCommonHeader().timeStamp, context.toDcHeader().timeStamp,
                                context.toAcHeader().timeStamp,     context.toCommonHeader().timeStamp]
        XCTAssertEqual(stamps, [frozen, frozen + 1, frozen + 2, frozen + 3])
    }

    func testAClockSetBackDoesNotPullTheStampsBack() {
        var now     = microseconds
        let context = SessionContext(clock: { now })
        _ = context.toCommonHeader()
        now -= 5_000_000
        XCTAssertEqual(context.toCommonHeader().timeStamp, microseconds + 1)
    }

    func testAStampIsReadInTheUnitItMakesSenseIn() {
        let cases: [(stamp: UInt64, expected: UInt64)] = [
            (microseconds,    microseconds),
            (seconds,         seconds * 1_000_000),
            (seconds + 3_600, (seconds + 3_600) * 1_000_000),     // seconds, an hour ahead
            (1_800_000_000,   1_800_000_000),                     // half an hour since the station started
            (0,               0),
            (UInt64.max,      UInt64.max),
        ]
        for (stamp, expected) in cases {
            XCTAssertEqual(SeccTime.microseconds(stamp, ownMicroseconds: microseconds), expected, "stamp \(stamp)")
        }
        // A car without a clock takes it as the standard has it.
        XCTAssertEqual(SeccTime.microseconds(100, ownMicroseconds: 0), 100)
    }
}
