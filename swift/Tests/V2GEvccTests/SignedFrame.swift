import CryptoKit
import Foundation

import ExiIso2
import ExiIso20Common
import V2GDispatch
import V2GTP
import V2GKeystore
import V2GCertificates
@testable import V2GEvcc

/// The Swift half of the signature-aware comparison, mirroring `SignedFrame.cs`.
///
/// A signed frame cannot be compared byte for byte: ECDSA's nonce is random, so the same message
/// signed twice differs. But **only the signature value is random** — the body is deterministic, and
/// so is `SignedInfo`, which holds a digest of the signed element. So the recorded signature is
/// substituted into the frame a port produced, the result re-encoded and compared exactly as before,
/// and the produced signature verified separately against the corpus key. Everything but those 64
/// bytes is still checked exactly, including `SignedInfo`, therefore the digest, therefore which
/// octets were signed.
///
/// See the C# original for the full argument. This is the same mechanism in the same order, and the
/// two must agree — a port that passed here and failed there would mean the mechanism itself differs
/// between back ends, which is worse than either failing.
enum SignedFrame {

    /// Re-encodes `frame` with `signatureValue` in place of whatever signature it carried.
    static func withSignatureValue(_ frame: [UInt8], _ signatureValue: [UInt8]) throws -> [UInt8] {

        let (set, message) = try decode(frame)

        switch message {

        case let m as ExiIso2.V2G_Message:
            guard let signature = m.header.signature else {
                throw TraceMismatch(description: "substituting a signature into an unsigned V2G_Message")
            }
            signature.signatureValue = ExiIso2.SignatureValueType(value: signatureValue)
            return V2GTPDispatcher.encode(set, Iso15118_2Codec.encode(m))

        case let r as ExiIso20Common.AuthorizationReq:
            guard let signature = r.header.signature else {
                throw TraceMismatch(description: "substituting a signature into an unsigned AuthorizationReq")
            }
            signature.signatureValue = ExiIso20Common.SignatureValueType(value: signatureValue)
            return V2GTPDispatcher.encode(set, CommonMessagesCodec.encode(r))

        // The other signed request a -20 EV sends, and the only one it sends *before* authorizing.
        case let r as ExiIso20Common.CertificateInstallationReq:
            guard let signature = r.header.signature else {
                throw TraceMismatch(description:
                    "substituting a signature into an unsigned CertificateInstallationReq")
            }
            signature.signatureValue = ExiIso20Common.SignatureValueType(value: signatureValue)
            return V2GTPDispatcher.encode(set, CommonMessagesCodec.encode(r))

        // The one signed request on a side stream (0x8102). It keeps that payload type: the
        // dispatcher frames by message set, and would put a CommonMessages document back on 0x8002.
        case let r as ExiIso20Common.MeteringConfirmationReq:
            guard let signature = r.header.signature else {
                throw TraceMismatch(description:
                    "substituting a signature into an unsigned MeteringConfirmationReq")
            }
            signature.signatureValue = ExiIso20Common.SignatureValueType(value: signatureValue)
            let payload = CommonMessagesCodec.encode(r)
            return V2GTP.header(payloadType: MeteringConfirmation.payloadType,
                                payloadLength: UInt32(payload.count)) + payload

        default:
            // Deliberately closed, and loud. A trace whose signed message this does not model must
            // fail rather than have the comparison silently skipped for exactly the message it was
            // built to compare.
            throw TraceMismatch(description:
                "the trace corpus does not model a signature on \(type(of: message)). " +
                "Add it here rather than letting the comparison skip it.")
        }
    }

    /// Verifies a frame's own signature against its own `SignedInfo` — the half the substitution
    /// throws away. Without it a port could emit any 64 bytes it liked and still compare equal.
    static func verifies(_ frame: [UInt8], with publicKey: P256.Signing.PublicKey) -> Bool {
        octetsAndValue(frame).map {
            XmlDsigInterop.verify($0.octets, $0.value, publicKey, signatureMethod: $0.method)
        } ?? false
    }

    /// The P-521 half. A contract key is P-256 and a -20 OEM provisioning key is P-521, so which
    /// overload a caller wants follows the curve the trace names — see the corpus's `signingKey`.
    static func verifies(_ frame: [UInt8], with publicKey: P521.Signing.PublicKey) -> Bool {
        octetsAndValue(frame).map {
            XmlDsigInterop.verify($0.octets, $0.value, publicKey, signatureMethod: $0.method)
        } ?? false
    }

    /// The octets that were actually signed — the standalone xmldsig encoding of this frame's
    /// `SignedInfo` — the signature over them, and the `SignatureMethod` it declares.
    ///
    /// The -2 and -20 `SignedInfo` are different generated types, so each arm calls its own
    /// `standaloneOctets`. They agree on the answer by construction: the standalone grammar belongs
    /// to neither message set, which is what `ExiXmlDsig` exists to provide.
    private static func octetsAndValue(_ frame: [UInt8]) -> (octets: [UInt8], value: [UInt8], method: String)? {

        guard let (_, message) = try? decode(frame) else { return nil }

        switch message {
        // A receipt has its digest checked as well, as on the C# side: it is the -2 message signed over
        // a meter signature, like MeteringConfirmationReq below.
        case let m as ExiIso2.V2G_Message:
            guard let s = m.header.signature,
                  !(m.body.bodyElement is ExiIso2.MeteringReceiptReqType) || digestHolds(m) else { return nil }
            return (XmlDsigInterop.standaloneOctets(s.signedInfo), s.signatureValue.value,
                    s.signedInfo.signatureMethod.algorithm)

        case let r as ExiIso20Common.AuthorizationReq:
            guard let s = r.header.signature else { return nil }
            return (XmlDsigInterop.standaloneOctets(s.signedInfo), s.signatureValue.value,
                    s.signedInfo.signatureMethod.algorithm)

        case let r as ExiIso20Common.CertificateInstallationReq:
            guard let s = r.header.signature else { return nil }
            return (XmlDsigInterop.standaloneOctets(s.signedInfo), s.signatureValue.value,
                    s.signedInfo.signatureMethod.algorithm)

        // The digest as well, as on the C# side: a frame whose digest does not describe its own body
        // has nothing to verify. See digestHolds.
        case let r as ExiIso20Common.MeteringConfirmationReq:
            guard let s = r.header.signature, digestHolds(r) else { return nil }
            return (XmlDsigInterop.standaloneOctets(s.signedInfo), s.signatureValue.value,
                    s.signedInfo.signatureMethod.algorithm)

        default:
            return nil
        }
    }

    /// Whether a signed `MeteringConfirmationReq`'s reference digest is the digest of its own request
    /// fragment — the half of the check that verifying `SignedInfo` does not do. The C# side needs it
    /// because a re-recording takes the recorded `SignedInfo` whole; a replay compares it as bytes, so
    /// here it is belt and braces, kept so the harnesses check the same things.
    static func digestHolds(_ message: ExiIso20Common.MeteringConfirmationReq) -> Bool {
        guard let signature = message.header.signature,
              signature.signedInfo.reference.count == 1,
              let reference = signature.signedInfo.reference.first,
              reference.uRI == "#" + message.signedMeteringData.id,
              let suite = XmlDsigSuite.allCases.first(where: { $0.digestMethod == reference.digestMethod.algorithm })
        else { return false }
        return suite.digest(MeteringConfirmation.signedOctets(message.header, message.signedMeteringData))
                   == reference.digestValue
    }

    /// The -2 twin: whether a signed `MeteringReceiptReq`'s reference digest is the digest of its own
    /// body-element fragment. -2 names the element by its `Id` attribute, and with a signing meter
    /// fitted that fragment carries the meter's `SigMeterReading`, the same two-signer shape.
    static func digestHolds(_ message: ExiIso2.V2G_Message) -> Bool {
        guard let receipt = message.body.bodyElement as? ExiIso2.MeteringReceiptReqType,
              let signature = message.header.signature,
              signature.signedInfo.reference.count == 1,
              let reference = signature.signedInfo.reference.first,
              let id = receipt.id, reference.uRI == "#" + id,
              let suite = XmlDsigSuite.allCases.first(where: { $0.digestMethod == reference.digestMethod.algorithm })
        else { return false }
        return suite.digest(Iso15118_2Codec.encodeFragment_MeteringReceiptReq(receipt)) == reference.digestValue
    }

    /// One frame's decoded message, for a test that reads what a recorded frame says. Each call decodes
    /// afresh, so a test may change the result without touching anything else.
    static func messageOf(_ frame: [UInt8]) throws -> Any {
        try decode(frame).1
    }

    /// The public key of the contract a -2 station issues in this frame, or nil for any other frame.
    ///
    /// In -2 the car pays with the contract it was issued two messages earlier, so such a session has two
    /// signers. The second is minted anew with every recording and is in no material file: it is read
    /// from the recorded station's answer, never from what the car sent.
    static func issuedContractKey(_ frame: TraceFrame) -> P256.Signing.PublicKey? {
        // By name first: the opening handshake shares its payload type with -2 and is no -2 document.
        guard ["CertificateInstallationResType", "CertificateUpdateResType"].contains(frame.message),
              let decoded = try? decode(frame.bytes),
              let message = decoded.1 as? ExiIso2.V2G_Message else { return nil }

        let certificate: [UInt8]
        switch message.body.bodyElement {
        case let installed as ExiIso2.CertificateInstallationResType:
            certificate = installed.contractSignatureCertChain.certificate
        case let renewed as ExiIso2.CertificateUpdateResType:
            certificate = renewed.contractSignatureCertChain.certificate
        default:
            return nil
        }
        return (try? V2GCertificate(der: certificate))?.p256VerificationKey
    }

    /// A P-256 public key from the two field elements the trace records. CryptoKit takes them
    /// concatenated, uncompressed and without the 0x04 prefix.
    static func publicKey(x: String, y: String) throws -> P256.Signing.PublicKey {
        try P256.Signing.PublicKey(rawRepresentation: Data(hex(x) + hex(y)))
    }

    /// The P-521 counterpart, for the OEM provisioning identity of a -20 provisioning trace.
    static func publicKey521(x: String, y: String) throws -> P521.Signing.PublicKey {
        try P521.Signing.PublicKey(rawRepresentation: Data(hex(x) + hex(y)))
    }

    /// One frame, decoded. The metering-confirmation side stream (0x8102, [V2G20-1084]) is not the
    /// dispatcher's, so it is read here as the CommonMessages document it carries — the way the car
    /// reads its answer. Its message set is reported as CommonMessages, which is what it carries.
    private static func decode(_ frame: [UInt8]) throws -> (MessageSet, Any) {
        if V2GTP.readHeader(frame)?.payloadType == MeteringConfirmation.payloadType {
            return (.iso20CommonMessages,
                    try CommonMessagesCodec.decodeAny(Array(frame[V2GTP.headerSize...])))
        }
        switch try V2GTPDispatcher.decode(frame) {
        case .decoded(let set, let message): return (set, message)
        case .failed(let error):             throw TraceMismatch(description: "trace: \(error)")
        }
    }

    static func hex(_ s: String) -> [UInt8] {
        stride(from: 0, to: s.count, by: 2).map {
            let i = s.index(s.startIndex, offsetBy: $0)
            return UInt8(s[i ..< s.index(i, offsetBy: 2)], radix: 16)!
        }
    }
}


/// The fixed Plug & Charge identity a recorded session signs with, read out of the submodule — the
/// same file the C# and Kotlin suites read.
///
/// Shared rather than duplicated for the reason the corpus exists at all: three copies of a constant
/// drift, and a drifted contract key would change the message body, not just the signature, so the
/// failure would look like a state-machine bug rather than a stale constant.
enum PncMaterial {

    /// Decoded rather than read as `[String: Any]`: a non-Sendable dictionary cannot be a static
    /// property under strict concurrency, and a typed struct is better anyway — a renamed field
    /// fails at the decode instead of at a force-cast three call sites later.
    private struct Material: Decodable {
        let privateKeyD: String
        let certificate: String
        let certificateWithUnusableEmaid: String
    }

    private static var material: Material {
        var dir = URL(fileURLWithPath: #filePath)
        while dir.pathComponents.count > 1 {
            dir.deleteLastPathComponent()
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("EVSimulatorApp.slnx").path) { break }
        }
        let file = dir.appendingPathComponent(
            "vectors/Session.pnc-material.json")
        return try! JSONDecoder().decode(Material.self, from: try! Data(contentsOf: file))
    }

    static var certificate: [UInt8] { SignedFrame.hex(material.certificate) }

    /// A certificate whose Common Name is 19 characters and therefore cannot be an eMAID — the
    /// negative case every back end's length check is held to.
    static var certificateWithUnusableEmaid: [UInt8] {
        SignedFrame.hex(material.certificateWithUnusableEmaid)
    }

    static var key: P256.Signing.PrivateKey {
        try! P256.Signing.PrivateKey(rawRepresentation: Data(SignedFrame.hex(material.privateKeyD)))
    }

    /// The corpus key as a signer. Software and in memory, and it says so — which is the whole
    /// arrangement §3.4 asks for, working the same way for test material as for a real credential.
    static var signer: InMemoryP256Signer { try! InMemoryP256Signer(key) }

    /// The eMAID the certificate carries. Not passed in any more — `PncEvccOptions` reads it from
    /// the certificate, as C# and Kotlin do. Kept here only so a test can say what it expects.
    static let expectedEmaid = "DE8AA1A2B3C4D5"

    static var options: PncEvccOptions {
        get throws {
            try PncEvccOptions(contractCertificate: certificate, subCertificates: [certificate],
                               contractKey: signer)
        }
    }
}


/// The fixed factory identities a recorded provisioning session asks with — ``PncMaterial``'s
/// counterpart for the exchange that happens *before* a car has a contract, read out of the same
/// directory and generated by the same suite.
///
/// Three of them, because -2 agrees on secp256r1 and -20 on secp521r1, and because an update
/// presents the expiring contract rather than an OEM certificate. See `OemMaterial.cs` for the whole
/// argument.
enum OemMaterial {

    private struct Identity: Decodable {
        let privateKeyD: String
        let certificate: String
        let emaid: String?
    }

    private struct Material: Decodable {
        let iso2Oem: Identity
        let iso2Expiring: Identity
        let iso20Oem: Identity
    }

    private static var material: Material {
        var dir = URL(fileURLWithPath: #filePath)
        while dir.pathComponents.count > 1 {
            dir.deleteLastPathComponent()
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("EVSimulatorApp.slnx").path) { break }
        }
        let file = dir.appendingPathComponent("vectors/Session.oem-material.json")
        return try! JSONDecoder().decode(Material.self, from: try! Data(contentsOf: file))
    }

    /// The car that has never had a contract, asking for its first.
    static var iso2Install: Iso2CertInstallOptions {
        get throws { try iso2(material.iso2Oem, .install) }
    }

    /// The car whose contract is running out, asking for the next.
    static var iso2Update: Iso2CertInstallOptions {
        get throws { try iso2(material.iso2Expiring, .update) }
    }

    /// The -20 errand, which needs the P-521 identity: a P-256 provisioning certificate has no shared
    /// curve with the station's secp521r1 agreement and could not open the answer.
    static var iso20Install: CertInstallEvccOptions {
        get throws {
            let key = try P521.Signing.PrivateKey(
                rawRepresentation: Data(SignedFrame.hex(material.iso20Oem.privateKeyD)))
            return CertInstallEvccOptions(
                oemCertificate: SignedFrame.hex(material.iso20Oem.certificate),
                oemSubCertificates: [],
                oemSignKey: try InMemoryP521Signer(key),
                oemKeyAgreement: try P521.KeyAgreement.PrivateKey(rawRepresentation: key.rawRepresentation))
        }
    }

    private static func iso2(_ identity: Identity,
                             _ action: Iso2CertificateAction) throws -> Iso2CertInstallOptions {

        let key = try P256.Signing.PrivateKey(
            rawRepresentation: Data(SignedFrame.hex(identity.privateKeyD)))

        return Iso2CertInstallOptions(
            certificate: SignedFrame.hex(identity.certificate),
            signKey: try InMemoryP256Signer(key),
            // The same scalar, twice: signing may be delegated to hardware that never reveals it, but
            // an ECDH agreement needs the key itself — see Iso2CertInstallOptions.keyAgreement.
            keyAgreement: try P256.KeyAgreement.PrivateKey(rawRepresentation: key.rawRepresentation),
            action: action,
            emaid: identity.emaid)
    }
}


/// The stand-in TLS leaves the recorded -20 pause and resume are bound to.
///
/// A -20 session binding hashes the peer's TLS leaf certificate, and a loopback recording has no TLS
/// to take one from — so both state machines accept the leaf as a property and the corpus supplies
/// it. Labelled ASCII rather than real certificates on purpose: a real X.509 leaf here would suggest
/// the recording exercised TLS. See `ResumeMaterial.cs` for the whole argument, including why there
/// are two of them.
enum ResumeMaterial {

    private struct Material: Decodable {
        let vehicleLeafCertificate: String
        let seccLeafCertificate: String
    }

    private static var material: Material {
        var dir = URL(fileURLWithPath: #filePath)
        while dir.pathComponents.count > 1 {
            dir.deleteLastPathComponent()
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("EVSimulatorApp.slnx").path) { break }
        }
        let file = dir.appendingPathComponent("vectors/Session.resume-material.json")
        return try! JSONDecoder().decode(Material.self, from: try! Data(contentsOf: file))
    }

    /// What the station sees of the car — the leaf the SECC binds the session to.
    static var vehicleLeaf: [UInt8] { SignedFrame.hex(material.vehicleLeafCertificate) }

    /// What the car sees of the station — the leaf the EVCC binds the session to, and therefore the
    /// only one this port needs.
    static var seccLeaf: [UInt8] { SignedFrame.hex(material.seccLeafCertificate) }
}
