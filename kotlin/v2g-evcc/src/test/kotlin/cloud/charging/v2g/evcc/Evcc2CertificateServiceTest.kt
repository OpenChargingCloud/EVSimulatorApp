package cloud.charging.v2g.evcc

import cloud.charging.v2g.iso2.BodyBaseType
import cloud.charging.v2g.iso2.BodyType
import cloud.charging.v2g.iso2.ChargeServiceType
import cloud.charging.v2g.iso2.EnergyTransferMode
import cloud.charging.v2g.iso2.Iso15118_2Codec
import cloud.charging.v2g.iso2.MessageHeaderType
import cloud.charging.v2g.iso2.ParameterSetType
import cloud.charging.v2g.iso2.ParameterType
import cloud.charging.v2g.iso2.PaymentOption
import cloud.charging.v2g.iso2.PaymentOptionListType
import cloud.charging.v2g.iso2.PaymentServiceSelectionReqType
import cloud.charging.v2g.iso2.ResponseCode
import cloud.charging.v2g.iso2.ServiceCategory
import cloud.charging.v2g.iso2.ServiceDetailReqType
import cloud.charging.v2g.iso2.ServiceDetailResType
import cloud.charging.v2g.iso2.ServiceDiscoveryResType
import cloud.charging.v2g.iso2.ServiceListType
import cloud.charging.v2g.iso2.ServiceParameterListType
import cloud.charging.v2g.iso2.ServiceType
import cloud.charging.v2g.iso2.SessionSetupResType
import cloud.charging.v2g.iso2.SupportedEnergyTransferModeType
import cloud.charging.v2g.iso2.V2G_Message
import cloud.charging.v2g.tp.MessageSet
import java.io.EOFException
import kotlin.test.Test
import kotlin.test.assertContains
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull

/**
 * What this car makes of a station's answer to `ServiceDetailReq` — the Kotlin half of C#'s
 * `Iso2InstallByContractTests`. The recordings are of our own station, which names both parameter sets;
 * these stations number the service 5 and name one set, or none.
 */
class Evcc2CertificateServiceTest {

    private fun res(body: BodyBaseType): ByteArray =
        ScriptedStation.framed(MessageSet.Iso15118_2, Iso15118_2Codec.encode(
            V2G_Message(MessageHeaderType(ByteArray(8) { 0x11 }, notification = null, signature = null), BodyType(body))))

    /** Every request up to the service selection, the last one this script can be asked, and the car. */
    private fun requestsTo(request: Iso2CertInstallOptions, sets: List<Short>, override: Short? = null,
                           payment: List<PaymentOption> = listOf(PaymentOption.Contract, PaymentOption.ExternalPayment),
                           plainTcp: Boolean = false)
        : Pair<List<BodyBaseType>, Evcc2> {

        val discovery = res(ServiceDiscoveryResType(
            ResponseCode.OK,
            PaymentOptionListType(payment),
            ChargeServiceType(1u, serviceName = null, serviceCategory = ServiceCategory.EVCharging,
                              serviceScope = null, freeService = true,
                              supportedEnergyTransferMode = SupportedEnergyTransferModeType(listOf(EnergyTransferMode.AC_three_phase_core))),
            ServiceListType(listOf(ServiceType(5u, serviceName = null, serviceCategory = ServiceCategory.ContractCertificate,
                                               serviceScope = null, freeService = true)))))

        val detail = res(ServiceDetailResType(
            ResponseCode.OK, 5u,
            if (sets.isEmpty()) null
            else ServiceParameterListType(sets.map {
                ParameterSetType(it, listOf(ParameterType("Service", null, null, null, null, null,
                                                          if (it == 1.toShort()) "Installation" else "Update"))) })))

        val setup   = res(SessionSetupResType(ResponseCode.OK_NewSessionEstablished, "DE*ABC*E1", null))
        val station = if (PaymentOption.Contract in payment && !plainTcp)
                          ScriptedStation(ScriptedStation.sapOk(), setup, discovery, detail)
                      else
                          ScriptedStation(ScriptedStation.sapOk(), setup, discovery)

        SapHandshake.runEvccSide(station.stream, ProtocolVariant.Iso15118_2, PowerMode.Ac)
        val evcc = Evcc2(station.stream, PowerMode.Ac, pollDelay = { }).apply {
            certInstallRequest        = request
            certificateParameterSetId = override
            withoutTls                = plainTcp
            if (plainTcp) pnc         = PncMaterial.options
        }
        if (PaymentOption.ExternalPayment in payment)
            assertFailsWith<EOFException> { evcc.run() }
        else
            assertContains(assertFailsWith<SessionAborted> { evcc.run() }.message!!, "no TLS")

        return Pair(station.sessionRequestPayloads()
                        .map { Iso15118_2Codec.decodeAny(it) }
                        .filterIsInstance<V2G_Message>()
                        .mapNotNull { it.body.bodyElement }, evcc)
    }

    private fun List<BodyBaseType>.selection() = filterIsInstance<PaymentServiceSelectionReqType>().single()

    private fun List<BodyBaseType>.selected() =
        selection().selectedServiceList.selectedService.map { it.serviceID to it.parameterSetID }


    /** [V2G2-422], [V2G2-489]: the details come first, for the id this station gave the service. */
    @Test
    fun theServiceIsAskedAboutBeforeItIsSelected() {
        val (requests, evcc) = requestsTo(OemMaterial.iso2Install, listOf(1))
        assertEquals(5u.toUShort(), requests.filterIsInstance<ServiceDetailReqType>().single().serviceID)
        assertEquals(listOf(1u.toUShort() to null, 5u.toUShort() to 1.toShort()), requests.selected())
        assertEquals(listOf<Short>(1), evcc.certificateParameterSetsOffered)
        assertEquals(PaymentOption.Contract, requests.selection().selectedPaymentOption)
    }


    /** [V2G2-496], [V2G2-497]: no contract is asked of a station that does not say it can do that. */
    @Test
    fun aServiceThatDoesNotNameTheSetIsNotSelected() {
        for ((request, sets) in listOf(OemMaterial.iso2Install to listOf<Short>(2),
                                       OemMaterial.iso2Update  to listOf<Short>(1),
                                       OemMaterial.iso2Install to emptyList())) {
            val (requests, evcc) = requestsTo(request, sets)
            assertEquals(listOf(1u.toUShort() to null), requests.selected())
            assertEquals(PaymentOption.ExternalPayment, requests.selection().selectedPaymentOption)
            assertEquals(sets, evcc.certificateParameterSetsOffered)
        }
    }


    /** A run that names the set gets that one, offered or not. */
    @Test
    fun theOverrideIsSelectedWhateverTheStationNames() {
        val (requests, _) = requestsTo(OemMaterial.iso2Update, listOf(1), override = 1)
        assertEquals(listOf(1u.toUShort() to null, 5u.toUShort() to 1.toShort()), requests.selected())
    }


    /** [V2G2-551]: without payment by contract there is no contract to install, and nothing to ask. */
    @Test
    fun aStationThatTakesNoContractIsNotAsked() {
        val (requests, evcc) = requestsTo(OemMaterial.iso2Install, listOf(1), payment = listOf(PaymentOption.ExternalPayment))
        assertEquals(0, requests.filterIsInstance<ServiceDetailReqType>().size)
        assertEquals(listOf(1u.toUShort() to null), requests.selected())
        assertNull(evcc.certificateParameterSetsOffered)
    }


    /** [V2G2-633], [V2G2-635]: over plain TCP this car has a contract, could get another one here, and uses
     *  neither. At a station that takes nothing else it ends the session. */
    @Test
    fun withoutTlsTheCarPaysExternallyWhateverIsOffered() {
        val (requests, _) = requestsTo(OemMaterial.iso2Install, listOf(1), plainTcp = true)
        assertEquals(0, requests.filterIsInstance<ServiceDetailReqType>().size)
        assertEquals(listOf(1u.toUShort() to null), requests.selected())
        assertEquals(PaymentOption.ExternalPayment, requests.selection().selectedPaymentOption)

        val (turnedAway, _) = requestsTo(OemMaterial.iso2Install, listOf(1), payment = listOf(PaymentOption.Contract), plainTcp = true)
        assertEquals(0, turnedAway.filterIsInstance<PaymentServiceSelectionReqType>().size)
    }

}
