import CryptoKit
import Foundation
import XCTest
import ExiIso2
import ExiIso20Common
import ExiIso20AC
import ExiIso20DC
import V2GDispatch
import V2GMetering
@testable import V2GEvcc

/// The Swift EVCC against the C# one, byte for byte — the third implementation held to the same
/// four recorded sessions.
///
/// Unlike the codecs, a state machine has no reference implementation and no vector corpus for
/// *behaviour*, so "it ran to completion" would prove nothing about what it actually said. Replaying
/// a recorded session and requiring identical requests turns the question into the one the codec
/// gates already answer: are these bytes the right bytes.
///
/// What it cannot do is catch a bug the C# EVCC has too — see `SessionTrace.cs`. C# is the
/// implementation that earned the live-interop fixes against Josev, which makes it a defensible
/// reference and not a correct one.
final class EvccTraceTests: XCTestCase {

    /// The instant the corpus was recorded. -20 puts a timestamp in **every** message header, so
    /// without pinning the clock to the recording's own value not one -20 frame would match. That is
    /// not a quirk of the test: it is why ``SessionContext`` takes a clock instead of reading one.
    private let recordedAt: () -> UInt64 = { 1_767_225_600_000_000 }

    // ── ISO 15118-2 ───────────────────────────────────────────────────────

    private func replay2(_ name: String, _ mode: PowerMode,
                         configure: (Evcc2) -> Void = { _ in }) throws -> (TraceReplay, Evcc2) {
        let replay = TraceReplay(try SessionTrace.load(name))
        let stream = V2GTPStream(replay)
        try SapHandshake.runEvccSide(stream, .iso15118_2, mode)
        let evcc = Evcc2(stream, mode)
        configure(evcc)
        try evcc.run()
        return (replay, evcc)
    }

    func testAcIso2SessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay2("iso2-ac-eim", .ac)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) recorded exchanges — it ended early, " +
            "which sends no wrong bytes and would otherwise pass")
    }

    func testDcIso2SessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay2("iso2-dc-eim", .dc)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) recorded exchanges — it ended early, " +
            "which sends no wrong bytes and would otherwise pass")
    }

    /// Recorded 2026-08-16; this target replayed neither new recording until 2026-08-17, so both of
    /// the divergences below had gone unmeasured here while Kotlin was already held to them.
    ///
    /// Every other recording charges for a fixed count of cycles; this one charges until the battery
    /// reaches its target state of charge, which is what the C# car has done since 2026-08-08. The
    /// pack settings have to match the recording exactly, because they are what the bytes are:
    /// 60 kWh from 20 % to a 22 % target is two cycles at 800 Wh each, and every `EVRESSSOC` on the
    /// way is this arithmetic rounded to a percent.
    func testDcIso2SessionWithABatteryMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay2("iso2-dc-eim-battery", .dc) { evcc in
            let pack = EvBattery(capacityKWh: 60.0, startSoCPercent: 20.0)
            pack.targetSoC     = 22.0
            pack.maxIterations = 100
            evcc.battery = pack
        }
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) recorded exchanges — the recorded car " +
            "charges to a target state of charge, this one to a cycle count")
    }

    /// Recorded 2026-08-16. Renegotiation ([V2G2-841]) was ported, but on DC it returns through
    /// CableCheck and PreCharge rather than straight back to the charge loop, and nothing had ever
    /// held this target to that return path.
    func testDcIso2RenegotiationMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay2("iso2-dc-eim-renegotiate", .dc) { $0.renegotiate = true }
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) recorded exchanges — the DC return path " +
            "through CableCheck and PreCharge is where to look")
    }

    /// The battery's own arithmetic, read back from the pack rather than from the wire.
    ///
    /// The bytes above already pin it, but only implicitly: a reader looking at the trace sees
    /// `EVRESSSOC` go 20, 21, 23 and has to reconstruct why. This states the why, and it is the
    /// assertion that would survive if the recording were ever re-taken.
    func testTheBatteryStopsBecauseItReachedItsTarget() {
        let pack = EvBattery(capacityKWh: 60.0, startSoCPercent: 20.0)
        pack.targetSoC     = 22.0
        pack.maxIterations = 100

        XCTAssertEqual(pack.energyNeededWh, 1200.0, "22 % of 60 kWh less the 20 % it starts with")
        pack.add(800.0)                                 // one minute at 48 kW, the DC loop's rate
        XCTAssertEqual(pack.stop, .running, "21.3 % has not reached 22 % yet")
        pack.add(800.0)
        XCTAssertEqual(pack.stop, .targetSoC, "22.7 % has")
        XCTAssertEqual(pack.iterations, 2)
    }

    /// The smart-charging outcome, read back from the state machine rather than off the wire. The
    /// bytes already pin it — `PowerDeliveryReq(Start)` carries both the tuple id and the profile —
    /// but a failure there says "byte 31 differs", and this says which decision went wrong.
    func testTheEvChoosesATupleAndShapesAProfileToIt() throws {
        let (_, evcc) = try replay2("iso2-ac-eim", .ac)
        let tariff = try XCTUnwrap(evcc.tariff, "ChargeParameterDiscovery finished without a verdict")
        XCTAssertGreaterThan(tariff.tuplesOffered, 0)
        XCTAssertGreaterThan(tariff.profileEntries, 0,
            "a chosen tuple with no profile entries would send an empty profile")
    }

    // ── ISO 15118-20 ──────────────────────────────────────────────────────

    private func replay20(_ name: String, _ mode: PowerMode,
                          preferDynamic: Bool = false,
                          configure: (Evcc20Base) -> Void = { _ in }) throws -> (TraceReplay, Evcc20Base) {
        let replay = TraceReplay(try SessionTrace.load(name))
        let stream = V2GTPStream(replay)
        try SapHandshake.runEvccSide(stream, .iso15118_20, mode)
        let evcc: Evcc20Base = mode == .dc
            ? Evcc20Dc(stream, clock: recordedAt)
            : Evcc20Ac(stream, clock: recordedAt)
        evcc.preferDynamicControlMode = preferDynamic
        configure(evcc)
        try evcc.run()
        return (replay, evcc)
    }

    func testAcIso20SessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay20("iso20-ac-eim", .ac)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) of the recorded exchanges")
    }

    func testDcIso20SessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay20("iso20-dc-eim", .dc)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) of the recorded exchanges")
    }

    // ── Dynamic control mode ──────────────────────────────────────────────
    //
    // Recorded 2026-08-03, the day the C# EVCC learned the mode, precisely so the ports could not
    // claim it unchecked: the mode touches the parameter set, ScheduleExchange, the EVPowerProfile
    // and the charge loop, and every one of them is in these bytes.

    func testTheDcDynamicSessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay20("iso20-dc-eim-dynamic", .dc, preferDynamic: true)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) of the recorded exchanges")
    }

    func testTheAcDynamicSessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay20("iso20-ac-eim-dynamic", .ac, preferDynamic: true)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) of the recorded exchanges")
    }

    /// The negative, without which the two tests above would also pass on a flag that is read
    /// nowhere — if Scheduled and Dynamic produced the same bytes, the Dynamic traces would prove
    /// nothing. Diverges at ServiceSelectionReq, the first message the mode reaches (the
    /// ControlMode = 2 parameter set).
    func testWithoutTheFlagTheDynamicTraceDiverges() throws {
        XCTAssertThrowsError(try replay20("iso20-dc-eim-dynamic", .dc)) { error in
            XCTAssertTrue(String(describing: error).contains("ServiceSelectionReq"),
                          String(describing: error))
        }
    }

    // ── Bidirectional services, and the service filter ────────────────────
    //
    // Recorded 2026-11-28 with the C# EVCC's PreferBidirectionalService and SupportedServiceIds,
    // for this port: until then it could select 5 or 6 and still send the charge-only types, which
    // a station refuses, and it could not send the filter at all. Each of the four BPT traces pairs
    // one message set with one control mode, so each reaches its own arm in Evcc20Ac / Evcc20Dc.

    private func assertBidirectionalReplay(_ name: String, _ mode: PowerMode, preferDynamic: Bool,
                                           service: UInt16) throws {
        let (replay, evcc) = try replay20(name, mode, preferDynamic: preferDynamic) {
            $0.preferBidirectionalService = true
        }
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) of the recorded exchanges")
        XCTAssertEqual(evcc.selectedEnergyServiceId, service, "the bidirectional service was not selected")
    }

    func testTheDcBidirectionalSessionMatchesTheRecordingByteForByte() throws {
        try assertBidirectionalReplay("iso20-dc-eim-bpt", .dc, preferDynamic: false, service: 6)
    }

    func testTheDcBidirectionalDynamicSessionMatchesTheRecordingByteForByte() throws {
        try assertBidirectionalReplay("iso20-dc-eim-bpt-dynamic", .dc, preferDynamic: true, service: 6)
    }

    func testTheAcBidirectionalSessionMatchesTheRecordingByteForByte() throws {
        try assertBidirectionalReplay("iso20-ac-eim-bpt", .ac, preferDynamic: false, service: 5)
    }

    func testTheAcBidirectionalDynamicSessionMatchesTheRecordingByteForByte() throws {
        try assertBidirectionalReplay("iso20-ac-eim-bpt-dynamic", .ac, preferDynamic: true, service: 5)
    }

    /// The negative: without the flag this car keeps the charge-only service, and the trace
    /// diverges at ServiceDetailReq, the first request that names the service it chose.
    func testWithoutTheFlagTheBidirectionalTraceDiverges() throws {
        XCTAssertThrowsError(try replay20("iso20-dc-eim-bpt", .dc)) { error in
            XCTAssertTrue(String(describing: error).contains("ServiceDetailReq"),
                          String(describing: error))
        }
    }

    func testTheFilteredDcSessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay20("iso20-dc-eim-filter", .dc) { $0.supportedServiceIds = [2, 6] }
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) of the recorded exchanges")
    }

    /// Without the filter the first ServiceDiscoveryReq already differs: the element is absent.
    func testWithoutTheFilterTheFilteredTraceDiverges() throws {
        XCTAssertThrowsError(try replay20("iso20-dc-eim-filter", .dc)) { error in
            XCTAssertTrue(String(describing: error).contains("ServiceDiscoveryReq"),
                          String(describing: error))
        }
    }

    // ── Energy that flows back ────────────────────────────────────────────
    //
    // Recorded 2026-11-28, the first sessions in which a station of ours discharges the vehicle, and
    // the meter signs both registers (V2G-METER-2). DC: the station serves a negative current, which
    // this car already counted correctly. AC: the station asks with a negative EVSETargetActivePower,
    // and this car follows from the next loop on ([V2G20-1825]).

    /// One charge-loop reading as both -20 sets carry it.
    private struct Reading20 {
        let sessionId: [UInt8]; let meterId: String; let charged: UInt64; let discharged: UInt64?
        let signature: [UInt8]?; let timestamp: Int64?
    }

    private func reading20(_ frame: [UInt8]) throws -> Reading20? {
        guard case let .decoded(_, message) = try V2GTPDispatcher.decode(frame) else { return nil }
        if let dc = message as? DC_ChargeLoopRes, let m = dc.meterInfo {
            return Reading20(sessionId: dc.header.sessionID, meterId: m.meterID, charged: m.chargedEnergyReadingWh,
                             discharged: m.bPT_DischargedEnergyReadingWh, signature: m.meterSignature,
                             timestamp: m.meterTimestamp.map { Int64($0) })
        }
        if let ac = message as? ExiIso20AC.AC_ChargeLoopRes, let m = ac.meterInfo {
            return Reading20(sessionId: ac.header.sessionID, meterId: m.meterID, charged: m.chargedEnergyReadingWh,
                             discharged: m.bPT_DischargedEnergyReadingWh, signature: m.meterSignature,
                             timestamp: m.meterTimestamp.map { Int64($0) })
        }
        return nil
    }

    /// The car's own count lands where the station's two registers do: charged minus discharged.
    private func assertDischargeReplay(_ name: String, _ mode: PowerMode, expectedWh: Double,
                                       preferDynamic: Bool = true, scheduledDischargeW: Double? = nil) throws {

        let (replay, evcc) = try replay20(name, mode, preferDynamic: preferDynamic) {
            $0.preferBidirectionalService = true
            $0.scheduledDischargePowerW   = scheduledDischargeW
        }
        XCTAssertTrue(replay.complete, "the session stopped after \(replay.replayed) of the recorded exchanges")
        XCTAssertEqual(evcc.meter.energy, expectedWh, "the car's own count, signed")

        let trace = try SessionTrace.load(name)
        let key   = try SignedFrame.publicKey(x: XCTUnwrap(trace.meterKey).x, y: XCTUnwrap(trace.meterKey).y)
        let readings = try trace.exchanges.filter { $0.response.carriesMeterSignature }
                                          .compactMap { try reading20($0.response.bytes) }
        let last = try XCTUnwrap(readings.last)

        XCTAssertEqual(Double(last.charged) - Double(try XCTUnwrap(last.discharged)), evcc.meter.energy,
                       "the car's count and the station's two registers disagree")

        for r in readings {
            XCTAssertTrue(try MeterSignature.verify(XCTUnwrap(r.signature), protocol: 20, sessionId: r.sessionId,
                                                    meterId: r.meterId, reading: r.charged, timestamp: r.timestamp,
                                                    discharged: r.discharged, publicKey: key),
                          "a reading C# recorded does not verify over both registers here")
            XCTAssertFalse(try MeterSignature.verify(XCTUnwrap(r.signature), protocol: 20, sessionId: r.sessionId,
                                                     meterId: r.meterId, reading: r.charged, timestamp: r.timestamp,
                                                     publicKey: key),
                           "a reading verifies with the discharge register stripped")
        }
    }

    func testTheDcStationDischargesTheCarAndTheMeterSignsWhatWentBack() throws {
        try assertDischargeReplay("iso20-dc-eim-bpt-discharge", .dc, expectedWh: -2_001)
    }

    func testTheAcStationAsksForEnergyBackAndTheCarFollows() throws {
        try assertDischargeReplay("iso20-ac-eim-bpt-discharge", .ac, expectedWh: 1)
    }

    // Scheduled mode, recorded 2026-11-28 with the C# EVCC's ScheduledDischargePowerW. Here the car
    // chooses: the station puts a DischargingSchedule beside the charging one ([V2G20-1319]) and the
    // car gives back inside it. Its EVPowerProfile follows that schedule with negative entries, DC asks
    // for -50 A (20 kW at 400 V), AC reports -5 kW. The same figures as the Kotlin twin.

    func testTheDcCarGivesBackInsideTheOfferedScheduleByteForByte() throws {
        try assertDischargeReplay("iso20-dc-eim-bpt-sched-discharge", .dc, expectedWh: -999,
                                  preferDynamic: false, scheduledDischargeW: 20_000)
    }

    func testTheAcCarGivesBackInsideTheOfferedScheduleByteForByte() throws {
        try assertDischargeReplay("iso20-ac-eim-bpt-sched-discharge", .ac, expectedWh: -249,
                                  preferDynamic: false, scheduledDischargeW: 5_000)
    }

    /// The negative: a car that does not choose to give back charges, and the trace diverges where the
    /// decision first shows, in the EVPowerProfile of PowerDeliveryReq.
    func testWithoutADischargeTheScheduledTraceDiverges() throws {
        for (name, mode) in [("iso20-dc-eim-bpt-sched-discharge", PowerMode.dc),
                             ("iso20-ac-eim-bpt-sched-discharge", PowerMode.ac)] {
            XCTAssertThrowsError(try replay20(name, mode) { $0.preferBidirectionalService = true }) { error in
                XCTAssertTrue(String(describing: error).contains("PowerDeliveryReq"),
                              "\(name): \(error)")
            }
        }
    }

    /// Which energy-transfer service the negotiation settled on: DC=2, AC=1 (Table 204). The wire
    /// pins it inside ServiceSelectionReq; this names it.
    func testTheNegotiationSettlesOnTheServiceForTheMode() throws {
        let (_, dc) = try replay20("iso20-dc-eim", .dc)
        let (_, ac) = try replay20("iso20-ac-eim", .ac)
        XCTAssertEqual(dc.selectedEnergyServiceId, 2)
        XCTAssertEqual(ac.selectedEnergyServiceId, 1)
    }

    /// A -20 session really does leave CommonMessages. Byte-exactness already guarantees it, but
    /// only as a consequence — this says it in the terms the bug would be described in, so a future
    /// failure reads as "it never entered the DC set" rather than "byte 3 differs".
    ///
    /// Worth knowing how narrow that distinction is on the wire: 0x8003 (AC) and 0x8004 (DC) share
    /// their high byte, so two whole grammars are seven bits apart.
    func testTheDcSessionCrossesIntoTheDcMessageSet() throws {

        let trace = try SessionTrace.load("iso20-dc-eim")
        let payloadTypes = Set(trace.exchanges.map { $0.request.payloadType })

        XCTAssertTrue(payloadTypes.contains("0x8002"), "no CommonMessages frame")
        XCTAssertTrue(payloadTypes.contains("0x8004"),
                      "no DC frame — the session never left CommonMessages")
        XCTAssertFalse(payloadTypes.contains("0x8003"),
                       "an AC frame has no business in a DC session")
    }

    // ── the harness itself ────────────────────────────────────────────────

    /// The harness fails when it should. Without this, everything above being green could equally
    /// mean the comparison never compares anything — the failure mode a corpus check is most prone
    /// to, and the one that is invisible from a passing suite.
    func testAnAlteredRequestIsRejected() throws {

        let trace  = try SessionTrace.load("iso2-ac-eim")
        let replay = TraceReplay(trace)

        // Exchange 0 is the SAP handshake; tamper with the first real session message, so this
        // proves a *session* frame is compared and not merely the opening one.
        try replay.write(trace.exchanges[0].request.bytes)

        var tampered = trace.exchanges[1].request.bytes
        tampered[tampered.count - 1] ^= 0x01

        XCTAssertThrowsError(try replay.write(tampered)) { error in
            let text = String(describing: error)
            XCTAssertTrue(text.contains("exchange 1"), text)
            XCTAssertTrue(text.contains("first difference at"), text)
        }
    }

    // ── Plug & Charge ─────────────────────────────────────────────────────

    /// Plug & Charge, -2: PaymentDetails with the contract chain, a signed AuthorizationReq, and a
    /// signed MeteringReceiptReq for every receipt the station demands — three signed requests in
    /// one session, each matching the recording once its signature is substituted and each verifying
    /// on its own.
    ///
    /// `meteringReceiptsSent` is asserted because it is the one thing a session-level check can see
    /// that a byte comparison cannot express: a station only asks for receipts under Contract, so a
    /// non-zero count is the clearest single sign that PnC really ran rather than quietly falling
    /// back to EIM.
    func testAcIso2PncSessionMatchesTheRecording() throws {

        let trace  = try SessionTrace.load("iso2-ac-pnc")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_2, .ac)
        let evcc = Evcc2(stream, .ac)
        evcc.pnc = try PncMaterial.options
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertEqual(evcc.authorizationMode, "pnc-signed",
            "the session completed but authorized via EIM — then nothing signed was compared")
        XCTAssertGreaterThan(evcc.meteringReceiptsSent, 0,
            "no metering receipt was sent, so the second signed message type never ran")
    }

    /// The same session at a station with a signing meter, recorded 2026-11-27: the `ChargingStatusRes`
    /// that asks for the receipt carries the meter's `SigMeterReading`, and the receipt this car signs
    /// echoes it. Two signers in one -2 message, the meter's bytes inside the fragment the car digests.
    /// In a replay the echoed reading is the recorded one, so the digest is too, and only the car's own
    /// signature value is substituted.
    func testTheMeteredAcIso2PncSessionMatchesTheRecording() throws {

        let trace  = try SessionTrace.load("iso2-ac-pnc-meter")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_2, .ac)
        let evcc = Evcc2(stream, .ac)
        evcc.pnc = try PncMaterial.options
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertEqual(evcc.authorizationMode, "pnc-signed")
        XCTAssertEqual(evcc.meteringReceiptsSent,
                       trace.exchanges.filter { $0.request.message == "MeteringReceiptReqType" }.count,
                       "one signed receipt for every one the recording holds")
    }

    /// **A receipt asked for without a `MeterInfo` is still sent**, over the last one the station sent —
    /// `[V2G2-408]` makes it unconditional, and EVerest 2026.10.0 asks that way. Recorded 2026-11-28 with
    /// the C# car after its fix (stack `8e6fd3e`); before this port had the fix it stopped one receipt
    /// short and went on to `PowerDeliveryReq`, so the replay diverged at exchange 11.
    func testAReceiptAskedForWithoutAMeterInfoIsSignedOverTheLastOne() throws {

        let trace  = try SessionTrace.load("iso2-ac-pnc-norecord")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_2, .ac)
        let evcc = Evcc2(stream, .ac)
        evcc.pnc = try PncMaterial.options
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertEqual(evcc.meteringReceiptsSent, 2, "one receipt over a fresh MeterInfo, one without")
        XCTAssertEqual(evcc.receiptsOverPreviousMeterInfo, 1,
                       "the second receipt was not signed over the previous MeterInfo")
    }

    /// **The same at a station with a signing meter**, the EVerest 2026.10.0 shape itself: every other
    /// `ChargingStatusRes` carries a signed reading, and the bare receipt request is the exception.
    /// Recorded 2026-11-28, after stack `1eedd64` stopped the meter filling that request. The second
    /// receipt echoes the last reading, the meter's `SigMeterReading` included, so the recorded digest
    /// holds only if this car signed exactly that reading.
    func testAMeteredStationsBareReceiptRequestIsSignedOverTheLastReading() throws {

        let trace  = try SessionTrace.load("iso2-ac-pnc-meter-norecord")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_2, .ac)
        let evcc = Evcc2(stream, .ac)
        evcc.pnc = try PncMaterial.options
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertEqual(evcc.meteringReceiptsSent, 2, "one receipt over a fresh reading, one without")
        XCTAssertEqual(evcc.receiptsOverPreviousMeterInfo, 1,
                       "the second receipt was not signed over the previous reading")
    }

    /// **The receipt C# recorded signs the reading the station showed it**, read out of the recording
    /// under this port's own decoder, digest and meter layout — the -2 twin of the -20 confirmation.
    ///
    /// Three things a replay alone would not say out loud: the `MeterInfo` in the receipt is field for
    /// field the one in the `ChargingStatusRes` before it, meter signature included; that meter signature
    /// verifies here under the receipt's own session id; and the car's digest covers it, so a reading
    /// swapped after signing leaves a digest that no longer holds.
    func testTheCarsReceiptSignsTheReadingItWasShown() throws {

        let trace    = try SessionTrace.load("iso2-ac-pnc-meter")
        let meterKey = try SignedFrame.publicKey(x: XCTUnwrap(trace.meterKey).x, y: XCTUnwrap(trace.meterKey).y)
        let receipts = trace.exchanges.filter { $0.request.message == "MeteringReceiptReqType" }

        XCTAssertFalse(receipts.isEmpty, "the recording holds no MeteringReceiptReq")

        for exchange in receipts {

            guard let shownMessage = try SignedFrame.messageOf(trace.exchanges[exchange.index - 1].response.bytes) as? V2G_Message,
                  let shown = shownMessage.body.bodyElement as? ChargingStatusResType,
                  let asked = shown.meterInfo,
                  let message = try SignedFrame.messageOf(exchange.request.bytes) as? V2G_Message,
                  let receipt = message.body.bodyElement as? MeteringReceiptReqType
            else { return XCTFail("exchange \(exchange.index) is not a receipt after a metered ChargingStatusRes") }

            XCTAssertEqual(shown.receiptRequired, true, "exchange \(exchange.index - 1) did not ask for a receipt")

            let got = receipt.meterInfo
            XCTAssertEqual(asked.meterID,         got.meterID)
            XCTAssertEqual(asked.meterReading,    got.meterReading)
            XCTAssertEqual(asked.meterStatus,     got.meterStatus)
            XCTAssertEqual(asked.tMeter,          got.tMeter)
            XCTAssertEqual(asked.sigMeterReading, got.sigMeterReading,
                "exchange \(exchange.index): the receipt does not carry the meter signature it was shown")

            XCTAssertTrue(try MeterSignature.verify(XCTUnwrap(got.sigMeterReading), protocol: 2,
                                                    sessionId: message.header.sessionID,
                                                    meterId: got.meterID,
                                                    reading: XCTUnwrap(got.meterReading),
                                                    timestamp: got.tMeter, publicKey: meterKey),
                "exchange \(exchange.index): the echoed reading does not verify under this port's layout")

            XCTAssertTrue(SignedFrame.digestHolds(message),
                "exchange \(exchange.index): the recorded digest is not over this port's receipt fragment")

            // Swap the reading the car signed, in a second decoding of the same frame: the meter's
            // signature can stay, the car's digest cannot.
            guard let swapped = try SignedFrame.messageOf(exchange.request.bytes) as? V2G_Message,
                  let swappedReceipt = swapped.body.bodyElement as? MeteringReceiptReqType
            else { return XCTFail("exchange \(exchange.index) did not decode twice") }
            swappedReceipt.meterInfo.meterReading = try XCTUnwrap(got.meterReading) + 1

            XCTAssertFalse(SignedFrame.digestHolds(swapped),
                "a receipt whose reading was changed after signing still has a digest that holds")
        }
    }

    /// Plug & Charge, -20: the signed AuthorizationReq, whose signature covers the
    /// PnC_AReqAuthorizationMode fragment rather than the request body.
    func testDcIso20PncSessionMatchesTheRecording() throws {

        let trace  = try SessionTrace.load("iso20-dc-pnc")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_20, .dc)
        let evcc = Evcc20Dc(stream, clock: recordedAt)
        evcc.pnc = try PncMaterial.options
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertEqual(evcc.authorizationMode, "pnc-signed")
    }

    /// -20 DC Plug & Charge at a station that asks for metering confirmations: after every charge-loop
    /// response with `EVSENotification = MeteringConfirmation` the car signs the reading it was shown
    /// with its contract key and sends it on the 0x8102 side stream ([V2G20-1083], [V2G20-1084]).
    ///
    /// The replay holds the request to the recorded bytes — the meter's signature included, since the
    /// car echoes it from the recorded response — and the produced signature, digest and all, to the
    /// corpus key. A port that answered on 0x8002, skipped the confirmation, or signed a different
    /// fragment diverges at the first one.
    func testTheIso20MeteringConfirmationSessionMatchesTheRecording() throws {

        let trace  = try SessionTrace.load("iso20-dc-pnc-meterconfirm")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_20, .dc)
        let evcc = Evcc20Dc(stream, clock: recordedAt)
        evcc.pnc = try PncMaterial.options
        var heard: [MeteringConfirmationSent] = []
        evcc.onMeteringConfirmation = { heard.append($0) }
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")

        let asked = trace.exchanges.filter { $0.request.message == "MeteringConfirmationReq" }.count
        XCTAssertEqual(asked, 2, "the recording should hold two confirmations")
        XCTAssertEqual(evcc.meteringConfirmations.count, asked)
        XCTAssertEqual(evcc.meteringConfirmations, heard, "every confirmation reaches the callback")
        XCTAssertEqual(evcc.meteringConfirmationsImpossible, 0)
        XCTAssertTrue(evcc.meteringConfirmations.allSatisfy { $0.responseCode == .OK && !$0.withReceipt })
    }

    /// An EIM car cannot sign, and says so rather than sending something unsigned ([V2G20-2704]).
    func testAnEimCarCountsTheConfirmationsItCouldNotGive() throws {

        let evcc = Evcc20Dc(V2GTPStream(SilentTransport()), clock: recordedAt)
        try evcc.sendMeteringConfirmation(
            ExiIso20Common.MeterInfoType(meterID: "M1", chargedEnergyReadingWh: 100), nil)

        XCTAssertEqual(evcc.meteringConfirmationsImpossible, 1)
        XCTAssertTrue(evcc.meteringConfirmations.isEmpty)
    }

    // ── contract provisioning ─────────────────────────────────────────────
    //
    // What these three add over `Contract.provisioning.vectors.json`, which already pins the verdict
    // and the unwrapped key: **where in the session the exchange sits**. That is on the wire and
    // nowhere else, and it is the half a corpus of frames cannot state. A port that ran provisioning
    // in the wrong place would satisfy every corpus case and still produce a session no station
    // follows.
    //
    // And the two protocols put it in genuinely different places. -2 discovers a value-added service,
    // selects it by id alongside the charge service, and asks after PaymentServiceSelection. -20 asks
    // straight after AuthorizationSetup — before it authorizes, before it has discovered any service
    // at all.

    /// -2 installation: the ServiceList is read, the certificate service selected by id with
    /// parameter set 1, and the signed request goes out before PaymentDetails.
    func testAcIso2CertificateInstallationMatchesTheRecording() throws {

        let trace  = try SessionTrace.load("iso2-ac-pnc-certinstall")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_2, .ac)
        let evcc = Evcc2(stream, .ac)
        evcc.certInstallRequest = try OemMaterial.iso2Install
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")

        // The session ran to the end, so the unwrap and its certificate check both passed — an
        // unwrap that produced the wrong key aborts rather than carries on. What is asserted here is
        // that the exchange happened at all, which byte-exactness alone does not say out loud.
        XCTAssertNotNil(evcc.installedContractKey, "the session completed without installing a key")
        XCTAssertEqual(evcc.installedEmaid, "DEVANC00000001")
        XCTAssertEqual(evcc.installedContractVerdict?.references, 4,
            "§7.9.2.4.2 signs four elements; a different count means a different message was judged")
        XCTAssertTrue(evcc.installedContractSignatureOk,
            "the recorded response is soundly signed, so a false here is this port's verdict failing")

        // And the car paid with it: the replay has compared the certificate in PaymentDetails and
        // verified the signatures after it with the key of the contract the recorded station issued.
        XCTAssertEqual(evcc.authorizationMode, "pnc-signed")
    }

    /// -2 renewal: the same shape with the expiring contract in place of the OEM certificate, and
    /// parameter set 2. A port that handled only the installation message stops at the response.
    func testAcIso2CertificateUpdateMatchesTheRecording() throws {

        let trace  = try SessionTrace.load("iso2-ac-pnc-certupdate")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_2, .ac)
        let evcc = Evcc2(stream, .ac)
        evcc.certInstallRequest = try OemMaterial.iso2Update
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertNotNil(evcc.installedContractKey)

        // A renewal renews a contract; it does not issue a different one. The eMAID the car sent is
        // the eMAID that came back.
        XCTAssertEqual(evcc.installedEmaid, "DEVANC00000009")
        XCTAssertTrue(evcc.installedContractSignatureOk)
        XCTAssertEqual(evcc.authorizationMode, "pnc-signed")
    }

    /// -20 installation: no service to discover, one signed element instead of four, a P-521 key —
    /// and the request placed before the first AuthorizationReq.
    func testDcIso20CertificateInstallationMatchesTheRecording() throws {

        let trace  = try SessionTrace.load("iso20-dc-eim-certinstall")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_20, .dc)
        let evcc = Evcc20Dc(stream, clock: recordedAt)
        evcc.certInstallRequest = try OemMaterial.iso20Install
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertNotNil(evcc.installedContractKey,
            "no key came out — on -20 that means AES-GCM refused the tag, not that a check was skipped")
        XCTAssertEqual(evcc.installedContractVerdict?.references, 1,
            "-20 signs the whole SignedInstallationData as one element")
        XCTAssertTrue(evcc.installedContractSignatureOk)

        // The exchange runs before authorization, so the session still authorizes by EIM afterwards:
        // installing a contract is not using one.
        XCTAssertEqual(evcc.authorizationMode, "eim")
    }

    /// The sequence, stated as a count rather than left implicit in the byte comparison.
    ///
    /// -2 asks after service selection and -20 before authorization, and both orders are things a
    /// replay checks only as a side effect of matching bytes. Naming them means a re-recording that
    /// moved the exchange fails here with a sentence rather than with a hex diff.
    func testProvisioningSitsWhereEachProtocolPutsIt() throws {

        for name in ["iso2-ac-pnc-certinstall", "iso2-ac-pnc-certupdate"] {
            let messages = try SessionTrace.load(name).exchanges.map { $0.request.message }
            let provisioning = try XCTUnwrap(messages.firstIndex { $0.hasPrefix("Certificate") }, name)
            let selection    = try XCTUnwrap(messages.firstIndex(of: "PaymentServiceSelectionReqType"), name)
            let authorization = try XCTUnwrap(messages.firstIndex(of: "AuthorizationReqType"), name)

            XCTAssertEqual(messages[selection - 1], "ServiceDetailReqType",
                "\(name): a service is asked about before it is selected ([V2G2-422])")
            XCTAssertLessThan(selection, provisioning,
                "\(name): -2 provisioning is a service that has to be selected before it is used")
            XCTAssertLessThan(provisioning, authorization, name)
            XCTAssertEqual(messages[provisioning + 1], "PaymentDetailsReqType",
                "\(name): the contract is presented right after it was installed ([V2G2-500], [V2G2-501])")
        }

        let messages = try SessionTrace.load("iso20-dc-eim-certinstall").exchanges.map { $0.request.message }
        let provisioning  = try XCTUnwrap(messages.firstIndex(of: "CertificateInstallationReq"))
        let authorization = try XCTUnwrap(messages.firstIndex(of: "AuthorizationReq"))
        let discovery     = try XCTUnwrap(messages.firstIndex(of: "ServiceDiscoveryReq"))

        XCTAssertLessThan(provisioning, authorization,
            "-20 asks for a contract before it authorizes — that is what the flag in "
          + "AuthorizationSetupRes is for")
        XCTAssertLessThan(provisioning, discovery,
            "…and before it has discovered a single service, which is the whole difference from -2")
    }

    // ── pause and resume ──────────────────────────────────────────────────
    //
    // Two protocols doing genuinely different things under one name, and the interesting half is
    // what a resumed session does NOT send — which is why these are recordings and not corpus cases.
    // An absence has no bytes to write down.

    /// -2: the pause, whose only distinguishing frame is its last request.
    func testTheIso2PauseSessionMatchesTheRecording() throws {

        let trace  = try SessionTrace.load("iso2-ac-eim-pause")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_2, .ac)
        let evcc = Evcc2(stream, .ac)
        evcc.stopMode = .Pause
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
    }

    /// -2: the connection after it. The session id in the opening header is the whole of [V2G2-740]
    /// on the wire, and `EAmount` less what the pause took is the whole of [V2G2-743].
    func testTheIso2ResumeSessionMatchesTheRecording() throws {

        let paused  = try SessionTrace.load("iso2-ac-eim-pause")
        let trace   = try SessionTrace.load("iso2-ac-eim-resume")
        let replay  = TraceReplay(trace)
        let stream  = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_2, .ac)
        let evcc = Evcc2(stream, .ac)
        // Read out of the paused recording rather than written here: what the pair has to agree on is
        // what actually went on the wire, and a constant would agree with itself.
        evcc.resumeSessionId  = try Self.sessionId(of: paused, exchange: 2)
        evcc.alreadyChargedWh = 552
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertEqual(evcc.sessionSetupCode, .OK_OldSessionJoined,
            "the station answered as though this were a first visit, so nothing was resumed")
    }

    /// -20: the pause. Its successor is the shortest complete -20 session in the corpus.
    func testTheIso20PauseSessionMatchesTheRecording() throws {

        let trace  = try SessionTrace.load("iso20-dc-eim-pause")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_20, .dc)
        let evcc = Evcc20Dc(stream, clock: recordedAt)
        evcc.stopMode           = .Pause
        evcc.seccLeafCertificate = ResumeMaterial.seccLeaf
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertNotNil(evcc.sessionBinding,
            "the paused session carries no binding, so nothing could claim it afterwards")
    }

    /// -20: the resume, and the one that matters. A rejoined session negotiates nothing — it opens at
    /// ChargeParameterDiscovery — so a port that replayed its opening sequence would charge perfectly
    /// and diverge on the second frame.
    func testTheIso20ResumeSessionMatchesTheRecording() throws {

        let paused = try SessionTrace.load("iso20-dc-eim-pause")
        let trace  = try SessionTrace.load("iso20-dc-eim-resume")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        let pausedId = try Self.sessionId(of: paused, exchange: 2)

        try SapHandshake.runEvccSide(stream, .iso15118_20, .dc)
        let evcc = Evcc20Dc(stream, clock: recordedAt)
        evcc.seccLeafCertificate = ResumeMaterial.seccLeaf
        // DC = service 2 (Table 204): carried over rather than renegotiated, which is the point.
        evcc.resume(from: ResumableSession(
            sessionId: pausedId,
            binding: SessionBinding20.compute(sessionId: pausedId,
                                              peerLeafCertificate: ResumeMaterial.seccLeaf),
            energyServiceId: 2))
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertEqual(evcc.sessionSetupCode, .OK_OldSessionJoined)
        XCTAssertFalse(evcc.resumeRefused)
        XCTAssertEqual(evcc.resumedStationVerified, true,
            "the binding was presentable on both sides, so this is the case that had to be checked")
        XCTAssertEqual(evcc.selectedEnergyServiceId, 2,
            "a resumed session does not renegotiate the service — it carries the one it had")
    }

    /// -20: the resume the station refuses, because it has no binding to check. The car drops
    /// everything the pause carried and runs the full opening sequence — which is what makes this
    /// recording eighteen exchanges where the accepted one is thirteen.
    func testTheRefusedIso20ResumeStartsOverCompletely() throws {

        let paused = try SessionTrace.load("iso20-dc-eim-pause")
        let trace  = try SessionTrace.load("iso20-dc-eim-resume-refused")
        let replay = TraceReplay(trace)
        let stream = V2GTPStream(replay)

        try SapHandshake.runEvccSide(stream, .iso15118_20, .dc)
        let evcc = Evcc20Dc(stream, clock: recordedAt)
        // Offered without a binding on either side — the shape of every plain-TCP resume.
        evcc.resume(from: ResumableSession(
            sessionId: try Self.sessionId(of: paused, exchange: 2), binding: nil, energyServiceId: 2))
        try evcc.run()

        XCTAssertTrue(replay.complete, "replayed \(replay.replayed) of \(trace.exchanges.count) exchanges")
        XCTAssertEqual(evcc.sessionSetupCode, .OK_NewSessionEstablished)
        XCTAssertTrue(evcc.resumeRefused, "the car cannot tell it was refused, and that is the only record")
        XCTAssertNil(evcc.resumedStationVerified)
    }

    /// What the pair means, stated once: a resumed session names the session it resumes, and a fresh
    /// one does not. This lives *between* two recordings, so no single replay can express it.
    func testAResumedSessionCarriesThePausedSessionsId() throws {

        for family in ["iso2-ac-eim", "iso20-dc-eim"] {

            let paused  = try SessionTrace.load("\(family)-pause")
            let resumed = try SessionTrace.load("\(family)-resume")

            // The id the paused session ran under: assigned in SessionSetupRes, and carried by every
            // request after it.
            let pausedId = try Self.sessionId(of: paused, exchange: 2)

            XCTAssertEqual(try Self.sessionId(of: resumed, exchange: 1), pausedId,
                "\(family): the resumed SessionSetupReq does not name the session it resumes")
            XCTAssertNotEqual(try Self.sessionId(of: paused, exchange: 1), pausedId,
                "\(family): the paused session opened with the id it was later given, so this corpus " +
                "cannot tell a resume from a first visit")
        }
    }

    /// The SessionID in a recorded request's header, whichever protocol it belongs to.
    private static func sessionId(of trace: SessionTrace, exchange: Int) throws -> [UInt8] {
        switch try V2GTPDispatcher.decode(trace.exchanges[exchange].request.bytes) {
        case .decoded(_, let message):
            if let m = message as? ExiIso2.V2G_Message      { return m.header.sessionID }
            if let r = message as? ExiIso20Common.V2GRequestType { return r.header.sessionID }
            throw TraceMismatch(description: "\(type(of: message)) carries no SessionID.")
        case .failed(let error):
            throw TraceMismatch(description: "\(error)")
        }
    }

    // ── the -20 service renegotiation ─────────────────────────────────────

    /// [V2G20-1477], and the first recorded -20 session in which the station changes its mind
    /// mid-charge. Byte-exactness is the whole test: a renegotiation is a *sequence*, and getting the
    /// order or the re-entry point wrong produces a session that still runs to completion.
    func testTheServiceRenegotiationSessionMatchesTheRecordingByteForByte() throws {
        let (replay, evcc) = try replay20("iso20-dc-eim-renegotiate", .dc)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) recorded exchanges — it ended early, " +
            "which sends no wrong bytes and would otherwise pass")
        XCTAssertEqual(evcc.renegotiations, 1)
    }

    /// The half of [V2G20-1477] that is easiest to get wrong in the direction that still works.
    ///
    /// A renegotiation re-enters at **ServiceDiscovery**, not at the top of the session: the service
    /// is selected again, charge parameters and the schedule are negotiated again — and authorization
    /// is **not** repeated. An implementation that restarted the whole session would also charge
    /// successfully, and would be telling the station it might be a different car. That claim is about
    /// bytes which are *absent*, so only a recorded session can hold it.
    func testARenegotiationReSelectsTheServiceButDoesNotReAuthorize() throws {

        let trace = try SessionTrace.load("iso20-dc-eim-renegotiate")
        var counts: [String: Int] = [:]
        for exchange in trace.exchanges {
            counts[exchange.request.message, default: 0] += 1
        }

        XCTAssertEqual(counts["AuthorizationSetupReq"], 1, "authorization must happen exactly once")
        XCTAssertEqual(counts["AuthorizationReq"], 1)

        XCTAssertEqual(counts["ServiceDiscoveryReq"], 2, "the service is selected again")
        XCTAssertEqual(counts["ServiceSelectionReq"], 2)
        XCTAssertEqual(counts["DC_ChargeParameterDiscoveryReq"], 2)
        XCTAssertEqual(counts["ScheduleExchangeReq"], 2)

        // Two SessionStopReq: the renegotiation's, which does not stop the session, and the real one.
        XCTAssertEqual(counts["SessionStopReq"], 2)

        // …and welding detection only at the real end, not at the renegotiation.
        XCTAssertEqual(counts["DC_WeldingDetectionReq"], 1)
    }

    // ── the signed tariff offer ───────────────────────────────────────────

    /// The Mobility Operator's public key, read out of `Tariff.signature.vectors.json`.
    ///
    /// The recorded session and that corpus are signed by the *same* key on purpose, so this is one
    /// operator identity rather than two. It is not carried in the trace itself: the trace schema has
    /// places for the PnC and meter keys because those sessions need them to be readable at all, and
    /// adding a third would give one key two homes and a way to disagree with itself.
    private static func tariffVerifyKey() throws -> P256.Signing.PublicKey {

        var dir = URL(fileURLWithPath: #filePath)
        for _ in 0..<12 {
            dir.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath:
                dir.appendingPathComponent("EVSimulatorApp.slnx").path) { break }
        }

        let url = dir.appendingPathComponent("vectors/Tariff.signature.vectors.json")
        guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let cases = json["cases"] as? [[String: Any]],
              let signed = cases.first(where: { $0["name"] as? String == "signed-msgdef" }),
              let key = signed["verifyKey"] as? [String: Any],
              let x = key["x"] as? String, let y = key["y"] as? String
        else { throw XCTSkip("tariff corpus not found at \(url.path)") }

        let hex = { (s: String) in stride(from: 0, to: s.count, by: 2).map { i -> UInt8 in
            let start = s.index(s.startIndex, offsetBy: i)
            return UInt8(s[start...s.index(start, offsetBy: 1)], radix: 16)!
        } }
        return try P256.Signing.PublicKey(x963Representation: Data([0x04] + hex(x) + hex(y)))
    }

    func testSignedTariffSessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay2("iso2-ac-eim-tariff", .ac)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) recorded exchanges — it ended early, " +
            "which sends no wrong bytes and would otherwise pass")
    }

    /// What the wire cannot show. The bytes above prove this port *read* a signed two-tuple offer the
    /// way the C# EVCC did; they say nothing about the verdict, because the EV never tells the station
    /// what it concluded. Only the fields below do, and only with the operator's key in hand.
    func testTheSignedTariffOfferVerifiesAndTheCheaperTupleWins() throws {

        let key = try Self.tariffVerifyKey()
        let (_, evcc) = try replay2("iso2-ac-eim-tariff", .ac) { $0.tariffVerifyKey = key }
        let tariff = try XCTUnwrap(evcc.tariff)

        XCTAssertEqual(tariff.tuplesOffered, 2, "the station offered a choice, not a formality")
        XCTAssertTrue(tariff.signaturePresent)
        XCTAssertTrue(tariff.digestOk, "each SalesTariff must digest to its own Reference")
        XCTAssertTrue(tariff.signatureOk)
        XCTAssertEqual(tariff.signatureGrammar, "xmldsig-standalone",
                       "our own station signs in the form of [V2G2-1020]; iso2-msgdef here would mean " +
                       "the recording is from before 2026-12-28")

        // Tuple 2 averages EPriceLevel 1.5 against tuple 1's 2.5, and carries two PMax steps.
        XCTAssertEqual(tariff.chosenTupleId, 2, "a price-aware EV takes the cheaper tuple")
        XCTAssertEqual(tariff.profileEntries, 2)
    }

    /// Without the key the digest half is still answered — and must be, because it is the half that
    /// catches a tariff edited after signing. Reporting it as unknown would throw away the only check
    /// an EV without an operator key can still make.
    func testWithoutTheOperatorKeyTheDigestIsStillChecked() throws {

        let (_, evcc) = try replay2("iso2-ac-eim-tariff", .ac)
        let tariff = try XCTUnwrap(evcc.tariff)

        XCTAssertTrue(tariff.signaturePresent)
        XCTAssertTrue(tariff.digestOk)
        XCTAssertFalse(tariff.signatureOk, "no key was offered, so nothing was established")
        XCTAssertEqual(tariff.signatureGrammar, "none")
    }

    // ── the station's meter ───────────────────────────────────────────────

    func testMeteredAcIso2SessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay2("iso2-ac-eim-meter", .ac)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) recorded exchanges — it ended early, " +
            "which sends no wrong bytes and would otherwise pass")
    }

    func testMeteredDcIso20SessionMatchesTheRecordingByteForByte() throws {
        let (replay, _) = try replay20("iso20-dc-eim-meter", .dc)
        XCTAssertTrue(replay.complete,
            "the session stopped after \(replay.replayed) recorded exchanges — it ended early, " +
            "which sends no wrong bytes and would otherwise pass")
    }

    /// **A car that finds the meter wrong ends the charging and says why**, byte for byte as the C#
    /// car did. The station's meter reads 10 % high and the car is set to 5 % (never under 10 Wh), so
    /// the first reading, 880 Wh against its own 800, ends the session. Its `SessionStopReq` carries
    /// `EVTerminationCode` and an explanation whose every character the replay compares: that text is
    /// the contract between the three languages, rounding included.
    func testACarThatFindsTheMeterWrongStopsAndSaysWhyByteForByte() throws {
        let (replay, evcc) = try replay20("iso20-dc-eim-meter-deviation", .dc) {
            $0.stopOnMeteringDeviation = MeteringDeviationLimit(fraction: 0.05, floorWh: 10)
        }
        XCTAssertTrue(replay.complete, "the session stopped after \(replay.replayed) recorded exchanges")
        let deviation = try XCTUnwrap(evcc.meteringDeviation, "the car did not stop over the meter")
        XCTAssertEqual(deviation.explanation, "meter 880 Wh, vehicle 800 Wh, difference 80 Wh, beyond 44 Wh")
        XCTAssertEqual(MeteringDeviation.terminationCode, "urn:openchargingcloud:EVTerminationCode:MeteringDeviation")
    }

    /// The same station without the limit: the car charges on, and the recording no longer fits.
    func testWithoutALimitTheCarChargesOnAndTheRecordingNoLongerFits() {
        XCTAssertThrowsError(try replay20("iso20-dc-eim-meter-deviation", .dc))
    }

    /// The rounding every port has to share: whole watt-hours, half away from zero.
    func testTheExplanationRoundsAsTheCSharpCarDoes() {
        XCTAssertEqual(MeteringDeviation.wh(2.5), 3)
        XCTAssertEqual(MeteringDeviation.wh(-2.5), -3)
        XCTAssertEqual(MeteringDeviation.wh(2.4999), 2)
        XCTAssertEqual(MeteringDeviation.wh(-0.4), 0)
        XCTAssertEqual(MeteringDeviation.explain(-2001, -1900.5, 10),
                       "meter -2001 Wh, vehicle -1901 Wh, difference -101 Wh, beyond 10 Wh")
    }

    /// **The vehicle's own counter lands where the station's signed reading does**, in both protocols.
    ///
    /// Two counters, two state machines, and neither looks at the other's total. In -2 AC both sides
    /// fall back to the ChargingProfile the EV committed to and the station accepted — 11,040 W
    /// (3 x 230 V x 16 A, what an ordinary European charge point delivers) for three minutes,
    /// 552 Wh. In -20 DC the vehicle's figure is half its own and half the station's: it measures
    /// the inlet voltage it reported, the station reports the current — 400 V x 120 A, 2400 Wh.
    ///
    /// The expected figure is read back out of the recording rather than restated, so this is the
    /// port's arithmetic held against C#'s rather than against itself.
    ///
    /// **What this stopped checking on 2026-08-07.** While the station offered a round 11 kW the
    /// sample was 183.33 Wh, which rounds to 183 three times and not to 550 — so a port integrating
    /// precisely and rounding once was one watt-hour out, silently, in a number a driver is billed
    /// on, and it showed up right here. The offer is now a physical number that divides exactly, so
    /// this trace no longer distinguishes the two rules. C# checks the rule directly
    /// (`EvMeterTests`, `Secc20SignedMeterTests`); this port has no metering test of its own, and
    /// until it has one, nothing here holds it to per-sample rounding.
    func testTheVehiclesOwnCounterAgreesWithTheStationsSignedReading() throws {

        let (_, evcc2) = try replay2("iso2-ac-eim-meter", .ac)
        XCTAssertEqual(evcc2.meter.samples, 3, "three charge-loop iterations, three samples")
        XCTAssertEqual(evcc2.meter.energyWh, 552)

        let iso2 = try SessionTrace.load("iso2-ac-eim-meter")
        let lastIso2 = try XCTUnwrap(iso2.exchanges.last { $0.response.carriesMeterSignature })
        guard case let .decoded(_, message) = try V2GTPDispatcher.decode(lastIso2.response.bytes),
              let v2g = message as? V2G_Message,
              let status = v2g.body.bodyElement as? ChargingStatusResType
        else { return XCTFail("the last metered -2 exchange is not a ChargingStatusRes") }

        XCTAssertEqual(status.meterInfo?.meterReading, evcc2.meter.energyWh,
            "the vehicle's counter and the station's last signed reading disagree, and they are " +
            "counting the same three iterations of the same charge loop")

        let (_, evcc20) = try replay20("iso20-dc-eim-meter", .dc)
        XCTAssertEqual(evcc20.meter.energyWh, 2_400)

        let iso20 = try SessionTrace.load("iso20-dc-eim-meter")
        let lastIso20 = try XCTUnwrap(iso20.exchanges.last { $0.response.carriesMeterSignature })
        guard case let .decoded(_, loopMessage) = try V2GTPDispatcher.decode(lastIso20.response.bytes),
              let loop = loopMessage as? DC_ChargeLoopRes
        else { return XCTFail("the last metered -20 exchange is not a DC_ChargeLoopRes") }

        XCTAssertEqual(loop.meterInfo?.chargedEnergyReadingWh, evcc20.meter.energyWh)
    }

    /// **The reading C# recorded verifies under this port's own payload layout**, in both protocols.
    ///
    /// The same argument as the recorded-signature test, one signer along and with a sharper edge:
    /// ISO 15118 defines the `SigMeterReading` / `MeterSignature` *field* and says nothing about what
    /// the signature covers, so the payload is this project's own convention. Three ports of one
    /// convention, each tested against itself, agree perfectly and can be wrong together.
    ///
    /// `MeterSignatureTests` already holds this port to a C#-generated vector corpus, which fixes the
    /// layout. What it cannot fix is everything between the wire and that call — above all whether
    /// the **session id** comes from the message header rather than from somewhere convenient.
    ///
    /// And the last assertion is the one nothing on the wire can make: the payload's protocol byte,
    /// 2 against 20, is never transmitted. A port that hard-coded one would keep the -2 corpus green
    /// while verifying every -20 reading over the wrong octets.
    func testTheRecordedMeterReadingsVerifyAndDoNotCrossProtocols() throws {

        // ISO 15118-2: SigMeterReading, on the AC charge-loop response.
        let iso2 = try SessionTrace.load("iso2-ac-eim-meter")
        let key2 = try SignedFrame.publicKey(x: XCTUnwrap(iso2.meterKey).x,
                                             y: XCTUnwrap(iso2.meterKey).y)
        var checked2 = 0
        var previousReading: UInt64 = 0

        for exchange in iso2.exchanges where exchange.response.carriesMeterSignature {

            guard case let .decoded(_, message) = try V2GTPDispatcher.decode(exchange.response.bytes),
                  let v2g = message as? V2G_Message,
                  let status = v2g.body.bodyElement as? ChargingStatusResType,
                  let info = status.meterInfo
            else { return XCTFail("exchange \(exchange.index) is not a -2 ChargingStatusRes") }

            XCTAssertEqual(info.meterID, "VAN*M*4711")
            // The reading climbs through the session — a register counting what the loop delivered,
            // not a constant. A meter that never advanced would still sign correctly, and that is
            // exactly the failure this line exists to notice.
            XCTAssertGreaterThan(try XCTUnwrap(info.meterReading), previousReading)
            previousReading = try XCTUnwrap(info.meterReading)

            XCTAssertTrue(try MeterSignature.verify(XCTUnwrap(info.sigMeterReading), protocol: 2,
                                                    sessionId: v2g.header.sessionID,
                                                    meterId: info.meterID,
                                                    reading: XCTUnwrap(info.meterReading),
                                                    timestamp: info.tMeter, publicKey: key2),
                "exchange \(exchange.index): the reading C# recorded does not verify here — the two " +
                "meter payload layouts disagree, or this port reads the session id from the wrong place")

            // The session binding, checked rather than assumed: without it the field would prove a
            // reading genuine but not that it is *yours*.
            var elsewhere = v2g.header.sessionID
            elsewhere[0] = elsewhere[0] &+ 1
            XCTAssertFalse(try MeterSignature.verify(XCTUnwrap(info.sigMeterReading), protocol: 2,
                                                     sessionId: elsewhere, meterId: info.meterID,
                                                     reading: XCTUnwrap(info.meterReading),
                                                     timestamp: info.tMeter, publicKey: key2),
                "a reading verified under a session id it was not signed for")
            checked2 += 1
        }

        XCTAssertGreaterThanOrEqual(checked2, 3, "the metered -2 corpus records \(checked2) readings")

        // ISO 15118-20: the same layout, the same key, one different byte that never travels.
        let iso20 = try SessionTrace.load("iso20-dc-eim-meter")
        let key20 = try SignedFrame.publicKey(x: XCTUnwrap(iso20.meterKey).x,
                                              y: XCTUnwrap(iso20.meterKey).y)
        var checked20 = 0

        for exchange in iso20.exchanges where exchange.response.carriesMeterSignature {

            guard case let .decoded(_, message) = try V2GTPDispatcher.decode(exchange.response.bytes),
                  let loop = message as? DC_ChargeLoopRes,
                  let info = loop.meterInfo
            else { return XCTFail("exchange \(exchange.index) is not a -20 DC_ChargeLoopRes") }

            let timestamp = info.meterTimestamp.map { Int64($0) }

            XCTAssertTrue(try MeterSignature.verify(XCTUnwrap(info.meterSignature), protocol: 20,
                                                    sessionId: loop.header.sessionID,
                                                    meterId: info.meterID,
                                                    reading: info.chargedEnergyReadingWh,
                                                    timestamp: timestamp, publicKey: key20),
                "exchange \(exchange.index): the -20 reading C# recorded does not verify here")

            XCTAssertFalse(try MeterSignature.verify(XCTUnwrap(info.meterSignature), protocol: 2,
                                                     sessionId: loop.header.sessionID,
                                                     meterId: info.meterID,
                                                     reading: info.chargedEnergyReadingWh,
                                                     timestamp: timestamp, publicKey: key20),
                "a -20 reading verified as a -2 one — the protocol byte is not in the signed payload")
            checked20 += 1
        }

        XCTAssertGreaterThan(checked20, 0, "the metered -20 corpus records no reading")
    }

    /// A Common Name that cannot be an eMAID is refused before the session opens.
    ///
    /// ISO 15118-2 constrains `eMAIDType` to 14–15 characters, and nothing enforced it: the generated
    /// codec does not apply string-length facets, so a 19-character CN travelled in this repository's
    /// own recorded PnC session, accepted by all three back ends, until this port got an X.509 reader
    /// that checked the length the schema states.
    ///
    /// The rule is **-2's**, not a certificate profile's — ISO 15118-20 never sends the eMAID from
    /// the certificate, so ``Evcc20Base`` deliberately does not check, and the credential itself does
    /// not refuse. An earlier draft here did refuse it, and was wrong in exactly that way.
    func testACommonNameThatCannotBeAnEmaidIsRefusedBeforeTheSessionOpens() throws {

        let replay = TraceReplay(try SessionTrace.load("iso2-ac-pnc"))
        let evcc = Evcc2(V2GTPStream(replay), .ac)

        // The credential itself is accepted — it is usable for -20 — and carries no eMAID.
        let credential = try PncEvccOptions(
            contractCertificate: PncMaterial.certificateWithUnusableEmaid,
            subCertificates: [PncMaterial.certificateWithUnusableEmaid],
            contractKey: PncMaterial.signer)
        XCTAssertNil(credential.emaid, "a 19-character Common Name is not an eMAID")

        evcc.pnc = credential

        // The -2 session refuses it, before any byte reaches the transport.
        XCTAssertThrowsError(try evcc.run()) { error in
            XCTAssertTrue(String(describing: error).contains("14 or 15"), String(describing: error))
        }
    }

    /// **The signature C# produced verifies under this port's own verification path.**
    ///
    /// This closes a blind spot the two tests above cannot, and it is worth spelling out because the
    /// gap is not obvious. A replayed signature is *substituted away* before the byte comparison, and
    /// the verification of a produced signature uses this port's own `standaloneOctets`. So a Swift
    /// standalone-xmldsig encoder that disagreed with C#'s would sign over X, verify over X, and pass
    /// both checks — while producing a signature no other implementation accepts. The mirrored bug,
    /// in the one place the corpus does not otherwise reach.
    ///
    /// Verifying the **recorded** frame breaks the symmetry: those bytes were signed by C# over C#'s
    /// octets, so they verify here only if the two encoders agree. That is the whole point of the
    /// separate `ExiXmlDsig` target, checked rather than assumed.
    func testTheRecordedSignatureVerifiesUnderThisPortsOwnEncoder() throws {

        // iso20-dc-pnc-meterconfirm adds the MeteringConfirmationReq, and iso2-ac-pnc-meter the metered
        // -2 receipt; both checks here include the digest: C# digested its own fragment encoding, so
        // this also holds the two fragment encoders to each other.
        for name in ["iso2-ac-pnc", "iso2-ac-pnc-meter", "iso2-ac-pnc-norecord", "iso2-ac-pnc-meter-norecord", "iso20-dc-pnc",
                     "iso20-dc-pnc-meterconfirm",
                     "iso2-ac-pnc-certinstall", "iso2-ac-pnc-certupdate", "iso20-dc-eim-certinstall"] {

            let trace   = try SessionTrace.load(name)
            let signing = try XCTUnwrap(trace.signingKey)
            let signed  = trace.exchanges.filter { $0.request.isSigned }

            XCTAssertFalse(signed.isEmpty, "\(name) records no signed request")

            // The curve comes from the trace. A contract key is P-256; a -20 OEM provisioning key is
            // P-521, and reading its 66-byte coordinates as 32-byte ones would report a perfectly
            // good signature as invalid.
            //
            // From the frame that issued a contract on, the car signs with that contract.
            let issued = trace.exchanges.lazy.compactMap { exchange in
                SignedFrame.issuedContractKey(exchange.response).map { (index: exchange.index, key: $0) }
            }.first

            for exchange in signed {
                if let issued, exchange.index > issued.index {
                    XCTAssertTrue(SignedFrame.verifies(exchange.request.bytes, with: issued.key),
                        "\(name) exchange \(exchange.index) (\(exchange.request.message)): the recorded " +
                        "signature does not verify with the contract the recorded station issued.")
                    continue
                }

                let verified = signing.curve == "P-521"
                    ? SignedFrame.verifies(exchange.request.bytes,
                                           with: try SignedFrame.publicKey521(x: signing.x, y: signing.y))
                    : SignedFrame.verifies(exchange.request.bytes,
                                           with: try SignedFrame.publicKey(x: signing.x, y: signing.y))

                XCTAssertTrue(verified,
                    "\(name) exchange \(exchange.index) (\(exchange.request.message)): the signature " +
                    "C# recorded does not verify here. The two standalone-xmldsig encoders disagree, " +
                    "which no other check in this suite can see.")
            }
        }
    }

    /// A session that ends early is the other way a replay passes without meaning anything.
    func testAnEarlyEndingSessionIsNotComplete() throws {
        let trace  = try SessionTrace.load("iso2-ac-eim")
        let replay = TraceReplay(trace)
        try replay.write(trace.exchanges[0].request.bytes)
        XCTAssertEqual(replay.replayed, 1)
        XCTAssertFalse(replay.complete)
    }
}
