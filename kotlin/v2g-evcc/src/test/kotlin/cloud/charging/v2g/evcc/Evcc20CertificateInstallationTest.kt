package cloud.charging.v2g.evcc

import cloud.charging.v2g.iso20.common.Authorization
import cloud.charging.v2g.iso20.common.AuthorizationReq
import cloud.charging.v2g.iso20.common.AuthorizationSetupRes
import cloud.charging.v2g.iso20.common.CertificateChainType
import cloud.charging.v2g.iso20.common.CertificateInstallationReq
import cloud.charging.v2g.iso20.common.CertificateInstallationRes
import cloud.charging.v2g.iso20.common.CommonMessagesCodec
import cloud.charging.v2g.iso20.common.ContractCertificateChainType
import cloud.charging.v2g.iso20.common.EIM_ASResAuthorizationModeType
import cloud.charging.v2g.iso20.common.EcdhCurve
import cloud.charging.v2g.iso20.common.MessageHeaderType
import cloud.charging.v2g.iso20.common.Processing
import cloud.charging.v2g.iso20.common.ResponseCode
import cloud.charging.v2g.iso20.common.SessionSetupRes
import cloud.charging.v2g.iso20.common.SignedInstallationDataType
import cloud.charging.v2g.iso20.common.SubCertificatesType
import cloud.charging.v2g.tp.MessageSet
import java.io.EOFException
import kotlin.test.Test
import kotlin.test.assertContains
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The -20 certificate installation at a station whose contract comes from a backend — the Kotlin half
 * of C#'s `CertificateInstallationPollingTests`. Such a station answers `Ongoing` with filler in the
 * mandatory fields until the backend has delivered, or gives up with a `WARNING_*`. Our own station
 * issues at once, so the recorded session contains neither; the contract below is the one it recorded.
 */
class Evcc20CertificateInstallationTest {

    private val sessionId = ByteArray(8) { 0x22 }

    /** Moves with every header the car writes. */
    private var now = 1_767_225_600_000_000uL
    private val clock = { now++ }

    private fun header() = MessageHeaderType(sessionId, 1_767_225_600_000_000u, null)

    private fun res(msg: Any): ByteArray =
        ScriptedStation.framed(MessageSet.Iso20CommonMessages, CommonMessagesCodec.encodeAny(msg))

    private fun sessionSetup() = res(SessionSetupRes(header(), ResponseCode.OK_NewSessionEstablished, "DE*ABC*E1"))

    private fun authSetup() = res(AuthorizationSetupRes(header(), ResponseCode.OK,
        listOf(Authorization.EIM), certificateInstallationService = true,
        eIM_ASResAuthorizationMode = EIM_ASResAuthorizationModeType(),
        pnC_ASResAuthorizationMode = null))

    private fun filler(code: ResponseCode, processing: Processing) = res(CertificateInstallationRes(
        header(), code, processing,
        cPSCertificateChain = CertificateChainType(ByteArray(0), null),
        signedInstallationData = SignedInstallationDataType("id",
            ContractCertificateChainType(ByteArray(0), SubCertificatesType(listOf(ByteArray(0)))),
            EcdhCurve.SECP521, ByteArray(133), ByteArray(94), null, null),
        remainingContractCertificateChains = 0u))

    private fun waiting() = filler(ResponseCode.OK, Processing.Ongoing)

    /** The contract our own station issued to this car in the recorded session, frame and all. */
    private fun recordedContract(): ByteArray =
        SessionTrace.load("iso20-dc-eim-certinstall").exchanges
            .single { it.request.message == "CertificateInstallationReq" }.response.bytes

    /** Runs the car up to the end of the script, which stops it right after its first AuthorizationReq. */
    private fun run(vararg answers: ByteArray): Pair<Evcc20Dc, List<Any>> {
        val station = ScriptedStation(ScriptedStation.sapOk(), sessionSetup(), authSetup(), *answers)
        SapHandshake.runEvccSide(station.stream, ProtocolVariant.Iso15118_20, PowerMode.Dc)
        val evcc = Evcc20Dc(station.stream, clock, pollDelay = { })
            .apply { certInstallRequest = OemMaterial.iso20Install }
        assertFailsWith<EOFException> { evcc.run() }
        return evcc to station.sessionRequestPayloads().map { CommonMessagesCodec.decodeAny(it) }
    }


    @Test
    fun theCarAsksAgainWhileTheStationIsWaiting() {

        val (evcc, requests) = run(waiting(), waiting(), recordedContract())
        val asked = requests.filterIsInstance<CertificateInstallationReq>()

        assertEquals(3, asked.size)
        assertEquals(3, evcc.certInstallRequests)
        assertEquals(ResponseCode.OK, evcc.certInstallResponseCode)
        assertTrue(evcc.installedContractSignatureOk)
        assertNotNull(evcc.installedContractKey)
        assertTrue(requests.last() is AuthorizationReq)

        // Unaltered ([V2G20-1578]) under a header that still tells the time ([V2G20-1537]).
        for (again in asked.drop(1)) {
            assertContentEquals(asked[0].header.signature!!.signatureValue.value, again.header.signature!!.signatureValue.value)
            assertContentEquals(asked[0].oEMProvisioningCertificateChain.certificate, again.oEMProvisioningCertificateChain.certificate)
        }
        assertTrue(asked.zipWithNext().all { (one, next) -> one.header.timeStamp < next.header.timeStamp })
    }


    @Test
    fun aWarningLeavesTheCarWithoutAContractAndStillAuthorizing() {

        for (code in listOf(ResponseCode.WARNING_NoCertificateAvailable, ResponseCode.WARNING_eMSPUnknown)) {

            val (evcc, requests) = run(waiting(), filler(code, Processing.Finished))

            assertEquals(2, requests.filterIsInstance<CertificateInstallationReq>().size)
            assertEquals(code, evcc.certInstallResponseCode)
            assertNull(evcc.installedContractVerdict)
            assertNull(evcc.installedContractCertificate)
            assertNull(evcc.installedContractKey)
            assertTrue(requests.last() is AuthorizationReq)
        }
    }


    @Test
    fun aStationThatNeverFinishesIsGivenUpOn() {

        val station = ScriptedStation(ScriptedStation.sapOk(), sessionSetup(), authSetup(),
                                      *Array(50) { waiting() })
        SapHandshake.runEvccSide(station.stream, ProtocolVariant.Iso15118_20, PowerMode.Dc)

        val thrown = assertFailsWith<SessionAborted> {
            Evcc20Dc(station.stream, clock, pollDelay = { Thread.sleep(5) }).apply {
                certInstallRequest   = OemMaterial.iso20Install
                ongoingTimeoutMillis = 50
            }.run()
        }

        assertContains(thrown.message!!, "CertificateInstallation")
    }
}
