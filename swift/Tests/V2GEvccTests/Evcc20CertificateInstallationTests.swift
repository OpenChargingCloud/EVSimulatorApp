import Foundation
import XCTest
import ExiIso20Common
import V2GDispatch
@testable import V2GEvcc

/// The -20 certificate installation at a station whose contract comes from a backend — the Swift half
/// of C#'s `CertificateInstallationPollingTests`. Such a station answers `Ongoing` with filler in the
/// mandatory fields until the backend has delivered, or gives up with a `WARNING_*`. Our own station
/// issues at once, so the recorded session contains neither; the contract below is the one it recorded.
final class Evcc20CertificateInstallationTests: XCTestCase {

    private let sessionId = [UInt8](repeating: 0x22, count: 8)

    /// Moves with every header the car writes.
    private var now: UInt64 = 1_767_225_600_000_000

    private func header() -> MessageHeaderType {
        MessageHeaderType(sessionID: sessionId, timeStamp: 1_767_225_600_000_000)
    }

    private func sessionSetup() -> [UInt8] {
        ScriptedStation.framed(.iso20CommonMessages, CommonMessagesCodec.encode(
            SessionSetupRes(header: header(), responseCode: .OK_NewSessionEstablished, eVSEID: "DE*ABC*E1")))
    }

    private func authSetup() -> [UInt8] {
        ScriptedStation.framed(.iso20CommonMessages, CommonMessagesCodec.encode(
            AuthorizationSetupRes(header: header(), responseCode: .OK,
                                  authorizationServices: [.EIM],
                                  certificateInstallationService: true,
                                  eIM_ASResAuthorizationMode: EIM_ASResAuthorizationModeType())))
    }

    private func filler(_ code: ExiIso20Common.ResponseCode, _ processing: ExiIso20Common.Processing) -> [UInt8] {
        ScriptedStation.framed(.iso20CommonMessages, CommonMessagesCodec.encode(
            CertificateInstallationRes(
                header: header(), responseCode: code, eVSEProcessing: processing,
                cPSCertificateChain: CertificateChainType(certificate: []),
                signedInstallationData: SignedInstallationDataType(
                    id: "id",
                    contractCertificateChain: ContractCertificateChainType(
                        certificate: [], subCertificates: SubCertificatesType(certificate: [[]])),
                    eCDHCurve: .SECP521,
                    dHPublicKey: [UInt8](repeating: 0, count: 133),
                    sECP521_EncryptedPrivateKey: [UInt8](repeating: 0, count: 94)),
                remainingContractCertificateChains: 0)))
    }

    private func waiting() -> [UInt8] { filler(.OK, .Ongoing) }

    /// The contract our own station issued to this car in the recorded session, frame and all.
    private func recordedContract() throws -> [UInt8] {
        try XCTUnwrap(try SessionTrace.load("iso20-dc-eim-certinstall").exchanges
            .first { $0.request.message == "CertificateInstallationReq" }).response.bytes
    }

    private func car(_ station: ScriptedStation,
                     pollDelay: @escaping (UInt64) -> Void = { _ in }) throws -> Evcc20Dc {
        try SapHandshake.runEvccSide(station.stream, .iso15118_20, .dc)
        let evcc = Evcc20Dc(station.stream,
                            clock: { [unowned self] in defer { self.now += 1 }; return self.now },
                            pollDelay: pollDelay)
        evcc.certInstallRequest = try OemMaterial.iso20Install
        return evcc
    }

    /// Runs the car up to the end of the script, which stops it right after its first AuthorizationReq.
    private func run(_ answers: [[UInt8]]) throws -> (Evcc20Dc, [Any]) {
        let station = ScriptedStation([ScriptedStation.sapOk(), sessionSetup(), authSetup()] + answers)
        let evcc    = try car(station)
        XCTAssertThrowsError(try evcc.run())
        return (evcc, try station.sessionRequestPayloads().map { try CommonMessagesCodec.decodeAny($0) })
    }


    func testTheCarAsksAgainWhileTheStationIsWaiting() throws {

        let (evcc, requests) = try run([waiting(), waiting(), try recordedContract()])
        let asked = requests.compactMap { $0 as? CertificateInstallationReq }

        XCTAssertEqual(asked.count, 3)
        XCTAssertEqual(evcc.certInstallRequests, 3)
        XCTAssertEqual(evcc.certInstallResponseCode, .OK)
        XCTAssertTrue(evcc.installedContractSignatureOk)
        XCTAssertNotNil(evcc.installedContractKey)
        XCTAssertTrue(requests.last is AuthorizationReq)

        // Unaltered ([V2G20-1578]) under a header that still tells the time ([V2G20-1537]).
        let first = try XCTUnwrap(asked.first)
        for again in asked.dropFirst() {
            XCTAssertEqual(again.header.signature?.signatureValue.value, first.header.signature?.signatureValue.value)
            XCTAssertEqual(again.oEMProvisioningCertificateChain.certificate,
                           first.oEMProvisioningCertificateChain.certificate)
        }
        for (one, next) in zip(asked, asked.dropFirst()) {
            XCTAssertLessThan(one.header.timeStamp, next.header.timeStamp)
        }
    }


    func testAWarningLeavesTheCarWithoutAContractAndStillAuthorizing() throws {

        for code in [ExiIso20Common.ResponseCode.WARNING_NoCertificateAvailable, .WARNING_eMSPUnknown] {

            let (evcc, requests) = try run([waiting(), filler(code, .Finished)])

            XCTAssertEqual(requests.filter { $0 is CertificateInstallationReq }.count, 2)
            XCTAssertEqual(evcc.certInstallResponseCode, code)
            XCTAssertNil(evcc.installedContractVerdict)
            XCTAssertNil(evcc.installedContractCertificate)
            XCTAssertNil(evcc.installedContractKey)
            XCTAssertTrue(requests.last is AuthorizationReq)
        }
    }


    func testAStationThatNeverFinishesIsGivenUpOn() throws {

        let station = ScriptedStation([ScriptedStation.sapOk(), sessionSetup(), authSetup()]
                                      + (0 ..< 50).map { _ in waiting() })
        let evcc = try car(station, pollDelay: { _ in Thread.sleep(forTimeInterval: 0.005) })
        evcc.ongoingTimeoutMillis = 50

        XCTAssertThrowsError(try evcc.run()) { error in
            XCTAssertTrue(String(describing: error).contains("CertificateInstallation"), String(describing: error))
        }
    }
}
