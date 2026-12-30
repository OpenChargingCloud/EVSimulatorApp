import CryptoKit
import Foundation
import V2GCertificates
import V2GMetering
import ExiIso20AC
import ExiIso20Common
import ExiIso20DC
import V2GDispatch

/// Asserts that an exchange came back as the message it was supposed to. A free generic function
/// rather than a method, because the AC and DC subclasses need it for types from *their* modules,
/// which this one does not import.
internal func expect<T>(_ actualSet: MessageSet, _ message: Any, _ expectedSet: MessageSet) throws -> T {
    guard actualSet == expectedSet, let typed = message as? T else {
        throw SessionAborted("expected a \(T.self) on \(expectedSet), got \(type(of: message)) on \(actualSet).")
    }
    return typed
}

/// The EVCC side of an ISO 15118-20 session, shared between AC and DC. It drives the CommonMessages
/// phases directly and calls the overridable hooks below for the diverging middle, which
/// ``Evcc20Ac``/``Evcc20Dc`` implement — they are the ones that know which codec and which concrete
/// request types their energy-transfer mode uses.
///
/// A port of the C# `Evcc20Base`, checked the same way ``Evcc2`` is: `Evcc20TraceTests` replays the
/// recorded -20 sessions and requires byte-identical requests.
///
/// ## What each part is held to, since it is not all the same kind of evidence
///
/// Plug & Charge, contract provisioning, service renegotiation and **resume** are held to recorded
/// sessions, because each is a *sequence* and a sequence is only ever on the wire. Price-schedule
/// signature verification is held to `PriceSchedule.signature.vectors.json` instead, and the
/// provisioning key transport to `Contract.provisioning.vectors.json`, because a verdict and an
/// unwrapped key never travel at all.
///
/// The resume pair is the sharpest case of the first kind. A resumed session is defined by what it
/// does **not** send — no AuthorizationSetup, no AuthorizationReq, no service discovery, detail or
/// selection — and no corpus of frames can state an absence.
open class Evcc20Base {

    internal static let pollIntervalMs: UInt64 = 50
    private static let chargeCycles = 3

    // ISO 15118-20 energy-transfer service ids (Table 204): AC=1, DC=2, AC_BPT=5, DC_BPT=6, MCS=8,
    // MCS_BPT=9. MCS is the DC message set under different ids, so it is *drivable* by a DC EVCC
    // even when it is not what that EVCC would ask for first — which is the difference the two
    // pairs of lists carry.
    private static let dcServiceIds: [UInt16] = [2, 6]
    private static let acServiceIds: [UInt16] = [1, 5]
    private static let dcDrivableIds: [UInt16] = [2, 6, 8, 9]
    private static let acDrivableIds: [UInt16] = [1, 5]

    /// Whether `serviceId` is a bidirectional (BPT) service: AC_BPT, DC_BPT or MCS_BPT. A port of the
    /// C# `EnergyTransferService.IsBidirectional`; the EVCC asks it to decide which charge-parameter
    /// and control-mode types to send.
    public static func isBidirectional(_ serviceId: UInt16) -> Bool {
        serviceId == 5 || serviceId == 6 || serviceId == 9
    }

    private let stream: V2GTPStream
    internal let pollDelay: (UInt64) -> Void
    internal let sessionCtx: SessionContext

    /// How many request/response exchanges this session ran.
    public private(set) var exchanges = 0

    /// The energy-transfer service actually negotiated (Table 204); 0 before that phase. Exposed
    /// because which service a session settled on is otherwise invisible from outside — it is what
    /// distinguishes an MCS session from a DC one, the two being identical on the wire otherwise.
    public private(set) var selectedEnergyServiceId: UInt16 = 0

    /// Whether the negotiated service is bidirectional, and so whether ``Evcc20Ac`` / ``Evcc20Dc``
    /// must build the `BPT_*` charge-parameter and control-mode types instead of the charge-only ones.
    ///
    /// Derived from ``selectedEnergyServiceId``, not a knob of its own: -20 carries the direction in
    /// the type, and a station enforces that the selected service and every later request agree.
    /// EVerest refused a charge-only `DC_ChargeParameterDiscoveryReq` under service 9 with
    /// `FAILED_WrongChargeParameter` (ISO15118ConformanceTests,
    /// `docs/interop-runs/2026-08-05-everest-mcs-bpt/`). Until 2026-11-28 this port could select 5 or
    /// 6 from a station offering only those, and then sent exactly that.
    internal var bidirectionalService: Bool { Evcc20Base.isBidirectional(selectedEnergyServiceId) }

    /// Ask for the **bidirectional** entry of whatever catalogue this vehicle wants: AC_BPT (5) ahead
    /// of AC (1), DC_BPT (6) ahead of DC (2), MCS_BPT (9) ahead of MCS (8). Off by default, which is
    /// what every recorded session before `iso20-*-eim-bpt*` contains.
    ///
    /// Selecting a BPT service is itself what makes the session bidirectional; see
    /// ``bidirectionalService``. A station advertising no bidirectional service is unaffected. Held to
    /// `iso20-dc-eim-bpt`, `iso20-ac-eim-bpt` and their `-dynamic` twins, recorded with the C# EVCC's
    /// `PreferBidirectionalService` on 2026-11-28.
    public var preferBidirectionalService = false

    /// The `SupportedServiceIDs` filter this car puts in `ServiceDiscoveryReq` (Table 38 of
    /// [V2G20-1248]). `nil` (the default) omits the element, which asks the station for everything and
    /// is what every other recorded session contains. Held to `iso20-dc-eim-filter`.
    ///
    /// The C# car gained it for eVDriveFlow's station, which dereferences the optional element
    /// unconditionally and so ended every session without it at the fifth message.
    public var supportedServiceIds: [UInt16]?

    /// How the session ends: `.Terminate` (default) or `.Pause`.
    public var stopMode: ChargingSession = .Terminate

    /// The station's SessionSetup verdict.
    // Qualified since this file now also imports the AC and DC message sets, each of which has a
    // ResponseCode of its own.
    /// How long a phase may keep answering `EVSEProcessing = Ongoing` before the session ends —
    /// 60 s, ISO 15118's EVCC ongoing timeout. See `OngoingGuard` for the live run that required it.
    public var ongoingTimeoutMillis: UInt64 = 60_000

    public private(set) var sessionSetupCode: ExiIso20Common.ResponseCode?

    /// The §7.9.2.5 verdict over a signed `AbsolutePriceSchedule`; nil when the offer carried none —
    /// which is not a failure, see ``Iso20PriceScheduleCheck``.
    public private(set) var tariff: Iso20TariffResult?

    /// How many service renegotiations this session ran ([V2G20-1477]).
    public private(set) var renegotiations = 0

    fileprivate var renegotiationRequested = false

    /// Record that a charge-loop response asked for a **service renegotiation** — the station puts
    /// `EvseNotification.ServiceRenegotiation` in its EVSEStatus ([V2G20-1477]).
    ///
    /// Called by the AC and DC loops: the EVSEStatus is a different generated type in each message
    /// set, and this class imports neither. Acted on where the charging phase ends rather than here —
    /// a renegotiation has to finish the iteration and open the contactor before it can go anywhere.
    public func noteRenegotiationRequest(_ requested: Bool) {
        if requested { renegotiationRequested = true }
    }

    // ── metering confirmation ─────────────────────────────────────────────

    /// Whether this car answers a station's `MeteringConfirmation` notification with a signed
    /// `MeteringConfirmationReq` — which [V2G20-1621] says it shall. True by default; false is the
    /// fault switch for a station that has to cope with a car that stays silent.
    public var confirmMetering = true

    /// Every `MeteringConfirmationReq` this car signed and sent, with the station's answer.
    public private(set) var meteringConfirmations: [MeteringConfirmationSent] = []

    /// How often a station asked for a confirmation this car could not give: without a contract key,
    /// because the session was authorised by EIM ([V2G20-2704] says a station shall not ask then), or
    /// without the `MeterInfo` [V2G20-1083] makes part of asking.
    public private(set) var meteringConfirmationsImpossible = 0

    /// Called for each confirmation once the station has answered it.
    public var onMeteringConfirmation: ((MeteringConfirmationSent) -> Void)?

    // ── stopping over the meter ───────────────────────────────────────────

    /// When set, this car **ends the charging** once a station reading strays further from its own
    /// count than the limit allows, and says why in the `SessionStopReq`: `EVTerminationCode`
    /// `MeteringDeviation.terminationCode` and the four figures in `EVTerminationExplanation`. Nil, the
    /// default, never stops over the meter. The C# counterpart is `Evcc20Base.StopOnMeteringDeviation`.
    ///
    /// It keeps confirming what the station asks it to confirm: [V2G20-1084] makes that a shall, and
    /// the confirmation only says the reading was received.
    public var stopOnMeteringDeviation: MeteringDeviationLimit?

    /// The reading this car ended the charging over, or nil if it did not.
    public private(set) var meteringDeviation: MeteringDeviation?

    /// Called once, when a reading crosses `stopOnMeteringDeviation`.
    public var onMeteringDeviation: ((MeteringDeviation) -> Void)?

    /// Compares a station reading with this car's own count. Called by the AC and DC loops **after**
    /// they sampled `meter`, so the pair describes one iteration; a bidirectional reading is compared
    /// net, charged minus discharged.
    func noteStationReading(chargedWh: UInt64, dischargedWh: UInt64?) {

        guard let limit = stopOnMeteringDeviation, meteringDeviation == nil else { return }

        let stationNetWh = Double(chargedWh) - Double(dischargedWh ?? 0)
        if limit.exceededBy(stationNetWh: stationNetWh, vehicleWh: meter.energy) {
            let deviation = MeteringDeviation(stationNetWh: stationNetWh, vehicleWh: meter.energy,
                                              limitWh: limit.limitWh(stationNetWh))
            meteringDeviation = deviation
            onMeteringDeviation?(deviation)
        }
    }

    /// The schedule tuple PowerDelivery(Start) selected, or nil in Dynamic control mode.
    fileprivate var selectedScheduleTupleId: UInt32?

    /// Called by the DC loop after every response: answers it if it asked ([V2G20-1083]). Here
    /// rather than in ``Evcc20Dc`` because that file imports the DC message set only, and the
    /// confirmation is a CommonMessages document.
    func confirmMeteringIfAsked(_ response: ExiIso20DC.DC_ChargeLoopRes) throws {
        guard response.eVSEStatus?.eVSENotification == ExiIso20DC.EvseNotification.MeteringConfirmation
        else { return }
        try sendMeteringConfirmation(response.meterInfo.map { MeteringConfirmation.toCommon($0) },
                                      response.receipt.map { MeteringConfirmation.toCommon($0) })
    }

    /// The AC counterpart of the DC hook above.
    func confirmMeteringIfAsked(_ response: ExiIso20AC.AC_ChargeLoopRes) throws {
        guard response.eVSEStatus?.eVSENotification == ExiIso20AC.EvseNotification.MeteringConfirmation
        else { return }
        try sendMeteringConfirmation(response.meterInfo.map { MeteringConfirmation.toCommon($0) },
                                      response.receipt.map { MeteringConfirmation.toCommon($0) })
    }

    /// Answers a station's `MeteringConfirmation` notification: signs what the charge-loop response
    /// just carried and sends it on the side stream.
    ///
    /// Sent at once, after the iteration that asked and before the next charge-loop request. What is
    /// signed is what the response carried: the SessionID, the reading, the receipt if there was one
    /// ([V2G20-2236]) and the schedule tuple this car selected ([V2G20-776]). The signature
    /// acknowledges receipt; it does not say the reading is right. A `FAILED` answer ends the session
    /// through ``refuseOnFailure(_:)``, like any other response. The C# counterpart is
    /// `Evcc20Base.ConfirmMeteringAsync`.
    internal func sendMeteringConfirmation(_ reading: ExiIso20Common.MeterInfoType?,
                                           _ receipt: ExiIso20Common.ReceiptType?) throws {

        guard confirmMetering else { return }

        guard let reading, let credentials = pnc, authorizationMode == "pnc-signed" else {
            meteringConfirmationsImpossible += 1
            return
        }

        let data = SignedMeteringDataType(
            id: MeteringConfirmation.referenceId, sessionID: sessionCtx.sessionId,
            meterInfo: reading, receipt: receipt,
            dynamic_SMDTControlMode:   selectedScheduleTupleId == nil ? Dynamic_SMDTControlModeType() : nil,
            scheduled_SMDTControlMode: selectedScheduleTupleId.map { Scheduled_SMDTControlModeType(selectedScheduleTupleID: $0) })

        let request = try MeteringConfirmation.sign(sessionCtx.toCommonHeader(), data,
                                                    credentials.contractKey, credentials.suite)

        guard let response = try exchangeSideStream(MeteringConfirmation.payloadType,
                                                    CommonMessagesCodec.encode(request)) as? MeteringConfirmationRes
        else {
            throw SessionAborted("expected a MeteringConfirmationRes on the side stream.")
        }

        let sent = MeteringConfirmationSent(meterId: reading.meterID, chargedWh: reading.chargedEnergyReadingWh,
                                            vehicleWh: meter.energy, withReceipt: receipt != nil,
                                            responseCode: response.responseCode)
        meteringConfirmations.append(sent)
        onMeteringConfirmation?(sent)
    }

    /// One exchange on a side stream ([V2G20-1084]): a CommonMessages document framed with
    /// `payloadType` rather than with its message set's, answered on the same type ([V2G20-1085]). The
    /// dispatcher does not route side-stream payload types, so the answer is decoded here; one on any
    /// other payload type is the station answering on the wrong stream, and ends the session.
    private func exchangeSideStream(_ payloadType: UInt16, _ payload: [UInt8]) throws -> Any {
        try stream.writeRawFrame(payloadType: payloadType, payload)
        let (frame, answeredOn) = try stream.readRawFrame()
        guard answeredOn == payloadType else {
            throw SessionAborted(
                "the station answered a side-stream request (payload type 0x\(String(payloadType, radix: 16))) "
              + "on payload type 0x\(String(answeredOn, radix: 16)).")
        }
        let reply = try CommonMessagesCodec.decodeAny(Array(frame[MeteringConfirmation.v2gtpHeaderSize...]))
        try refuseOnFailure(reply)
        if let stamp = Self.timeStamp(of: reply) {
            seccTimeStamp = SeccTime.microseconds(stamp, ownMicroseconds: sessionCtx.now())
        }
        exchanges += 1
        return reply
    }

    /// The eMSP's public key, when the app has one. Without it the digest half is still checked and
    /// reported; the ECDSA half is not attempted.
    public var tariffVerifyKey: P521.Signing.PublicKey?

    /// The session id in effect, station-assigned.
    public var sessionId: [UInt8] { sessionCtx.sessionId }

    /// Contract credentials. When set and the station offers PnC with a challenge, the session
    /// authorizes with a signed AuthorizationReq instead of EIM.
    public var pnc: PncEvccOptions?

    /// OEM-provisioning credentials. When set — and the station announces
    /// `CertificateInstallationService` — the EVCC runs the contract-provisioning exchange before
    /// authorization. Nil (the default) skips it.
    public var certInstallRequest: CertInstallEvccOptions?

    /// A paused predecessor's session id: the opening `SessionSetupReq` carries it so the SECC rejoins
    /// the old session instead of assigning a new one.
    ///
    /// The rejoin is where -20 stops resembling -2. A -2 resume repeats the whole opening sequence;
    /// this one repeats **none** of it — no AuthorizationSetup, no AuthorizationReq, no service
    /// discovery, detail or selection. The session opens at ChargeParameterDiscovery.
    public var resumeSessionId: [UInt8]?

    /// The paused session's binding to the *station* — the car's half of the same mechanism the SECC
    /// applies to the car, and its obligation rather than a courtesy: an EV that resumes has to
    /// establish it is still talking to the SECC it paused with.
    ///
    /// Asymmetric with the station's, on purpose. Where the station cannot verify a resume it must
    /// refuse it, because failing open there hands one EV's authorization to another. Here failing
    /// open only risks the car continuing at a station it cannot confirm — a risk it bears itself — so
    /// an unverifiable resume proceeds and is recorded in ``resumedStationVerified``, while an actual
    /// *mismatch* ends the session. The distinction matters to a harness that deliberately speaks
    /// plain TCP, where no binding can exist on either side.
    public var resumeBinding: [UInt8]?

    /// The energy-transfer service the paused session settled on; a resumed session does not repeat
    /// service negotiation and would otherwise forget it.
    public var resumeEnergyServiceId: UInt16 = 0

    /// The station's TLS leaf certificate (DER). Settable for callers that drive the machine over
    /// something that is not an authenticated TLS stream — which is what the trace corpus is.
    public var seccLeafCertificate: [UInt8]?

    /// The binding of the session in effect — keep it with ``sessionId`` for a resume.
    public private(set) var sessionBinding: [UInt8]?

    /// Whether a resumed session was confirmed to be with the same station: `true` on a match, `nil`
    /// when it could not be checked (no binding on one side or the other), and never `false` — a
    /// mismatch ends the session rather than being reported.
    public private(set) var resumedStationVerified: Bool?

    /// Whether a resume was offered and the station started a fresh session instead. Not an error:
    /// the refusal is indistinguishable from a first visit by design, so this is the only place the
    /// car can say it asked.
    public private(set) var resumeRefused = false

    /// Resume a paused predecessor — all its values at once; see ``resumeBinding``.
    public func resume(from paused: ResumableSession?) {
        resumeSessionId       = paused?.sessionId
        resumeBinding         = paused?.binding
        sessionCtx.seccOffset = paused?.seccOffset
        resumeEnergyServiceId = paused?.energyServiceId ?? 0
    }

    /// What this session hands on when it pauses.
    public var pausedSession: ResumableSession {
        ResumableSession(sessionId: sessionCtx.sessionId, binding: sessionBinding,
                         energyServiceId: selectedEnergyServiceId, seccOffset: sessionCtx.seccOffset)
    }

    /// The contract certificate (DER) installed via CertificateInstallation, once recovered.
    public private(set) var installedContractCertificate: [UInt8]?

    /// The unwrapped contract private key (P-521). GCM's tag check already refused a wrong one, so
    /// unlike -2 there is no certificate comparison standing behind this.
    public private(set) var installedContractKey: P521.Signing.PrivateKey?

    /// The full verdict over the CertificateInstallationRes, once one has arrived.
    public private(set) var installedContractVerdict: Iso20ContractVerdict?

    /// Whether that response's CPS signature held — both halves of ``installedContractVerdict``.
    public private(set) var installedContractSignatureOk = false

    /// What the station's last CertificateInstallationRes said, or nil when the exchange never ran. A
    /// `WARNING_*` means it had no contract for this car, and everything called `installed…` stays empty.
    public private(set) var certInstallResponseCode: ExiIso20Common.ResponseCode?

    /// How many requests it took: more than one when the station had to wait for its backend.
    public private(set) var certInstallRequests = 0

    /// How this session authorized: `"eim"`, or `"pnc-signed"`.
    public private(set) var authorizationMode = "eim"

    /// Drive the session in **Dynamic** control mode (ControlMode = 2) instead of Scheduled.
    ///
    /// The mode is a property of the whole session, not of one message — it touches the parameter
    /// set selected out of `ServiceDetailRes`, `ScheduleExchangeReq`'s control-mode arm, the
    /// `EVPowerProfile` in PowerDelivery(Start), and the charge loop's request arm (``Evcc20Dc``/
    /// ``Evcc20Ac``). Answering in kind is [V2G20-1600]; asking in kind is the same rule read from
    /// the other end. The substantive difference is who plans: in Scheduled mode the EV picks a
    /// schedule tuple and commits to it, in Dynamic mode it states energy needs and a departure
    /// time and lets the station steer.
    ///
    /// Held to the `iso20-dc-eim-dynamic` / `iso20-ac-eim-dynamic` traces — recorded the day the C#
    /// EVCC learned the mode (2026-08-03), precisely so the ports could not claim it unchecked.
    public var preferDynamicControlMode = false

    /// When the car leaves, as a -20 `DepartureTime` (seconds from the session's time anchor).
    /// Dynamic mode only: it is the deadline the station schedules against.
    public var departureTime: UInt32 = 3600

    /// Give back this much power, in watts, as a magnitude, in a **Scheduled** bidirectional session
    /// whose offered tuple carries a `DischargingSchedule`. Nil, the default, charges, as this car always
    /// did. A port of the C# `Evcc20Base.ScheduledDischargePowerW`: Scheduled mode leaves the operating
    /// point to the car, inside the tuple's two schedules (the note to `[V2G20-1319]`). Granted once, at
    /// `PowerDeliveryReq`, as the smaller of this and the slot active then (`[V2G20-1547]`,
    /// `[V2G20-1559]`). A station offering no discharging schedule gets an ordinary charging session; in
    /// Dynamic mode the station decides, and this has no effect. Held to the
    /// `iso20-*-eim-bpt-sched-discharge` traces.
    public var scheduledDischargePowerW: Double?

    /// What this Scheduled session gives back now, in watts, as a magnitude: the discharge granted at
    /// `PowerDeliveryReq`, and nil in a session that charges. This car has no battery to run empty.
    internal private(set) var scheduledDischargeW: Double?

    public init(_ stream: V2GTPStream, clock: @escaping () -> UInt64,
                pollDelay: @escaping (UInt64) -> Void = { _ in }) {
        self.stream = stream
        self.pollDelay = pollDelay
        self.sessionCtx = SessionContext(clock: clock)
    }

    // ── the diverging middle ──────────────────────────────────────────────

    /// Charge-parameter discovery. Runs once, not polled: -20's CPD response carries no
    /// EVSEProcessing field to poll on.
    open func runChargeParameterDiscovery() throws { fatalError("subclass responsibility") }

    /// DC: CableCheck + PreCharge. AC: nothing.
    open func runPreChargeSequence() throws {}

    /// One charge-loop request/response; the base class loops this a fixed number of times.
    open func runChargeLoopIteration() throws { fatalError("subclass responsibility") }

    /// The vehicle's own energy counter — what this EV thinks it took, kept independently of what the
    /// station reports (`docs/CONCEPT.md` §4.2/§4.3).
    ///
    /// On the base rather than per set: the counter is the vehicle's, and AC and DC differ only in
    /// what a sample is worth. Each subclass takes its own sample in ``runChargeLoopIteration()``,
    /// where it knows which field carries the EV's view.
    public let meter = EvMeter()

    /// DC: WeldingDetection. AC: nothing.
    open func runPostChargeSequence() throws {}

    /// Which mode this EVCC drives — picks the matching service from the station's catalogue.
    open var energyMode: PowerMode { fatalError("subclass responsibility") }

    /// Energy-transfer service ids this EVCC accepts, best first. Overridable so an MCS vehicle can
    /// ask for the megawatt services instead.
    open var preferredEnergyServiceIds: [UInt16] {
        energyMode == .dc ? Self.dcServiceIds : Self.acServiceIds
    }

    /// Every service id whose messages this EVCC can actually speak — the ones on its own message
    /// set. Wider than ``preferredEnergyServiceIds`` on purpose: a megawatt truck at an ordinary DC
    /// charger should take the DC service rather than refuse, and a DC car at an AC-only station
    /// has nothing to take.
    open var drivableEnergyServiceIds: [UInt16] {
        energyMode == .dc ? Self.dcDrivableIds : Self.acDrivableIds
    }

    // ── the session ───────────────────────────────────────────────────────

    public func run() throws {

        if let resumeSessionId {
            sessionCtx.sessionId = resumeSessionId   // rejoin: SessionSetupReq carries the paused id
        }

        let setupRes: SessionSetupRes = try exchange(.iso20CommonMessages,
            CommonMessagesCodec.encode(SessionSetupReq(header: sessionCtx.toOpeningHeader(),
                                                       eVCCID: "EVCC01")))
        sessionSetupCode = setupRes.responseCode

        // From here on this car stamps in the station's time, whatever its own clock says.
        if let seccTimeStamp {
            sessionCtx.synchronize(seccTimeStamp, joined: setupRes.responseCode == .OK_OldSessionJoined)
        }

        // Adopt the station-assigned SessionID: every subsequent request header must carry it, not
        // the all-zero id SessionSetup opens with (§7.9.2.4). A live Josev run caught this — its
        // SECC strictly rejects a mismatched session id where our loopback one did not.
        sessionCtx.sessionId = setupRes.header.sessionID

        if setupRes.responseCode == .OK_OldSessionJoined {
            try joinOldSession()
        } else {
            try openNewSession()
        }

        try runChargingPhase()
    }

    /// Picks up a session the station agreed to rejoin: nothing is negotiated, because nothing was
    /// forgotten. The one thing the car still owes is the mirror of what the station did to it —
    /// establishing that this is the same SECC.
    private func joinOldSession() throws {

        // A mismatch is not a warning: the paused session is purged and terminated, because if this
        // is a different station then something is wrong that continuing cannot improve.
        let presented = SessionBinding20.compute(sessionId: sessionCtx.sessionId,
                                                 peerLeafCertificate: seccLeafCertificate)

        if let resumeBinding, !resumeBinding.isEmpty, let presented, !presented.isEmpty {
            guard SessionBinding20.matches(resumeBinding, presented) else {
                resumeSessionId       = nil
                resumeEnergyServiceId = 0
                throw SessionAborted(
                    "Resumed session is with a different SECC than the one that paused it — " +
                    "session purged and terminated.")
            }
            resumedStationVerified = true
        }
        // else: nothing to check against on one side or the other. See `resumeBinding` for why the
        // car proceeds where the station would refuse.

        sessionBinding          = resumeBinding
        selectedEnergyServiceId = resumeEnergyServiceId
    }

    /// Opens a fresh session: authorization setup, authorization, then the service negotiation that
    /// settles which energy-transfer service and parameter set this session runs.
    ///
    /// Reached either because this is a new session, or because a resume was **refused** — in which
    /// case everything the paused session carried, authorization included, is dropped first and the
    /// sequence below runs from scratch, which is what the standard prescribes.
    private func openNewSession() throws {

        if resumeSessionId != nil {
            resumeRefused          = true
            resumeSessionId        = nil
            resumeBinding          = nil
            resumeEnergyServiceId  = 0
            resumedStationVerified = nil
        }

        let authSetup: AuthorizationSetupRes = try exchange(.iso20CommonMessages,
            CommonMessagesCodec.encode(AuthorizationSetupReq(header: sessionCtx.toCommonHeader())))

        // A car that needs a contract asks for one here — before it authorizes, and before service
        // discovery. That position is the whole difference from -2, where provisioning is a
        // value-added service to be discovered and selected first, and it is the one thing about this
        // exchange that only a recorded session can state.
        if let oem = certInstallRequest, authSetup.certificateInstallationService {
            try runCertificateInstallation(oem)
        }

        // Plug & Charge only if we have credentials AND the station offers it with a challenge;
        // anything else falls back to EIM. Built once — the challenge does not change across polls,
        // so re-signing per poll would only burn entropy. The *header* is still rebuilt every time,
        // because -20 timestamps it; getting that split backwards is invisible until bytes are
        // checked.
        let buildAuthorizationReq = try makeAuthorizationReqBuilder(authSetup)

        let authGuard = OngoingGuard("Authorization", limitMillis: ongoingTimeoutMillis)
        while true {
            let res: AuthorizationRes = try exchange(.iso20CommonMessages, buildAuthorizationReq())
            try stopOnAuthorizationWarning(res)
            if res.eVSEProcessing == .Finished { break }
            try authGuard.tick()
            pollDelay(Self.pollIntervalMs)
        }

        try runServiceSelection()

        // The binding this session would be resumed under, computed once the id is settled. Kept even
        // when the session goes on to terminate: whether it pauses is decided at the very end, and a
        // value computed only then would need the leaf and the id to still be around.
        sessionBinding = SessionBinding20.compute(sessionId: sessionCtx.sessionId,
                                                  peerLeafCertificate: seccLeafCertificate)
    }

    /// The charging phase, which a service renegotiation sends round again — and which a resumed
    /// session enters directly, having negotiated nothing.
    private func runChargingPhase() throws {

        // ── the charging phase, which a service renegotiation sends round again ────────────────
        //
        // [V2G20-1477]: the station asks by putting `EvseNotification.ServiceRenegotiation` in a
        // charge-loop response's EVSEStatus. The EV stops power delivery, sends
        // `SessionStopReq(ServiceRenegotiation)` — which does NOT end the session — and both sides
        // return to ServiceDiscovery. Everything from service selection down runs again, with charge
        // parameters and the schedule offer negotiated afresh; authorization does not, and must not.
        //
        // A loop rather than a single re-entry: our station signals once, but nothing in the standard
        // says a station may only ask once.
        while true {

        try runChargeParameterDiscovery()

        // MaximumSupportingPoints is schema-bounded to [12, 1024] (the encoder biases by 12); a
        // smaller value underflows on the wire. A live Josev run rejected the earlier 1, which our
        // more lenient SECC had accepted.
        var scheduleRes: ScheduleExchangeRes
        while true {
            scheduleRes = try exchange(.iso20CommonMessages,
                CommonMessagesCodec.encode(ScheduleExchangeReq(
                    header: sessionCtx.toCommonHeader(),
                    maximumSupportingPoints: 12,
                    dynamic_SEReqControlMode:
                        preferDynamicControlMode ? dynamicScheduleRequest() : nil,
                    scheduled_SEReqControlMode:
                        preferDynamicControlMode ? nil : Scheduled_SEReqControlModeType())))
            if scheduleRes.eVSEProcessing == .Finished { break }
            pollDelay(Self.pollIntervalMs)
        }

        // §7.9.2.5's -20 half. Stays nil when the offer carries no AbsolutePriceSchedule at all,
        // which is the ordinary case — most stations send the compact PriceLevelSchedule instead,
        // and reporting an unsigned verdict for them would accuse them of failing a check nobody
        // asked them to pass.
        tariff = Iso20PriceScheduleCheck.evaluate(scheduleRes,
                                                  headerSignature: scheduleRes.header.signature,
                                                  verifyKey: tariffVerifyKey)

        try runPreChargeSequence()

        // PowerDelivery(Start) must carry an EVPowerProfile referencing a schedule tuple the station
        // offered (§7.9.2.4). A live Josev run rejected the earlier absent profile; ours did not.
        let evPowerProfile = buildEvPowerProfile(scheduleRes)
        selectedScheduleTupleId = evPowerProfile.scheduled_EVPPTControlMode?.selectedScheduleTupleID
        let _: PowerDeliveryRes = try exchange(.iso20CommonMessages,
            CommonMessagesCodec.encode(PowerDeliveryReq(
                header: sessionCtx.toCommonHeader(), eVProcessing: .Finished,
                chargeProgress: .Start, eVPowerProfile: evPowerProfile)))

        // Left after the iteration whose reading crossed the limit, as the C# car leaves it.
        for _ in 0 ..< Self.chargeCycles {
            try runChargeLoopIteration()
            if meteringDeviation != nil { break }
            pollDelay(Self.pollIntervalMs)
        }

        // Power off either way: a renegotiation stops delivery too, and the contactor must be open
        // before the session goes back to talking about services.
        let _: PowerDeliveryRes = try exchange(.iso20CommonMessages,
            CommonMessagesCodec.encode(PowerDeliveryReq(
                header: sessionCtx.toCommonHeader(), eVProcessing: .Finished,
                chargeProgress: .Stop)))

        if !renegotiationRequested || meteringDeviation != nil { break }

        renegotiationRequested = false
        renegotiations += 1

        // The one SessionStopReq that does not stop the session. Sending `stopMode` here instead
        // would end it for real, which is the single most consequential thing to get wrong here.
        let _: SessionStopRes = try exchange(.iso20CommonMessages,
            CommonMessagesCodec.encode(SessionStopReq(header: sessionCtx.toCommonHeader(),
                                                      chargingSession: .ServiceRenegotiation)))

        try runServiceSelection()

        }

        try runPostChargeSequence()

        // Stopped over the meter: ended for good, whatever stopMode says, and with the reason.
        let reason = meteringDeviation
        let _: SessionStopRes = try exchange(.iso20CommonMessages,
            CommonMessagesCodec.encode(SessionStopReq(header: sessionCtx.toCommonHeader(),
                                                      chargingSession: reason != nil ? .Terminate : stopMode,
                                                      eVTerminationCode: reason.map { _ in MeteringDeviation.terminationCode },
                                                      eVTerminationExplanation: reason?.explanation)))
    }

    /// ServiceDiscovery → ServiceDetail → ServiceSelection.
    ///
    /// Its own method because a **service renegotiation** re-enters the session exactly here
    /// ([V2G20-1477]) — the station puts the phase back to ServiceDiscovery, not to the top.
    /// Authorization has already happened and is emphatically not repeated: a car that re-authorized
    /// mid-session would be telling the station it might be a different car.
    ///
    /// Service negotiation is dynamic: select the service and parameter set the station actually
    /// advertises rather than assuming fixed ids. A live Josev run caught the old hardcoded
    /// ServiceID=1/ParameterSetID=1 — its DC catalogue offers neither, and our loopback SECC happened
    /// to advertise exactly those, which masked it.
    private func runServiceSelection() throws {

        let discovery: ServiceDiscoveryRes = try exchange(.iso20CommonMessages,
            CommonMessagesCodec.encode(ServiceDiscoveryReq(
                header: sessionCtx.toCommonHeader(),
                supportedServiceIDs: supportedServiceIds.flatMap {
                    $0.isEmpty ? nil : ServiceIDListType(serviceID: $0) })))
        let serviceId = try selectEnergyTransferService(discovery)
        selectedEnergyServiceId = serviceId

        let detail: ServiceDetailRes = try exchange(.iso20CommonMessages,
            CommonMessagesCodec.encode(ServiceDetailReq(header: sessionCtx.toCommonHeader(),
                                                        serviceID: serviceId)))
        let parameterSetId = try selectParameterSet(detail)

        let _: ServiceSelectionRes = try exchange(.iso20CommonMessages,
            CommonMessagesCodec.encode(ServiceSelectionReq(
                header: sessionCtx.toCommonHeader(),
                selectedEnergyTransferService: SelectedServiceType(serviceID: serviceId,
                                                                   parameterSetID: parameterSetId))))
    }

    /// Runs the -20 contract-provisioning exchange: sends the signed OEM provisioning chain (Id
    /// "id1", Josev-interop signature form over the chain's EXI fragment), then judges the response's
    /// CPS signature over `SignedInstallationData` and ECDH-unwraps the issued contract private key.
    ///
    /// One reference where -2 has four, and no certificate check behind the unwrap: -20 signs the
    /// whole `SignedInstallationData` as a unit, and its AES-GCM tag refuses a wrong key outright.
    /// That tag also covers for whom the key is and what it belongs to, which is why the unwrap needs
    /// the car's PCID and the certificate the key came with. See ``Iso20ContractCheck`` and
    /// ``ContractProvisioning20``.
    private func runCertificateInstallation(_ oem: CertInstallEvccOptions) throws {

        let chain = SignedCertificateChainType(
            id: "id1", certificate: oem.oemCertificate,
            subCertificates: oem.oemSubCertificates.isEmpty
                ? nil : SubCertificatesType(certificate: oem.oemSubCertificates))

        let signature = try XmlDsigInterop.sign20(
            "id1", CommonMessagesCodec.encodeFragment_OEMProvisioningCertificateChain(chain),
            oem.oemSignKey, oem.suite)

        let ongoing = OngoingGuard("CertificateInstallation", limitMillis: ongoingTimeoutMillis)
        var res: CertificateInstallationRes
        while true {
            var header = sessionCtx.toCommonHeader()
            header.signature = signature

            certInstallRequests += 1
            res = try exchange(.iso20CommonMessages,
                CommonMessagesCodec.encode(CertificateInstallationReq(
                    header: header,
                    oEMProvisioningCertificateChain: chain,
                    listOfRootCertificateIDs: ListOfRootCertificateIDsType(rootCertificateID: [
                        X509IssuerSerialType(x509IssuerName: "CN=V2GRootCA (dev)", x509SerialNumber: 1)
                    ]),
                    maximumContractCertificateChains: 1)))
            certInstallResponseCode = res.responseCode
            if res.eVSEProcessing == .Finished { break }
            try ongoing.tick()
            pollDelay(Self.pollIntervalMs)
        }

        // FAILED_* has already ended the session.
        if res.responseCode.rawValue >= ExiIso20Common.ResponseCode.WARNING_AuthorizationSelectionInvalid.rawValue { return }

        let verdict = Iso20ContractCheck.evaluate(res, headerSignature: res.header.signature)
        installedContractVerdict     = verdict
        installedContractSignatureOk = verdict.digestOk && verdict.signatureOk

        if let wrapped = res.signedInstallationData.sECP521_EncryptedPrivateKey {
            let certificate = res.signedInstallationData.contractCertificateChain.certificate
            installedContractKey = try ContractProvisioning20.recoverContractKey(
                oemKey: oem.oemKeyAgreement,
                dhPublicKey: res.signedInstallationData.dHPublicKey,
                encryptedPrivateKey: wrapped,
                pcid: ContractProvisioning20.pcid(of: V2GCertificate(der: oem.oemCertificate)),
                contractCertificate: V2GCertificate(der: certificate))
            installedContractCertificate = certificate
        }
    }

    private func makeAuthorizationReqBuilder(_ authSetup: AuthorizationSetupRes) throws -> () -> [UInt8] {

        if let credentials = pnc,
           authSetup.authorizationServices.contains(.PnC),
           let pncSetup = authSetup.pnC_ASResAuthorizationMode {

            let pncMode = PnC_AReqAuthorizationModeType(
                id: "id1",
                genChallenge: pncSetup.genChallenge,
                contractCertificateChain: ContractCertificateChainType(
                    certificate: credentials.contractCertificate,
                    subCertificates: SubCertificatesType(certificate: credentials.subCertificates)))

            let signature = try XmlDsigInterop.sign20(
                "id1", CommonMessagesCodec.encodeFragment_PnC_AReqAuthorizationMode(pncMode),
                credentials.contractKey, credentials.suite)

            authorizationMode = "pnc-signed"

            return { [sessionCtx] in
                var header = sessionCtx.toCommonHeader()
                header.signature = signature
                return CommonMessagesCodec.encode(AuthorizationReq(
                    header: header, selectedAuthorizationService: .PnC,
                    pnC_AReqAuthorizationMode: pncMode))
            }
        }

        // EIM is what is left, and it too has to be on offer: a station that advertises PnC only is
        // saying it cannot authorize this car, and hearing that at AuthorizationSetup is better
        // than hearing FAILED at AuthorizationReq.
        guard authSetup.authorizationServices.contains(.EIM) else {
            throw SessionAborted(
                "AuthorizationSetup: the station offers no EIM authorization "
              + "(offered: \(authSetup.authorizationServices.map { "\($0)" }.joined(separator: ", ")))"
              + (pnc == nil ? " and this EVCC has no contract certificate." : "."))
        }

        return { [sessionCtx] in
            CommonMessagesCodec.encode(AuthorizationReq(
                header: sessionCtx.toCommonHeader(), selectedAuthorizationService: .EIM,
                eIM_AReqAuthorizationMode: EIM_AReqAuthorizationModeType()))
        }
    }

    /// Sends one already-encoded request and awaits its reply. The undiscriminated pair, because the
    /// AC/DC subclasses need their own result types — ``expect(_:_:_:)`` is what narrows it.
    internal func exchangeRaw(_ expectedSet: MessageSet,
                              _ payload: [UInt8]) throws -> (set: MessageSet, message: Any) {
        try stream.writeFrame(expectedSet, payload)
        let reply = try stream.readFrame()
        try refuseOnFailure(reply.message)
        if let stamp = Self.timeStamp(of: reply.message) {
            seccTimeStamp = SeccTime.microseconds(stamp, ownMicroseconds: sessionCtx.now())
        }
        exchanges += 1
        return reply
    }

    /// Ends the session when `AuthorizationRes` carries a `WARNING` code: the one response where a
    /// warning means "not authorized", not "carry on".
    ///
    /// [V2G20-1583] gives the car four options after such a warning: authorize again, switch between
    /// PnC and EIM, install a contract, or stop. Going on to ServiceDiscovery is not one of them. This
    /// car takes "stop". EVerest 2026.10.0 answered a P-256 contract with
    /// `WARNING_CertificateValidationError` and `Finished`. Our C# car read only `Finished`, asked for
    /// services, and was refused with `FAILED_SequenceError` (2026-11-27). This port had the same gap.
    /// The C# counterpart is `Evcc20Base.StopOnAuthorizationWarning`.
    /// Internal rather than private: exercised directly by `Evcc20FailureTests`.
    internal func stopOnAuthorizationWarning(_ res: AuthorizationRes) throws {
        let code = res.responseCode.rawValue
        if code >= ExiIso20Common.ResponseCode.WARNING_AuthorizationSelectionInvalid.rawValue,
           code <  ExiIso20Common.ResponseCode.FAILED.rawValue {
            throw SessionAborted(
                "the station answered AuthorizationRes with \(res.responseCode): not authorized, so this "
              + "car stops instead of continuing to ServiceDiscovery ([V2G20-1583]).")
        }
    }

    /// Ends the session when the station answers with a code from the `FAILED` family.
    ///
    /// **Found live, not by reasoning.** Until 2026-08-01 no -20 EVCC in this repository looked at a
    /// response code at all — `expect` checks the message set and the type, and the cable-check loop
    /// watched only `evseProcessing`. eVDriveFlow answered `DC_CableCheckRes` with `FAILED` and the C#
    /// car went on to PreCharge, PowerDelivery and into the charge loop; this port had the same hole,
    /// and the trace corpus could not show it, because our own SECC never says FAILED.
    ///
    /// `OK*` and `WARNING*` continue — a warning is explicitly the code for "something is off and the
    /// session goes on" — and `FAILED*` terminates (`AuthorizationRes` is the exception, see
    /// ``stopOnAuthorizationWarning(_:)``). The comparison is on the raw value because the
    /// enumeration is ordered by family in the schema (OK, then WARNING, then FAILED), which
    /// `Evcc20FailureTests.testResponseCodeFamiliesAreContiguousAndOrdered` pins.
    ///
    /// Aborts rather than sending SessionStop: a FAILED response is the station saying it is done, and
    /// a further message invites a second error on a session that already has one.
    /// Internal rather than private: exercised directly by `Evcc20FailureTests`.
    internal func refuseOnFailure(_ message: Any) throws {

        var failure: String?

        if let response = message as? ExiIso20Common.V2GResponseType,
           response.responseCode.rawValue >= ExiIso20Common.ResponseCode.FAILED.rawValue {
            failure = String(describing: response.responseCode)
        }
        else if let response = message as? ExiIso20AC.V2GResponseType,
                response.responseCode.rawValue >= ExiIso20AC.ResponseCode.FAILED.rawValue {
            failure = String(describing: response.responseCode)
        }
        else if let response = message as? ExiIso20DC.V2GResponseType,
                response.responseCode.rawValue >= ExiIso20DC.ResponseCode.FAILED.rawValue {
            failure = String(describing: response.responseCode)
        }

        if let failure {
            throw SessionAborted(
                "the station answered \(type(of: message)) with \(failure); the session ends here.")
        }

    }

    private func exchange<T>(_ expectedSet: MessageSet, _ payload: [UInt8]) throws -> T {
        let (set, message) = try exchangeRaw(expectedSet, payload)
        return try expect(set, message, expectedSet)
    }

    /// Picks the energy-transfer service to select from the station's advertised list: the best one
    /// this EVCC asks for, else any other it can actually drive, else a refusal.
    ///
    /// The old fallback was `offered[0]`, which for a DC car at an AC-only station selects the AC
    /// service and then sends the next request on the DC set — refused two exchanges later, for a
    /// reason that no longer names the cause. Falling back *within* the message set keeps the case
    /// this is really for (a megawatt truck at an ordinary DC charger) and drops the one it never
    /// was (found in the C# sweep of 2026-08-03).
    private func selectEnergyTransferService(_ res: ServiceDiscoveryRes) throws -> UInt16 {

        let offered = res.energyTransferServiceList.service
        guard !offered.isEmpty else {
            throw SessionAborted("ServiceDiscovery: the station advertised no energy-transfer service.")
        }

        // preferBidirectionalService, applied here rather than in each list, so it holds for the
        // overridden ones too. Both halves keep their order, so this promotes the BPT services
        // without inventing an order among them, and is a no-op on a list that has none.
        func ranked(_ ids: [UInt16]) -> [UInt16] {
            guard preferBidirectionalService else { return ids }
            return ids.filter(Evcc20Base.isBidirectional) + ids.filter { !Evcc20Base.isBidirectional($0) }
        }

        // Both lookups walk *our* ranking and ask whether the station offers that id, as the C#
        // EVCC does since the 2026-08-05 EVerest MCS_BPT run. Walking the station's catalogue instead
        // takes the first entry we happen to accept, so our order is never read and the station
        // decides; until 2026-11-28 this port did that.
        let preferred  = preferredEnergyServiceIds
        let offeredIds = Set(offered.map(\.serviceID))
        let match = ranked(preferred).first { offeredIds.contains($0) }
                 ?? ranked(drivableEnergyServiceIds).first { offeredIds.contains($0) }

        guard let match else {
            throw SessionAborted(
                "ServiceDiscovery: the station offers no \(energyMode == .dc ? "DC" : "AC") "
              + "energy-transfer service (wanted \(preferred.map(String.init).joined(separator: "/")), "
              + "offered \(offered.map { String($0.serviceID) }.joined(separator: ", "))).")
        }
        return match
    }

    /// Picks the parameter set whose `ControlMode` matches the mode this EVCC is about to drive
    /// (1 = Scheduled, 2 = Dynamic), else the first offered. A Dynamic EV at a Scheduled-only
    /// station is refused by name instead: the selected set is what the station answers in kind
    /// against for the rest of the session, so a silent fallback would negotiate one mode and then
    /// ask in the other.
    private func selectParameterSet(_ res: ServiceDetailRes) throws -> UInt16 {

        let sets = res.serviceParameterList.parameterSet
        guard !sets.isEmpty else {
            throw SessionAborted("ServiceDetail: the station advertised no parameter set.")
        }

        let wanted: Int32 = preferDynamicControlMode ? 2 : 1
        let match = sets.first { set in
            set.parameter.contains { $0.name == "ControlMode" && $0.intValue == wanted }
        }

        if match == nil && preferDynamicControlMode {
            throw SessionAborted("ServiceDetail: Dynamic control mode was requested, but the station "
                               + "offers no parameter set with ControlMode = 2.")
        }

        return (match ?? sets[0]).parameterSetID
    }

    /// The Dynamic-mode ScheduleExchange request: a departure time and what the battery needs,
    /// instead of a schedule to choose from. The three energy fields are **mandatory** in this arm
    /// (they are optional in the Scheduled one), which is the schema saying the same thing: a
    /// station can only steer if it knows the target.
    private func dynamicScheduleRequest() -> Dynamic_SEReqControlModeType {
        Dynamic_SEReqControlModeType(
            departureTime:          departureTime,
            minimumSOC:             30,
            targetSOC:              80,
            eVTargetEnergyRequest:  RationalNumberType(exponent: 3, value: 30),   // 30 kWh
            eVMaximumEnergyRequest: RationalNumberType(exponent: 3, value: 60),   // 60 kWh
            eVMinimumEnergyRequest: RationalNumberType(exponent: 3, value: 10))   // 10 kWh
    }

    /// The EVPowerProfile that PowerDelivery(Start) must carry: anchored at the station's latest
    /// `TimeStamp` and following the first schedule tuple it offered — see ``Iso20EvPowerProfile`` for
    /// the rules, and for why the anchor used to be 1970.
    private func buildEvPowerProfile(_ scheduleRes: ScheduleExchangeRes) -> EVPowerProfileType {

        // Whole seconds, because the entries count in seconds: a profile that starts between two of them
        // would run on past the end of the offered slot ([V2G20-1559]).
        let now         = (seccTimeStamp ?? sessionCtx.now()) / SeccTime.microsecondsPerSecond
        let discharging = preferDynamicControlMode || !bidirectionalService
                              ? nil
                              : scheduleRes.scheduled_SEResControlMode?.scheduleTuple.first?.dischargingSchedule

        // Also where a Scheduled discharge is granted: the profile projects it, so it is decided once,
        // here, and the charge loop reads the same figure. A schedule that grants nothing now leaves an
        // ordinary charging session rather than one that projects and asks for zero.
        scheduledDischargeW = nil
        if let discharging, let wanted = scheduledDischargePowerW, wanted > 0 {
            let granted = Iso20EvPowerProfile.dischargeGranted(discharging.powerSchedule, nowSeconds: now,
                                                               dischargeW: wanted)
            if granted > 0 { scheduledDischargeW = granted }
        }

        return Iso20EvPowerProfile.build(scheduleRes, seccTimeSeconds: now,
                                         dynamic: preferDynamicControlMode, dischargeW: scheduledDischargeW)
    }

    /// SECC time as the station last stated it: the `TimeStamp` of its latest response, in
    /// microseconds, also from a station that stamps seconds (``SeccTime``); nil until the first. `[V2G20-1536]` makes the station's header the reference for SECC time, and taking
    /// it from the response rather than our clock keeps a replayed session a pure function of the
    /// responses.
    public private(set) var seccTimeStamp: UInt64?

    private static func timeStamp(of message: Any) -> UInt64? {
        if let response = message as? ExiIso20Common.V2GResponseType { return response.header.timeStamp }
        if let response = message as? ExiIso20AC.V2GResponseType     { return response.header.timeStamp }
        if let response = message as? ExiIso20DC.V2GResponseType     { return response.header.timeStamp }
        return nil
    }
}
