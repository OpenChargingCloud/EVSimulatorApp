package cloud.charging.v2g.evcc

import java.math.BigInteger
import java.security.PrivateKey

import cloud.charging.v2g.metering.EvMeter
import cloud.charging.v2g.certificates.V2GCertificate
import cloud.charging.v2g.iso2.*
import cloud.charging.v2g.keystore.InMemoryP256Signer
import cloud.charging.v2g.tp.MessageSet

/**
 * The EV's smart-charging verdict over the SASchedule offer: how many tuples were offered, which one
 * the EV chose (lowest average EPriceLevel), and how many ChargingProfile entries it derived from
 * that tuple's PMaxSchedule.
 *
 * The §7.9.2.5 signature fields come from [Iso2TariffCheck]; only [Evcc2.tariffVerifyKey] makes the
 * signature half answerable at all.
 */
data class Iso2TariffResult(
    val tuplesOffered: Int,
    val signaturePresent: Boolean,
    val digestOk: Boolean,
    val signatureOk: Boolean,
    val signatureGrammar: String,
    val chosenTupleId: UByte,
    val profileEntries: Int,
)

/**
 * The vehicle (EVCC) side of an ISO 15118-2 session: it drives the session over an already-connected
 * and already-SAP-negotiated [V2GTPStream]. Each step is one request/response exchange; the poll
 * loops (Authorization, ChargeParameterDiscovery) back off through [pollDelay].
 *
 * A port of the C# `Evcc2`, and checked against it rather than against itself: `Evcc2TraceTest`
 * replays the sessions recorded in `Vectors/Session.iso2-*.trace.json` and requires this
 * implementation to emit byte-identical requests. That corpus is the only reason to believe the two
 * agree — there is no reference EVCC, and a state machine that merely runs to completion has proved
 * nothing about *what* it said.
 *
 * ## Pause and resume
 *
 * Both are here ([V2G2-740]), and a -2 resume is smaller than it sounds: [resumeSessionId] in the
 * opening header and [alreadyChargedWh] off the energy request, and then the whole session runs again
 * exactly as a first visit would. `Session.iso2-ac-eim-pause` and its successor are the pair that pins
 * it — a resumed -20 session, by contrast, skips its entire opening block.
 */
class Evcc2(
    private val stream: V2GTPStream,
    private val mode: PowerMode,
    private val pollDelay: (Long) -> Unit = { Thread.sleep(it) },
) {

    /** How long a phase may keep answering `EVSEProcessing = Ongoing` before the session ends —
     *  60 s, ISO 15118's EVCC ongoing timeout. See [OngoingGuard] for the live run that required it. */
    var ongoingTimeoutMillis: Long = 60_000

    private companion object {
        const val POLL_INTERVAL_MS = 50L
        const val CHARGE_CYCLES    = 3

    }

    private var sessionId = ByteArray(8)   // 0 until SessionSetupRes assigns one

    /** How many request/response exchanges this session ran. */
    var exchanges: Int = 0
        private set

    /**
     * When set, the EV initiates one renegotiation on its own after the first charging-status cycle.
     * Independent of that, the EV always reacts to a station-side `EVSENotification.ReNegotiation`.
     */
    var renegotiate: Boolean = false

    /** How many renegotiation cycles this session ran (own + station-requested). */
    var renegotiations: Int = 0

    /** Skips the DC isolation sequence on the way back from a renegotiation. Off by default, because
     *  the standard has no such exception — it exists for stations that refuse the conformant path,
     *  and mirrors C#'s `RenegotiationSkipsIsolationSequence`. */
    var renegotiationSkipsIsolationSequence: Boolean = false
        private set

    /** How the session ends: Terminate (default) or Pause. */
    var stopMode: ChargingSession = ChargingSession.Terminate

    /**
     * A paused predecessor's session id. When set, the opening `SessionSetupReq` carries it instead
     * of the all-zero id, and the station rejoins the old session rather than assigning a new one
     * ([V2G2-740]).
     *
     * That single field is the whole of a -2 resume on the wire. Everything else runs again — service
     * discovery, payment selection, authorization — which is where -2 and -20 part company: a resumed
     * -20 session repeats none of it. See [Evcc20Base.resumeSessionId].
     */
    var resumeSessionId: ByteArray? = null

    /**
     * What a paused predecessor already charged, so this session asks for the remainder: [V2G2-743]
     * requires a resumed session's `EAmount` to be reduced by the energy already taken.
     *
     * **Read only when there is no [battery], and that is the whole contract.** A pack carried across
     * the pause already holds the better answer — its state of charge moved, so `energyNeededWh` is
     * the remainder by construction — and subtracting this on top would count the same energy twice.
     * A real car cannot be in the second case: its pack does not forget when the cable comes out.
     */
    var alreadyChargedWh: Double = 0.0

    /** Whether this session runs over plain TCP. It is then paid externally and no contract is issued,
     *  whatever this car holds and whatever the station offers ([V2G2-633], [V2G2-635]). The caller has to
     *  say so: what this class is given is a pair of streams, and they do not tell. C# asks the stream. */
    var withoutTls: Boolean = false

    /** Contract credentials. When set and the station offers Contract, the session runs Plug & Charge
     *  instead of external payment. */
    var pnc: PncEvccOptions? = null

    /** Provisioning credentials. When set — and the station advertises the certificate service — the
     *  EVCC selects payment by contract and that service, asks for a contract and pays with that one,
     *  in place of [pnc] if it has both. A station that offers no `Contract` or no such service is asked
     *  for nothing. Null (the default) skips the whole exchange, which is what a car that already holds
     *  a contract does. */
    var certInstallRequest: Iso2CertInstallOptions? = null

    /** The parameter-set id this car names when it selects the certificate service, overriding the
     *  conformant pairing (Installation is set 1, Update is set 2). Null keeps the pairing, which is
     *  what a real car does and what every recorded run used. Present because a station in the field
     *  advertises set 1 alone — see C#'s `Evcc2.CertificateParameterSetId` for the whole story. */
    var certificateParameterSetId: Short? = null

    /** The parameter sets the station named for its certificate service, or null if this car did not
     *  ask: it wants no contract, or was offered no way to pay by one or to have one issued. */
    var certificateParameterSetsOffered: List<Short>? = null
        private set

    /** The contract certificate (DER) the provisioning exchange installed, once one has arrived. */
    var installedContractCertificate: ByteArray? = null
        private set

    /** The unwrapped contract private key, checked against the certificate it arrived with. */
    var installedContractKey: PrivateKey? = null
        private set

    /** The eMAID the operator issued the contract under. */
    var installedEmaid: String? = null
        private set

    /** The full §7.9.2.4.2 verdict over the provisioning response, once one has arrived. */
    var installedContractVerdict: Iso2ContractVerdict? = null
        private set

    /** Whether that response's four-reference signature held — both halves of
     *  [installedContractVerdict], since a response whose digests do not hold is not signed for what
     *  it carries. */
    var installedContractSignatureOk: Boolean = false
        private set

    /** How this session authorized: `"eim"`, or `"pnc-signed"` after a signed AuthorizationReq. */
    var authorizationMode: String = "eim"
        private set

    /**
     * The vehicle's own energy counter — what this EV thinks it took, kept independently of what the
     * station reports (`docs/CONCEPT.md` §4.2/§4.3).
     */
    val meter: EvMeter = EvMeter()

    /**
     * A battery that fills up, and the goal that ends the charge loop. Null — the default — keeps the
     * fixed three iterations every recorded interop run was taken with, which is why it is opt-in
     * here exactly as it is in C#.
     */
    var battery: EvBattery? = null

    /** Why the charge loop ended; null while it has not finished. */
    var batteryStop: ChargeStop? = null
        private set

    /** How many signed MeteringReceiptReq this session sent. Contract only — an EIM station never
     *  asks, so a non-zero count here is also the clearest single sign that PnC really ran. */
    var meteringReceiptsSent: Int = 0
        private set

    /** How many of those signed the previous `MeterInfo`, because the response that asked for the
     *  receipt carried none (see [answerReceiptRequest]). */
    var receiptsOverPreviousMeterInfo: Int = 0
        private set

    /** The last `MeterInfo` the station sent in this session: what a receipt signs when the response
     *  asking for it carries none. */
    private var lastMeterInfo: MeterInfoType? = null

    /** The station's SessionSetup verdict. */
    var sessionSetupCode: ResponseCode? = null
        private set

    /** The smart-charging verdict over the (last) offer; null until ChargeParameterDiscovery ended. */
    var tariff: Iso2TariffResult? = null
        private set

    /**
     * The Mobility Operator's public key, when the app has one. Without it the §7.9.2.5 digest half is
     * still checked and reported; the ECDSA half is not attempted, and [Iso2TariffResult.signatureOk]
     * stays `false` meaning *not established* rather than *failed* — which is why
     * [Iso2TariffResult.signatureGrammar] exists to tell those apart.
     */
    var tariffVerifyKey: java.security.PublicKey? = null

    /**
     * The header of the last response. Kept only for its Signature: the tariff check needs it, and it
     * arrives one layer above the body that [evaluateSchedules] is handed.
     */
    private var lastHeader: MessageHeaderType? = null

    private var chosenTupleId: UByte = 1u
    private var chargingProfile: ChargingProfileType? = null
    private var energyTransferMode: EnergyTransferMode? = null   // chosen from what the station offered
    private var credentials: PncEvccOptions? = null              // what this session pays with: pnc, or the contract installed


    fun run() {

        // Check the credential before opening the session, not four exchanges in: a station that has
        // already assigned a session id and been asked for its payment options should not then be
        // abandoned over something knowable before the first byte.
        pnc?.let { contractEmaid(it.contractCertificate) }

        // ── SETUP ──────────────────────────────────────────────────────────
        resumeSessionId?.let { sessionId = it }   // rejoin: SessionSetupReq carries the paused id

        val setup = send<SessionSetupResType>(
            SessionSetupReqType(byteArrayOf(0xAB.toByte(), 0xCD.toByte(), 0xEF.toByte(), 0x01, 0x02, 0x03)))
        sessionSetupCode = setup.responseCode

        val discovery = send<ServiceDiscoveryResType>(
            ServiceDiscoveryReqType(serviceScope = null, serviceCategory = null))
        energyTransferMode = selectEnergyTransferMode(discovery)

        // The service id is the station's, not a constant. Ours has always been 1 and so has every
        // counterparty's so far, which is exactly why this was a literal until the sweep of
        // 2026-08-03 (the schema makes ChargeService mandatory, so unlike C# there is no null case).
        val chargeServiceId = discovery.chargeService.serviceID

        val provisioning = certInstallRequest
        val certificateService = provisioning?.let { askForCertificateService(it, discovery) }

        // Plug & Charge only if we have credentials, or can get them here, AND the station offers it;
        // otherwise EIM.
        credentials = pnc
        val paymentOption = selectPaymentOption(discovery, canProvision = certificateService != null)
        val contract = paymentOption == PaymentOption.Contract

        val selected = mutableListOf(SelectedServiceType(chargeServiceId, parameterSetID = null))
        if (certificateService != null)
            selected += certificateService

        send<PaymentServiceSelectionResType>(PaymentServiceSelectionReqType(
            paymentOption,
            SelectedServiceListType(selected)))

        if (certificateService != null && provisioning != null)
            runCertificateProvisioning(provisioning)

        // ── AUTH (poll until authorised) ───────────────────────────────────
        // Contract: PaymentDetails first (chain in, GenChallenge out), then a signed AuthorizationReq
        // echoing the challenge. Signed once — the challenge does not change across polls.
        var authRequest = AuthorizationReqType(id = null, genChallenge = null)
        var authSignature: SignatureType? = null

        if (contract) {
            // Read once into a local: Kotlin will not smart-cast a mutable property across the calls below.
            val paying = credentials
                ?: throw SessionAborted("contract provisioning: no contract to pay with came of it.")

            val details = send<PaymentDetailsResType>(PaymentDetailsReqType(
                eMAID = contractEmaid(paying.contractCertificate),
                contractSignatureCertChain = CertificateChainType(
                    id = null,
                    certificate = paying.contractCertificate,
                    // Absent rather than empty: the element holds at least one certificate.
                    subCertificates = if (paying.subCertificates.isEmpty()) null
                                      else SubCertificatesType(paying.subCertificates))))

            authRequest = AuthorizationReqType(id = "id1", genChallenge = details.genChallenge)
            authSignature = XmlDsigInterop.sign2(
                "id1", Iso15118_2Codec.encodeFragment_AuthorizationReq(authRequest), paying.contractKey)
            authorizationMode = "pnc-signed"
        }

        val authGuard = OngoingGuard("Authorization", ongoingTimeoutMillis)
        while (send<AuthorizationResType>(authRequest, authSignature).eVSEProcessing != EVSEProcessing.Finished) {
            authGuard.tick()
            pollDelay(POLL_INTERVAL_MS)
        }

        // ── CHARGE PARAMETERS (+ DC cable check / pre-charge) ──────────────
        runChargeParameterDiscovery()

        if (mode == PowerMode.Dc)
            runDcIsolationSequence()

        // ── CHARGE ─────────────────────────────────────────────────────────
        send<PowerDeliveryResType>(powerDelivery(ChargeProgress.Start))

        var renegotiated = false
        // Three iterations stand in for a session when there is no battery; with one, the loop ends
        // when the car is done. Same rule as C#, and the same reason it is opt-in: every recorded run
        // was taken at three.
        var cycle = 0
        while (if (battery == null) cycle < CHARGE_CYCLES else batteryStop == null) {

            val energyBefore = meter.energy

            // A Contract station may demand a receipt in its status response — answer with a signed
            // MeteringReceiptReq echoing its MeterInfo, as a real EV does, or the last one it sent when
            // this response carries none (answerReceiptRequest).
            val notification =
                if (mode == PowerMode.Dc) {
                    val demand = currentDemand()
                    val res = send<CurrentDemandResType>(demand)

                    // The EV's own view, from the EV's own request: ISO 15118-2 gives a DC vehicle no
                    // field for a *measured* inlet power, so what it asked for is the closest thing it
                    // owns — and taking the station's EVSEPresent* would make this counter an echo of
                    // the very number it exists to be compared against.
                    meter.sample(watts(demand.eVTargetVoltage, demand.eVTargetCurrent))

                    if (res.receiptRequired == true)
                        answerReceiptRequest(res.meterInfo, res.sAScheduleTupleID, "CurrentDemandRes")
                    else if (res.meterInfo != null)
                        lastMeterInfo = res.meterInfo
                    res.dC_EVSEStatus.eVSENotification
                } else {
                    val res = send<ChargingStatusResType>(ChargingStatusReqType())

                    // AC carries no power in either direction, so the EV's own view is the profile it
                    // committed to in PowerDeliveryReq — derived by the EV itself from the tuple it
                    // chose, and validated by the station against its own PMax.
                    meter.sample(committedPowerW())

                    if (res.receiptRequired == true)
                        answerReceiptRequest(res.meterInfo, res.sAScheduleTupleID, "ChargingStatusRes")
                    else if (res.meterInfo != null)
                        lastMeterInfo = res.meterInfo
                    res.aC_EVSEStatus.eVSENotification
                }

            // Renegotiation ([V2G2-841]) — reactive (the station notified) or proactive (once):
            // PowerDelivery(Renegotiate) → fresh ChargeParameterDiscovery → PowerDelivery(Start).
            if (!renegotiated && (notification == EVSENotification.ReNegotiation || renegotiate)) {
                renegotiated = true
                renegotiations++
                send<PowerDeliveryResType>(powerDelivery(ChargeProgress.Renegotiate))
                runChargeParameterDiscovery()

                // DC returns through the isolation sequence, exactly as it did on the way in: the
                // station's state table admits CableCheckReq after ChargeParameterDiscoveryReq and
                // nothing else ([V2G2-565], [V2G2-582]), with no renegotiation exception. The C# car
                // learned this on 2026-08-15, against a station that refused the shortcut; this port
                // went straight to PowerDelivery(Start) until the recording said otherwise.
                if (mode == PowerMode.Dc && !renegotiationSkipsIsolationSequence)
                    runDcIsolationSequence()

                send<PowerDeliveryResType>(powerDelivery(ChargeProgress.Start))
            }

            battery?.let { pack ->
                pack.add(meter.energy - energyBefore)
                val stop = pack.stop
                if (stop != ChargeStop.Running) batteryStop = stop
            }

            pollDelay(POLL_INTERVAL_MS)
            cycle++
        }

        send<PowerDeliveryResType>(powerDelivery(ChargeProgress.Stop))

        // ── STOP ───────────────────────────────────────────────────────────
        if (mode == PowerMode.Dc)
            send<WeldingDetectionResType>(WeldingDetectionReqType(evStatus()))

        send<SessionStopResType>(SessionStopReqType(stopMode))
    }


    /**
     * Runs the -2 contract-provisioning exchange (§7.9.2.4): sends the signed request — the OEM
     * provisioning certificate for an installation, the expiring contract for an update, signed over
     * its own message fragment in the Josev interop form — then judges the four-reference response
     * signature and ECDH-unwraps the issued contract private key.
     *
     * The verdict this reaches is checked by `Contract.provisioning.vectors.json` and not by the
     * recorded session, for the reason [Iso2ContractCheck] gives: it never travels. What the recording
     * pins is *where in the session this sits* — after service selection, before PaymentDetails —
     * which no corpus of frames can state.
     */
    private fun runCertificateProvisioning(options: Iso2CertInstallOptions) {

        // -2 has the EV name the roots it trusts, so the operator can pick a chain the car can build.
        // Ours names the one dev root this stack uses; a real car lists what it was built with.
        val roots = ListOfRootCertificateIDsType(listOf(X509IssuerSerialType("CN=V2GRootCA (dev)", BigInteger.ONE)))

        val request: BodyBaseType
        val signature: SignatureType

        if (options.action == Iso2CertificateAction.Update) {
            val emaid = options.emaid
                ?: throw SessionAborted("CertificateUpdateReq: the eMAID of the expiring contract is required.")
            val update = CertificateUpdateReqType(
                id = "id1",
                contractSignatureCertChain = CertificateChainType(
                    id = null,
                    certificate = options.certificate,
                    subCertificates = if (options.subCertificates.isEmpty()) null
                                      else SubCertificatesType(options.subCertificates)),
                eMAID = emaid,
                listOfRootCertificateIDs = roots)
            signature = XmlDsigInterop.sign2(
                "id1", Iso15118_2Codec.encodeFragment_CertificateUpdateReq(update), options.signKey)
            request = update
        } else {
            val install = CertificateInstallationReqType("id1", options.certificate, roots)
            signature = XmlDsigInterop.sign2(
                "id1", Iso15118_2Codec.encodeFragment_CertificateInstallationReq(install), options.signKey)
            request = install
        }

        // The two responses carry the same fields in the same order, bar the update's trailing
        // RetryCounter, so everything after this point is common.
        val response: BodyBaseType =
            if (options.action == Iso2CertificateAction.Update) send<CertificateUpdateResType>(request, signature)
            else                                                send<CertificateInstallationResType>(request, signature)

        val payload = Iso2ContractCheck.unpack(response)
            ?: throw SessionAborted("contract provisioning: unexpected response ${response::class.simpleName}.")

        val verdict = Iso2ContractCheck.evaluate(response, lastHeader?.signature)
        installedContractVerdict     = verdict
        installedContractSignatureOk = verdict.digestOk && verdict.signatureOk

        installedContractCertificate = payload.contractChain.certificate
        installedEmaid               = payload.emaid.value

        val recovered = ContractProvisioning2.recoverContractKey(
            options.keyAgreement, payload.dhPublicKey.value, payload.encryptedKey.value)

        // CBC authenticates nothing, so an unwrap always "succeeds". The check that it succeeded with
        // the right key is that the key belongs to the certificate it arrived with — without this a
        // car would carry on and only find out at its next AuthorizationReq, one session later.
        val issuedKey = publicKeyOf(payload.contractChain.certificate)
        if (issuedKey == null || !ContractProvisioning2.matches(recovered, issuedKey))
            throw SessionAborted(
                "contract provisioning: the unwrapped key does not belong to the issued certificate.")

        installedContractKey = recovered

        // What the operator did not sign is discarded ([V2G2-896], [V2G2-891]). A car that came with a
        // contract still has that one. The verdict stays readable either way.
        if (installedContractSignatureOk)
            credentials = PncEvccOptions(
                contractCertificate = payload.contractChain.certificate,
                subCertificates     = payload.contractChain.subCertificates?.certificate ?: emptyList(),
                contractKey         = InMemoryP256Signer(recovered, publicKeyDer = issuedKey.encoded))
        else if (credentials == null)
            throw SessionAborted(
                "contract provisioning: the signature over the issued contract does not hold, and the car " +
                "has no other contract to pay with.")
    }

    /**
     * Answer a status response that set `ReceiptRequired = true`: `[V2G2-790]` (DC) and `[V2G2-408]`
     * (AC) make the `MeteringReceiptReq` unconditional from then on. A port of the C#
     * `Evcc2.AnswerReceiptRequest` (stack `8e6fd3e`).
     *
     * **The receipt is owed even when the response carries no `MeterInfo`.** Neither requirement
     * conditions it on one, and EVerest 2026.10.0 asks without a fresh record (its
     * `meter_info_is_used` flag is one-shot). A car that skips the receipt then is answered
     * `FAILED_SequenceError` at its next `PowerDeliveryReq`, and the standard sides with the station.
     * What the car signs then is the last `MeterInfo` it received in this session: the latest reading
     * the station has stated.
     *
     * Two cases are a session the car cannot continue correctly, and it says so rather than skipping:
     * no `MeterInfo` at all yet (the request's `MeterInfo` is mandatory), and `ReceiptRequired = true`
     * in an EIM session, which `[V2G2-1024]` forbids and which leaves the car without a key.
     */
    private fun answerReceiptRequest(fresh: MeterInfoType?, saScheduleTupleId: UByte?, response: String) {

        if (credentials == null)
            throw SessionAborted(
                "$response: ReceiptRequired = true in an EIM session. [V2G2-1024] requires FALSE there, and " +
                "without a contract key this car has nothing to sign a MeteringReceiptReq with.")

        val meterInfo = fresh ?: lastMeterInfo
            ?: throw SessionAborted(
                "$response: ReceiptRequired = true, but the station has sent no MeterInfo in this session. " +
                "[V2G2-790]/[V2G2-408] require a MeteringReceiptReq, whose MeterInfo is mandatory, and " +
                "there is no record to sign.")

        if (fresh == null)
            receiptsOverPreviousMeterInfo++

        lastMeterInfo = meterInfo
        sendMeteringReceipt(meterInfo, saScheduleTupleId)
    }

    /** Signs and sends one MeteringReceiptReq for the station's MeterInfo. */
    private fun sendMeteringReceipt(meterInfo: MeterInfoType, saScheduleTupleId: UByte?) {

        val receipt   = MeteringReceiptReqType("id2", sessionId, saScheduleTupleId, meterInfo)
        val signature = XmlDsigInterop.sign2(
            "id2", Iso15118_2Codec.encodeFragment_MeteringReceiptReq(receipt), credentials!!.contractKey)

        send<MeteringReceiptResType>(receipt, signature)
        meteringReceiptsSent++
    }


    /**
     * The eMAID for PaymentDetails — the contract certificate's Common Name, checked against the one
     * rule the schema states.
     *
     * ISO 15118-2 constrains `eMAIDType` to 14–15 characters (`V2G_CI_MsgDataTypes.xsd`), and that is
     * checked because it was checked nowhere: the generated codec does not apply string-length
     * facets, so a 19-character CN travelled in this repository's own recorded PnC session, accepted
     * by all three back ends. It is a **-2** rule — ISO 15118-20 never sends the eMAID from the
     * certificate — so it lives here and not on [PncEvccOptions].
     *
     * The reading itself is [V2GCertificate]'s job, not this file's. It used to parse the RFC 2253
     * subject by hand here; one reader for the whole app is the point of `v2g-certificates`.
     */
    private fun contractEmaid(certificateDer: ByteArray): String {

        val certificate = V2GCertificate(certificateDer)

        return certificate.emaid ?: throw SessionAborted(
            certificate.commonName?.let {
                "the contract certificate's Common Name \"$it\" is ${it.length} characters; " +
                "ISO 15118-2 allows an eMAID of 14 or 15, so this credential cannot authorize a -2 " +
                "Plug & Charge session."
            } ?: "the contract certificate has no Common Name, so there is no eMAID to send.")
    }


    /** Polls ChargeParameterDiscovery until Finished, then evaluates the offer. Runs again after a
     *  renegotiation, because the offer may have changed. Deadline-guarded like the other Ongoing
     *  poll loops — this one had quietly missed the ongoing-deadline port. */
    /**
     * The DC isolation sequence: CableCheck until the station says Finished, then one PreCharge.
     *
     * Extracted because it is reached from two places — once on the way in, and once on the way back
     * from a renegotiation. It used to exist only at the first, which is how this port sent
     * `PowerDelivery(Start)` where the recording sends `CableCheckReq`.
     */
    private fun runDcIsolationSequence() {
        val cableGuard = OngoingGuard("CableCheck", ongoingTimeoutMillis)
        while (send<CableCheckResType>(CableCheckReqType(evStatus())).eVSEProcessing != EVSEProcessing.Finished) {
            cableGuard.tick()
            pollDelay(POLL_INTERVAL_MS)
        }
        send<PreChargeResType>(PreChargeReqType(evStatus(),
            eVTargetVoltage = volt(400), eVTargetCurrent = amp(2)))
    }

    private fun runChargeParameterDiscovery() {
        var response: ChargeParameterDiscoveryResType
        val guard = OngoingGuard("ChargeParameterDiscovery", ongoingTimeoutMillis)
        while (true) {
            response = send(chargeParameterDiscovery())
            if (response.eVSEProcessing == EVSEProcessing.Finished) break
            guard.tick()
            pollDelay(POLL_INTERVAL_MS)
        }
        evaluateSchedules(response)
    }


    /**
     * The EV-side smart-charging step: choose the tuple with the lowest average EPriceLevel, and
     * shape the ChargingProfile to that tuple's PMaxSchedule entry for entry — this simulated EV can
     * always draw PMax, where a weaker one would cap at its own limit.
     *
     * Both outputs travel in the next `PowerDeliveryReq(Start)`, so this is not bookkeeping: get the
     * tuple choice or the profile wrong and the trace diverges at that message.
     */
    private fun evaluateSchedules(response: ChargeParameterDiscoveryResType) {

        val offer = response.sASchedules as? SAScheduleListType
        if (offer == null || offer.sAScheduleTuple.isEmpty()) {
            // No offer. [V2G2-905] makes this a station bug, EVSEProcessing games aside.
            tariff = null
            chosenTupleId = 1u
            chargingProfile = null
            return
        }

        // Lowest average EPriceLevel; tariff-less tuples rank last, ties keep the offer's order.
        val chosen = offer.sAScheduleTuple.minByOrNull(::averagePriceLevel)!!
        chosenTupleId = chosen.sAScheduleTupleID

        val profile = ChargingProfileType(chosen.pMaxSchedule.pMaxScheduleEntry.map { entry ->
            ProfileEntryType(
                chargingProfileEntryStart = (entry.timeInterval as? RelativeTimeIntervalType)?.start ?: 0u,
                chargingProfileEntryMaxPower = entry.pMax,
                chargingProfileEntryMaxNumberOfPhasesInUse = null)
        })
        chargingProfile = profile

        val verdict = Iso2TariffCheck.evaluate(offer, lastHeader?.signature, tariffVerifyKey)

        tariff = Iso2TariffResult(
            tuplesOffered    = offer.sAScheduleTuple.size,
            signaturePresent = verdict.signaturePresent,
            digestOk         = verdict.digestOk,
            signatureOk      = verdict.signatureOk,
            signatureGrammar = verdict.signatureGrammar,
            chosenTupleId    = chosenTupleId,
            profileEntries   = profile.profileEntry.size)
    }

    private fun averagePriceLevel(tuple: SAScheduleTupleType): Double {
        val entries = tuple.salesTariff?.salesTariffEntry ?: return Double.MAX_VALUE
        if (entries.isEmpty()) return Double.MAX_VALUE
        return entries.map { (it.ePriceLevel ?: UByte.MAX_VALUE).toDouble() }.average()
    }


    private inline fun <reified T : BodyBaseType> send(requestBody: BodyBaseType,
                                                       signature: SignatureType? = null): T {

        val header  = MessageHeaderType(sessionId, notification = null, signature = signature)
        val request = V2G_Message(header, BodyType(requestBody))

        stream.writeFrame(MessageSet.Iso15118_2, Iso15118_2Codec.encode(request))

        val (set, message) = stream.readFrame()
        if (set != MessageSet.Iso15118_2 || message !is V2G_Message)
            throw SessionAborted("expected an ISO 15118-2 reply, got $set.")

        val body = message.body.bodyElement
        if (body != null) refuseOnFailure(body)

        exchanges++
        sessionId  = message.header.sessionID   // adopt the station-assigned session id
        lastHeader = message.header             // for its Signature; see the property

        if (body !is T)
            throw SessionAborted(
                "expected a ${T::class.simpleName}, got ${body?.let { it::class.simpleName } ?: "an empty body"}.")

        return body
    }


    /**
     * Ends the session when the station answers with a code from the `FAILED` family.
     *
     * The -2 half of the gap eVDriveFlow exposed in the -20 EVCC on 2026-08-01
     * (`../../docs/interop-runs/2026-08-01-edf-iso20-dc-notls/`, finding 3). Same
     * hole, and invisible for the same reason: our own SECC never answers FAILED, so the trace corpus —
     * this port's whole oracle — contains no such response.
     *
     * **Why reflection rather than a `when` over the types.** ISO 15118-2 has no common response base;
     * every `*ResType` declares its own `responseCode`. A `when` would be fail-open — the branch nobody
     * wrote, or the message added later, goes unchecked, which is the failure this exists to end. The
     * getter is read by name, which covers every response type there is and will be; the C# side
     * enumerates its generated assembly to prove the property is universal
     * (`Evcc2FailureHandlingTests.EveryResponseTypeIsCheckable`), and all three back ends are emitted
     * from the same schema plan.
     *
     * -2 has only two families: four `OK*` values and then `FAILED` onwards, with no `WARNING` — unlike
     * -20.
     */
    internal fun refuseOnFailure(body: BodyBaseType) {

        val code = try {
            body.javaClass.getMethod("getResponseCode").invoke(body) as? ResponseCode
        } catch (_: NoSuchMethodException) {
            null
        }

        if (code != null && code.ordinal >= ResponseCode.FAILED.ordinal)
            throw SessionAborted(
                "the station answered ${body::class.simpleName} with ${code.name}; the session ends here.")

    }


    /**
     * The energy transfer mode to request, chosen from the ones the station advertised in
     * `ServiceDiscoveryRes`'s ChargeService rather than assumed.
     *
     * This used to be hard-coded — `DC_extended` for DC, `AC_three_phase_core` for AC — and it
     * worked against every station this stack had met, because every one of them offered exactly
     * what we happened to name. EVerest's AC SIL configuration does not: it advertises single-phase,
     * answers a three-phase request with `FAILED_WrongEnergyTransferMode`, and is right to
     * (`docs/interop-runs/2026-08-03-everest-ac/`). The trace corpus could not show the difference,
     * because our own SECC offers exactly the mode the constant named — the ports' whole blind spot,
     * one layer along.
     *
     * Preference within our own power mode is best-first — three-phase over single-phase, extended
     * over core — and a station that offers nothing in our mode is refused with the offer named.
     */
    private fun selectEnergyTransferMode(discovery: ServiceDiscoveryResType): EnergyTransferMode {

        val offered = discovery.chargeService.supportedEnergyTransferMode.energyTransferMode

        val preferred =
            if (mode == PowerMode.Dc)
                listOf(EnergyTransferMode.DC_extended, EnergyTransferMode.DC_core,
                       EnergyTransferMode.DC_combo_core, EnergyTransferMode.DC_unique)
            else
                listOf(EnergyTransferMode.AC_three_phase_core, EnergyTransferMode.AC_single_phase_core)

        preferred.firstOrNull { it in offered }?.let { return it }

        // Nothing in our power mode. Say what was offered: it is the one line that turns "the
        // station refused" into "the station is a DC charger and we are an AC car".
        throw SessionAborted(
            "ServiceDiscovery: the station offers no ${if (mode == PowerMode.Dc) "DC" else "AC"} " +
            "energy transfer mode (offered: " +
            (if (offered.isEmpty()) "none" else offered.joinToString(", ")) + ").")
    }


    /**
     * The certificate service as this car is going to select it, or null if it is to do without.
     *
     * Contract provisioning is a value-added service in -2: it is found in the station's ServiceList,
     * where -20 needs only a flag in AuthorizationSetupRes. What it does is in its parameter sets, 1 to
     * install and 2 to update, and the station has to be asked for them before one can be selected
     * ([V2G2-422], [V2G2-489], [V2G2-432]). A station that does not name the set is not asked for the
     * contract ([V2G2-496], [V2G2-497]). Until 2026-12-31 this car took the set for granted.
     *
     * Only a session that pays by contract installs one, so without that option there is nothing to ask:
     * after an external payment the next request is AuthorizationReq ([V2G2-551]). Without TLS the option
     * is not this car's to take, so there is nothing to ask there either.
     */
    private fun askForCertificateService(request: Iso2CertInstallOptions,
                                         discovery: ServiceDiscoveryResType): SelectedServiceType? {

        if (withoutTls || PaymentOption.Contract !in discovery.paymentOptionList.paymentOption)
            return null

        val service = discovery.serviceList?.service?.firstOrNull {
            it.serviceCategory == ServiceCategory.ContractCertificate
        } ?: return null

        val details = send<ServiceDetailResType>(ServiceDetailReqType(service.serviceID))
        val offered = details.serviceParameterList?.parameterSet.orEmpty().map { it.parameterSetID }
        certificateParameterSetsOffered = offered

        certificateParameterSetId?.let { return SelectedServiceType(service.serviceID, it) }

        val wanted: Short = if (request.action == Iso2CertificateAction.Update) 2 else 1
        return if (wanted in offered) SelectedServiceType(service.serviceID, wanted) else null

    }


    /**
     * How this car is going to pay: by contract when it has one, or can get one here, and the station
     * takes it over TLS, else by external payment — and only by what is on offer.
     *
     * External payment used to be the answer whenever it was not a contract, offered or not. A station
     * that resumes a paused contract session offers `Contract` alone ([V2G2-741]), and so does one set
     * up that way; EVerest answered `FAILED_PaymentSelectionInvalid`, rightly (2026-12-29).
     *
     * A car that is about to install its first contract chooses `Contract` as well. Until 2026-12-31 it
     * chose external payment and asked all the same, which [V2G2-551] has no room for.
     */
    private fun selectPaymentOption(discovery: ServiceDiscoveryResType, canProvision: Boolean): PaymentOption {

        val offered = discovery.paymentOptionList.paymentOption

        if (!withoutTls && (pnc != null || canProvision) && PaymentOption.Contract in offered)
            return PaymentOption.Contract

        if (PaymentOption.ExternalPayment in offered)
            return PaymentOption.ExternalPayment

        val has = when {
            pnc == null -> "no contract"
            withoutTls  -> "a contract, but no TLS to use it over"
            else        -> "a contract"
        }

        throw SessionAborted(
            "ServiceDiscovery: the station offers no payment option this car can use (offered: " +
            (if (offered.isEmpty()) "none" else offered.joinToString(", ")) +
            "; the car has $has).")
    }


    // ── request builders ──────────────────────────────────────────────────

    /** Start carries the smart-charging outcome — the chosen tuple and the PMax-shaped profile;
     *  Renegotiate/Stop reference the tuple without a profile. */
    private fun powerDelivery(progress: ChargeProgress) =
        PowerDeliveryReqType(
            chargeProgress = progress,
            sAScheduleTupleID = chosenTupleId,
            chargingProfile = if (progress == ChargeProgress.Start) chargingProfile else null,
            eVPowerDeliveryParameter = null)

    private fun chargeParameterDiscovery(): ChargeParameterDiscoveryReqType {
        val transferMode = energyTransferMode
            ?: throw IllegalStateException("ChargeParameterDiscovery before ServiceDiscovery")
        return if (mode == PowerMode.Dc)
            ChargeParameterDiscoveryReqType(null, transferMode,
                DC_EVChargeParameterType(
                    departureTime = null, dC_EVStatus = evStatus(),
                    eVMaximumCurrentLimit = amp(200), eVMaximumPowerLimit = null,
                    eVMaximumVoltageLimit = volt(500),
                    // Both optional and both absent until there is a pack to describe. -2 DC is the
                    // one place a car states its capacity outright, which is what a station needs to
                    // turn "40 kWh wanted" into a schedule rather than a number.
                    eVEnergyCapacity = battery?.let { wattHours(it.capacityWh) },
                    eVEnergyRequest  = battery?.let { wattHours(it.energyNeededWh) },
                    fullSOC = 100, bulkSOC = 80))
        else
            ChargeParameterDiscoveryReqType(null, transferMode,
                AC_EVChargeParameterType(
                    departureTime = null,
                    // EAmount is -2 AC's only energy field, and it is the request: how much this
                    // session wants, not what the pack holds. 22 kWh when nothing asked — less what a
                    // paused predecessor already charged, which is [V2G2-743] and is why the fallback
                    // is not a constant. With a pack there is nothing to subtract: charging moved its
                    // state of charge, so energyNeededWh is already the remainder.
                    eAmount = battery?.let { wattHours(it.energyNeededWh) }
                        ?: wattHours(maxOf(0.0, 22_000 - alreadyChargedWh)),
                    eVMaxVoltage = volt(400), eVMaxCurrent = amp(32), eVMinCurrent = amp(6)))
    }

    /**
     * Watt-hours as a -2 physical value, rounded to the whole watt-hour the wire and the meter both
     * count in, and scaled to whatever multiplier makes it fit the `xs:short` the field is — a 60 kWh
     * pack does not fit one otherwise.
     *
     * A local port of C#'s `PhysicalValue.Of`, which is the only caller's worth of it these ports
     * need: everything else on this side of the wire is a constant small enough to write out. C#'s
     * *negative* multipliers are not here either, and cannot be reached — the rounding above clears
     * the fractional part they exist for.
     */
    private fun wattHours(wattHours: Double): PhysicalValueType {
        // Half-to-even, matching C#'s bare Math.Round — the meter's own rule is away-from-zero, and
        // the two part company on exactly the .5 case.
        val amount = Math.rint(wattHours)
        var multiplier = 0
        var scaled = amount
        while (multiplier < 3 && (scaled > Short.MAX_VALUE || scaled < Short.MIN_VALUE)) {
            multiplier++
            scaled = amount / Math.pow(10.0, multiplier.toDouble())
        }
        require(scaled <= Short.MAX_VALUE && scaled >= Short.MIN_VALUE) {
            "PhysicalValue $amount does not fit a multiplier in [-3, 3] (|value| would exceed ${Short.MAX_VALUE})."
        }
        return PhysicalValueType(multiplier.toByte(), UnitSymbol.Wh, Math.rint(scaled).toInt().toShort())
    }

    private fun currentDemand() =
        CurrentDemandReqType(
            dC_EVStatus = evStatus(), eVTargetCurrent = amp(120),
            eVMaximumVoltageLimit = null, eVMaximumCurrentLimit = null, eVMaximumPowerLimit = null,
            bulkChargingComplete = null, chargingComplete = false,
            remainingTimeToFullSoC = null, remainingTimeToBulkSoC = null,
            eVTargetVoltage = volt(400))

    /**
     * The power this EV committed to in its ChargingProfile — its own view of an AC session, since
     * -2 puts no power on the wire in either direction.
     *
     * The first entry, because the later ones start at offsets a three-iteration charge loop never
     * reaches. Zero without a profile: a session that never agreed one has no committed power to
     * count, and inventing one would put a number on screen that nothing in the session supports.
     */
    private fun committedPowerW(): Double =
        chargingProfile?.profileEntry?.firstOrNull()?.chargingProfileEntryMaxPower?.let(::amount) ?: 0.0

    /** A PhysicalValue as a plain number: value x 10^multiplier. */
    private fun amount(v: PhysicalValueType): Double = v.value.toDouble() * Math.pow(10.0, v.multiplier.toDouble())

    private fun watts(volts: PhysicalValueType, amperes: PhysicalValueType): Double =
        amount(volts) * amount(amperes)

    /**
     * The DC status this car repeats in every request of the DC sequence — and, with a pack, the one
     * field in -2 that *moves* during a session: `EVRESSSOC` is the present state of charge, so a
     * station watching it sees the battery fill.
     *
     * A flat 50 % without one, which is what a car with no pack still sends. Worth naming because it
     * is the only per-iteration reading -2 asks the vehicle for: -2 gives a DC car no field for a
     * measured power, so this percentage is the whole of what the station learns about the vehicle's
     * own state while charging.
     */
    private fun evStatus() = DC_EVStatusType(
        eVReady     = true,
        eVErrorCode = DC_EVErrorCode.NO_ERROR,
        eVRESSSOC   = battery?.let { Math.rint(it.soC).coerceIn(0.0, 100.0).toInt().toByte() } ?: 50)
    private fun volt(v: Short) = PhysicalValueType(0, UnitSymbol.V, v)
    private fun amp(a: Short)  = PhysicalValueType(0, UnitSymbol.A, a)
}
