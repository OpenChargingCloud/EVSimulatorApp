import XCTest
import ExiIso2
import V2GDispatch
@testable import V2GEvcc

/// What this car makes of a station's answer to `ServiceDetailReq` — the Swift half of C#'s
/// `Iso2InstallByContractTests`. The recordings are of our own station, which names both parameter
/// sets; these stations number the service 5 and name one set, or none.
final class Evcc2CertificateServiceTests: XCTestCase {

    private func res(_ body: BodyBaseType) -> [UInt8] {
        ScriptedStation.framed(.iso15118_2, Iso15118_2Codec.encode(
            V2G_Message(header: MessageHeaderType(sessionID: [UInt8](repeating: 0x11, count: 8)),
                        body: BodyType(bodyElement: body))))
    }

    /// Every request up to the service selection, the last one this script can be asked, and the car.
    private func requestsTo(_ request: Iso2CertInstallOptions, _ sets: [Int16], override named: Int16? = nil,
                            payment: [PaymentOption] = [.Contract, .ExternalPayment],
                            plainTcp: Bool = false) throws -> ([BodyBaseType], Evcc2) {

        let discovery = res(ServiceDiscoveryResType(
            responseCode: .OK,
            paymentOptionList: PaymentOptionListType(paymentOption: payment),
            chargeService: ChargeServiceType(
                serviceID: 1, serviceCategory: .EVCharging, freeService: true,
                supportedEnergyTransferMode: SupportedEnergyTransferModeType(energyTransferMode: [.AC_three_phase_core])),
            serviceList: ServiceListType(service: [
                ServiceType(serviceID: 5, serviceCategory: .ContractCertificate, freeService: true)])))

        let parameterSets = sets.map { id in
            ParameterSetType(parameterSetID: id, parameter: [
                ParameterType(name: "Service", stringValue: id == 1 ? "Installation" : "Update")])
        }
        let detail = res(ServiceDetailResType(
            responseCode: .OK, serviceID: 5,
            serviceParameterList: parameterSets.isEmpty ? nil : ServiceParameterListType(parameterSet: parameterSets)))

        var script = [ScriptedStation.sapOk(),
                      res(SessionSetupResType(responseCode: .OK_NewSessionEstablished, eVSEID: "DE*ABC*E1")),
                      discovery]
        if payment.contains(.Contract) && !plainTcp { script.append(detail) }
        let station = ScriptedStation(script)

        try SapHandshake.runEvccSide(station.stream, .iso15118_2, .ac)
        let evcc = Evcc2(station.stream, .ac)
        evcc.certInstallRequest        = request
        evcc.certificateParameterSetId = named
        evcc.withoutTls                = plainTcp
        if plainTcp { evcc.pnc         = try PncMaterial.options }
        let ending = payment.contains(.ExternalPayment) ? "connection closed" : "no TLS"
        XCTAssertThrowsError(try evcc.run()) { error in
            XCTAssertTrue(String(describing: error).contains(ending), String(describing: error))
        }

        let bodies = try station.sessionRequestPayloads()
            .map { try Iso15118_2Codec.decodeAny($0) }
            .compactMap { ($0 as? V2G_Message)?.body.bodyElement }
        return (bodies, evcc)
    }

    private func selection(_ requests: [BodyBaseType]) throws -> PaymentServiceSelectionReqType {
        try XCTUnwrap(requests.compactMap { $0 as? PaymentServiceSelectionReqType }.first)
    }

    private func selected(_ requests: [BodyBaseType]) throws -> [String] {
        try selection(requests).selectedServiceList.selectedService.map { service in
            guard let set = service.parameterSetID else { return "\(service.serviceID)" }
            return "\(service.serviceID)/\(set)"
        }
    }


    /// [V2G2-422], [V2G2-489]: the details come first, for the id this station gave the service.
    func testTheServiceIsAskedAboutBeforeItIsSelected() throws {
        let (requests, evcc) = try requestsTo(try OemMaterial.iso2Install, [1])
        XCTAssertEqual(requests.compactMap { ($0 as? ServiceDetailReqType)?.serviceID }, [5])
        XCTAssertEqual(try selected(requests), ["1", "5/1"])
        XCTAssertEqual(evcc.certificateParameterSetsOffered, [1])
        XCTAssertEqual(try selection(requests).selectedPaymentOption, .Contract)
    }


    /// [V2G2-496], [V2G2-497]: no contract is asked of a station that does not say it can do that.
    func testAServiceThatDoesNotNameTheSetIsNotSelected() throws {
        let cases: [(Iso2CertInstallOptions, [Int16])] = [(try OemMaterial.iso2Install, [2]),
                                                          (try OemMaterial.iso2Update,  [1]),
                                                          (try OemMaterial.iso2Install, [])]
        for (request, sets) in cases {
            let (requests, evcc) = try requestsTo(request, sets)
            XCTAssertEqual(try selected(requests), ["1"])
            XCTAssertEqual(try selection(requests).selectedPaymentOption, .ExternalPayment)
            XCTAssertEqual(evcc.certificateParameterSetsOffered, sets)
        }
    }


    /// A run that names the set gets that one, offered or not.
    func testTheOverrideIsSelectedWhateverTheStationNames() throws {
        let (requests, _) = try requestsTo(try OemMaterial.iso2Update, [1], override: 1)
        XCTAssertEqual(try selected(requests), ["1", "5/1"])
    }


    /// [V2G2-551]: without payment by contract there is no contract to install, and nothing to ask.
    func testAStationThatTakesNoContractIsNotAsked() throws {
        let (requests, evcc) = try requestsTo(try OemMaterial.iso2Install, [1], payment: [.ExternalPayment])
        XCTAssertTrue(requests.allSatisfy { !($0 is ServiceDetailReqType) })
        XCTAssertEqual(try selected(requests), ["1"])
        XCTAssertNil(evcc.certificateParameterSetsOffered)
    }


    /// [V2G2-633], [V2G2-635]: over plain TCP this car has a contract, could get another one here, and uses
    /// neither. At a station that takes nothing else it ends the session.
    func testWithoutTlsTheCarPaysExternallyWhateverIsOffered() throws {
        let (requests, _) = try requestsTo(try OemMaterial.iso2Install, [1], plainTcp: true)
        XCTAssertTrue(requests.allSatisfy { !($0 is ServiceDetailReqType) })
        XCTAssertEqual(try selected(requests), ["1"])
        XCTAssertEqual(try selection(requests).selectedPaymentOption, .ExternalPayment)

        let (turnedAway, _) = try requestsTo(try OemMaterial.iso2Install, [1], payment: [.Contract], plainTcp: true)
        XCTAssertTrue(turnedAway.allSatisfy { !($0 is PaymentServiceSelectionReqType) })
    }

}
