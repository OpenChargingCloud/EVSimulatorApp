import ExiIso20Common
import V2GDispatch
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

    /// What the car stamps on its first three messages at a station whose clock says `station`.
    private func opening(station: UInt64, car: UInt64, paused: ResumableSession? = nil) throws -> [UInt64] {
        let header = ExiIso20Common.MessageHeaderType(sessionID: [UInt8](repeating: 0x22, count: 8), timeStamp: station)
        let script = ScriptedStation([
            ScriptedStation.sapOk(),
            ScriptedStation.framed(.iso20CommonMessages, CommonMessagesCodec.encode(
                SessionSetupRes(header: header, responseCode: .OK_NewSessionEstablished, eVSEID: "DE*ABC*E1"))),
            ScriptedStation.framed(.iso20CommonMessages, CommonMessagesCodec.encode(
                AuthorizationSetupRes(header: header, responseCode: .OK, authorizationServices: [.EIM],
                                      certificateInstallationService: false,
                                      eIM_ASResAuthorizationMode: EIM_ASResAuthorizationModeType()))),
        ])
        try SapHandshake.runEvccSide(script.stream, .iso15118_20, .dc)
        let evcc = Evcc20Dc(script.stream, clock: { car })
        evcc.resume(from: paused)
        // The script ends there, so the car stops waiting for the answer to its third message.
        XCTAssertThrowsError(try evcc.run())
        return try script.sessionRequestPayloads().map {
            switch try CommonMessagesCodec.decodeAny($0) {
            case let message as SessionSetupReq:       return message.header.timeStamp
            case let message as AuthorizationSetupReq: return message.header.timeStamp
            case let message as AuthorizationReq:      return message.header.timeStamp
            case let message:                          throw SessionAborted("unexpected \(message)")
            }
        }
    }

    func testTheCarStampsInTheStationsTimeAfterItsFirstMessage() throws {
        let switchedOn: UInt64 = 5_000_000                    // a station that counts from its own start
        let ahead              = microseconds + 3_600_000_000
        XCTAssertEqual(try opening(station: switchedOn, car: microseconds), [microseconds, switchedOn + 1, switchedOn + 2])
        XCTAssertEqual(try opening(station: ahead, car: microseconds),      [microseconds, ahead + 1, ahead + 2])
        // A car whose clock was never set says so with zero.
        XCTAssertEqual(try opening(station: microseconds, car: 5_000_000),  [0, microseconds + 1, microseconds + 2])
        // A resumed session knows the station's time already.
        let paused = ResumableSession(sessionId: [UInt8](repeating: 0x22, count: 8), binding: nil, energyServiceId: 2,
                                      seccOffset: Int64(switchedOn) - Int64(microseconds))
        XCTAssertEqual(try opening(station: switchedOn, car: microseconds, paused: paused).first, switchedOn)
    }

    func testTheStationsTimeRunsOnWithTheCarsClockAndNeverBack() {
        var now     = microseconds
        let context = SessionContext(clock: { now })
        _ = context.toOpeningHeader()
        context.synchronize(5_000_000, joined: false)
        now += 2_000_000
        XCTAssertEqual(context.toDcHeader().timeStamp, 7_000_000)
        now -= 60_000_000
        XCTAssertEqual(context.toDcHeader().timeStamp, 7_000_001)
    }

    func testAJoinedSessionDoesNotGoBackANewOneMay() {
        let frozen = microseconds
        let cases: [(joined: Bool, next: UInt64)] = [(true, 5_000_001), (false, 4_999_001)]
        for (joined, next) in cases {
            let context = SessionContext(clock: { frozen })
            context.seccOffset = 5_000_000 - Int64(frozen)
            XCTAssertEqual(context.toOpeningHeader().timeStamp, 5_000_000)
            context.synchronize(4_999_000, joined: joined)    // the station's clock is slower
            XCTAssertEqual(context.toCommonHeader().timeStamp, next)
        }
    }

    func testAStampThatIsNoTimeLeavesTheCarOnItsOwnClock() {
        let frozen  = microseconds
        let context = SessionContext(clock: { frozen })
        _ = context.toOpeningHeader()
        context.synchronize(UInt64.max, joined: false)
        XCTAssertEqual(context.toCommonHeader().timeStamp, frozen + 1)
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
