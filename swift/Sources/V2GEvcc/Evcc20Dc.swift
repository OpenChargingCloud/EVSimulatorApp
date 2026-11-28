import Foundation
import ExiIso20DC
import V2GDispatch

/// The DC hooks: charge-parameter discovery, CableCheck + PreCharge, one charge-loop iteration, and
/// WeldingDetection.
///
/// A port of the C# `Evcc20Dc`. Note that `Processing` here is the **DC module's** enum, not
/// CommonMessages' — the three -20 sets each carry their own copy, which is exactly the duplication
/// ``SessionContext`` exists to manage on the header side.
public class Evcc20Dc: Evcc20Base {

    public override var energyMode: PowerMode { .dc }

    public override func runChargeParameterDiscovery() throws {

        // Asking in kind on the direction axis (see ``Evcc20Base/bidirectionalService``): under a BPT
        // service the EV declares what it can take *and* what it can give back, in the BPT_ subtype.
        // The discharge envelope mirrors the charge one, as in the C# EVCC: this vehicle is symmetric.
        let transferMode: DC_CPDReqEnergyTransferModeType = bidirectionalService
            ? BPT_DC_CPDReqEnergyTransferModeType(
                  eVMaximumChargePower:      Self.rat(5_000, 1),
                  eVMinimumChargePower:      Self.rat(0),
                  eVMaximumChargeCurrent:    Self.rat(200),
                  eVMinimumChargeCurrent:    Self.rat(0),
                  eVMaximumVoltage:          Self.rat(500),
                  eVMinimumVoltage:          Self.rat(50),
                  targetSOC: 80,
                  eVMaximumDischargePower:   Self.discharging(Self.rat(5_000, 1)),
                  eVMinimumDischargePower:   Self.discharging(Self.rat(0)),
                  eVMaximumDischargeCurrent: Self.discharging(Self.rat(200)),
                  eVMinimumDischargeCurrent: Self.discharging(Self.rat(0)))
            : DC_CPDReqEnergyTransferModeType(
                  eVMaximumChargePower:   Self.rat(5_000, 1),
                  eVMinimumChargePower:   Self.rat(0),
                  eVMaximumChargeCurrent: Self.rat(200),
                  eVMinimumChargeCurrent: Self.rat(0),
                  eVMaximumVoltage:       Self.rat(500),
                  eVMinimumVoltage:       Self.rat(50),
                  targetSOC: 80)

        let request = DC_ChargeParameterDiscoveryReq(
            header: sessionCtx.toDcHeader(),
            dC_CPDReqEnergyTransferMode: transferMode)

        let (set, message) = try exchangeRaw(.iso20DC, DCCodec.encode(request))
        let _: DC_ChargeParameterDiscoveryRes = try expect(set, message, .iso20DC)
    }

    public override func runPreChargeSequence() throws {

        let cableGuard = OngoingGuard("DC_CableCheck", limitMillis: ongoingTimeoutMillis)
        while true {
            let (set, message) = try exchangeRaw(.iso20DC,
                DCCodec.encode(DC_CableCheckReq(header: sessionCtx.toDcHeader())))
            let res: DC_CableCheckRes = try expect(set, message, .iso20DC)
            if res.eVSEProcessing == ExiIso20DC.Processing.Finished { break }
            try cableGuard.tick()
            pollDelay(Self.pollIntervalMs)
        }

        let preCharge = DC_PreChargeReq(header: sessionCtx.toDcHeader(),
                                        eVProcessing: ExiIso20DC.Processing.Finished,
                                        eVPresentVoltage: Self.rat(0),
                                        eVTargetVoltage: Self.rat(400))
        let (set, message) = try exchangeRaw(.iso20DC, DCCodec.encode(preCharge))
        let _: DC_PreChargeRes = try expect(set, message, .iso20DC)
    }

    public override func runChargeLoopIteration() throws {

        // Asking in kind, the mirror of [V2G20-1600], on both axes at once: the request's control
        // mode must be the one the session negotiated (Dynamic states what the battery needs and
        // what the car can take, and lets the station choose the setpoint; Scheduled names the
        // setpoint itself), and its direction must be the one the selected service carries.
        let controlMode: CLReqControlModeType
        switch (preferDynamicControlMode, bidirectionalService) {
        case (true, true):
            // The Dynamic discharge triple is *mandatory* in the BPT subtype: a station asked to
            // steer a bidirectional session cannot do it without knowing how far either way.
            controlMode = BPT_Dynamic_DC_CLReqControlModeType(
                departureTime:             departureTime,
                eVTargetEnergyRequest:     Self.rat(30, 3),    // 30 kWh
                eVMaximumEnergyRequest:    Self.rat(60, 3),    // 60 kWh
                eVMinimumEnergyRequest:    Self.rat(10, 3),    // 10 kWh
                eVMaximumChargePower:      Self.rat(50, 3),    // 50 kW
                eVMinimumChargePower:      Self.rat(1,  3),    //  1 kW
                eVMaximumChargeCurrent:    Self.rat(125),
                eVMaximumVoltage:          Self.rat(500),
                eVMinimumVoltage:          Self.rat(200),
                eVMaximumDischargePower:   Self.discharging(Self.rat(50, 3)),    // the charge request mirrored
                eVMinimumDischargePower:   Self.discharging(Self.rat(1,  3)),
                eVMaximumDischargeCurrent: Self.discharging(Self.rat(125)))
        case (true, false):
            controlMode = Dynamic_DC_CLReqControlModeType(
                departureTime:          departureTime,
                eVTargetEnergyRequest:  Self.rat(30, 3),    // 30 kWh
                eVMaximumEnergyRequest: Self.rat(60, 3),    // 60 kWh
                eVMinimumEnergyRequest: Self.rat(10, 3),    // 10 kWh
                eVMaximumChargePower:   Self.rat(50, 3),    // 50 kW
                eVMinimumChargePower:   Self.rat(1,  3),    //  1 kW
                eVMaximumChargeCurrent: Self.rat(125),
                eVMaximumVoltage:       Self.rat(500),
                eVMinimumVoltage:       Self.rat(200))
        case (false, true):
            // Scheduled's limits are all optional, so these two arms differ only in the discharge
            // envelope, which is the whole of what makes the request bidirectional, hence stated.
            controlMode = BPT_Scheduled_DC_CLReqControlModeType(
                eVTargetCurrent:           scheduledBptTargetCurrent,
                eVTargetVoltage:           Self.rat(400),
                eVMaximumDischargePower:   Self.discharging(Self.rat(5_000, 1)),   // 50 kW, the declared envelope
                eVMinimumDischargePower:   Self.discharging(Self.rat(0)),
                eVMaximumDischargeCurrent: Self.discharging(Self.rat(200)))
        case (false, false):
            controlMode = Scheduled_DC_CLReqControlModeType(
                eVTargetCurrent: Self.rat(120),
                eVTargetVoltage: Self.rat(400))
        }

        let request = DC_ChargeLoopReq(
            header: sessionCtx.toDcHeader(),
            meterInfoRequested: false,
            eVPresentVoltage: Self.rat(400),
            cLReqControlMode: controlMode)

        let (set, message) = try exchangeRaw(.iso20DC, DCCodec.encode(request))
        let response: DC_ChargeLoopRes = try expect(set, message, .iso20DC)

        // [V2G20-1477]: the station asks for a service renegotiation through the otherwise
        // absent EVSEStatus. The base acts on it once this iteration is finished and the
        // contactor is open — it cannot see this type, which is why the loop reports it.
        noteRenegotiationRequest(response.eVSEStatus?.eVSENotification == .ServiceRenegotiation)

        // The EV's own voltage — it sent EVPresentVoltage above, and a DC vehicle really does measure
        // that at its own inlet — times the current the station reports. Half-borrowed on purpose:
        // -20 DC gives the vehicle no field for a current it measured itself, and EVTargetCurrent
        // would be a *request* rather than a measurement, and does not exist in Dynamic mode at all.
        meter.sample(volts:   Self.amount(request.eVPresentVoltage),
                     amperes: Self.amount(response.eVSEPresentCurrent))
        if let info = response.meterInfo {
            noteStationReading(chargedWh: info.chargedEnergyReadingWh, dischargedWh: info.bPT_DischargedEnergyReadingWh)
        }

        // [V2G20-1083]: the station may ask the car to sign what this response carried. After the
        // sample, so the station's reading is paired with the car's count of the same iteration.
        try confirmMeteringIfAsked(response)
    }

    /// A RationalNumber as a plain number: value x 10^exponent.
    private static func amount(_ v: ExiIso20DC.RationalNumberType) -> Double {
        Double(v.value) * pow(10, Double(v.exponent))
    }

    public override func runPostChargeSequence() throws {
        let request = DC_WeldingDetectionReq(header: sessionCtx.toDcHeader(),
                                             eVProcessing: ExiIso20DC.Processing.Finished)
        let (set, message) = try exchangeRaw(.iso20DC, DCCodec.encode(request))
        let _: DC_WeldingDetectionRes = try expect(set, message, .iso20DC)
    }

    /// The setpoint of a **Scheduled bidirectional** loop: negative while the car gives energy back
    /// (`scheduledDischargePowerW`), the charging 120 A otherwise. A port of the C#
    /// `Evcc20Dc.ScheduledBptTargetCurrent`: the granted discharge at the loop's 400 V, rounded towards
    /// zero so the power it stands for is never above what the `DischargingSchedule` allows
    /// (`[V2G20-1547]`), and held inside the declared 200 A envelope.
    private var scheduledBptTargetCurrent: ExiIso20DC.RationalNumberType {
        guard let watts = scheduledDischargeW else { return Self.rat(120) }
        return Self.rat(Int16(-min(200, (watts / 400).rounded(.down))))
    }

    /// (value, exponent) as in the C# helper; the generated type takes (exponent, value).
    private static func rat(_ value: Int16, _ exponent: Int8 = 0) -> ExiIso20DC.RationalNumberType {
        ExiIso20DC.RationalNumberType(exponent: exponent, value: value)
    }

    /// A limit on energy flowing from the vehicle, as it goes on the wire: negative. [V2G20-1213] sets
    /// parameters used for discharging negative, for AC and DC BPT alike, as C#'s Discharging does;
    /// EVerest 2026.10.0's EV and station send theirs that way.
    private static func discharging(_ magnitude: ExiIso20DC.RationalNumberType) -> ExiIso20DC.RationalNumberType {
        ExiIso20DC.RationalNumberType(exponent: magnitude.exponent, value: -abs(magnitude.value))
    }
}
