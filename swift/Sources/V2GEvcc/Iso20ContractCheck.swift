import CryptoKit
import Foundation

import ExiIso20Common
import V2GCertificates

/// An EVCC's verdict over a `CertificateInstallationRes`.
public struct Iso20ContractVerdict: Equatable, Sendable {

    /// The response header carried a Signature at all.
    public let signaturePresent: Bool

    /// How many References the SignedInfo carried. -20 signs one element here, so anything but one
    /// is a station signing something other than what it sent.
    public let references: Int

    /// The reference named by the `SignedInstallationData`'s own Id carries the SHA-512 of that
    /// element's EXI fragment. Answerable without any key.
    public let digestOk: Bool

    /// The ECDSA signature over the SignedInfo verified against the leaf of the CPS chain the
    /// response itself carried.
    public let signatureOk: Bool
}

/// The -20 counterpart of ``Iso2ContractCheck``: what an EVCC must make of the answer to its
/// `CertificateInstallationReq`.
///
/// A port of C#'s `Iso20ContractCheck`, held to the same corpus, and existing for the same reason its
/// siblings do: the verdict never reaches the wire.
///
/// ## One reference where -2 has four
///
/// Not a weaker signature: -20 folds the contract chain, the curve, the DH point and the wrapped key
/// into a single `SignedInstallationData` element and signs that, so one digest covers everything -2
/// needs four to cover. The eMAID is the one thing -2 signs and -20 does not — it has no eMAID field
/// at all; the identity travels inside the issued certificate.
///
/// ## Matched by Id, not by position
///
/// A single reference carrying the right digest under the wrong URI covers, read literally, an
/// element this message does not contain. The corpus case `iso20/install-wrong-uri` is exactly that,
/// and a verifier reading `reference[0]` passes it.
///
/// ## Both encodings of the SignedInfo
///
/// As with ``Iso20PriceScheduleCheck``: the one of the standard, and the one our own station used
/// before 2026-12-28. See `XmlDsigInterop.verifyStation20`.
public enum Iso20ContractCheck {

    /// Evaluates a certificate-installation response against the header signature it arrived with.
    ///
    /// No verify key is passed in: the station sends its own CPS chain, and the leaf of that chain is
    /// what signed. Whether the chain deserves trust is the trust store's question, not this one's.
    public static func evaluate(_ res: CertificateInstallationRes,
                                headerSignature: SignatureType?) -> Iso20ContractVerdict {

        guard let signature = headerSignature else {
            return Iso20ContractVerdict(signaturePresent: false, references: 0,
                                        digestOk: false, signatureOk: false)
        }

        let references  = signature.signedInfo.reference.count
        let installData = res.signedInstallationData

        let digestOk = signature.signedInfo.reference
            .first(where: { $0.uRI == "#" + installData.id })
            .map { V2GSignature.verifyReference(
                       $0, fragment: CommonMessagesCodec.encodeFragment_SignedInstallationData(installData)) }
            ?? false

        var signatureOk = false
        if let leaf = try? V2GCertificate(der: res.cPSCertificateChain.certificate),
           let cpsKey = leaf.p521VerificationKey {
            signatureOk = XmlDsigInterop.verifyStation20(signature.signedInfo,
                                                         signature.signatureValue.value,
                                                         cpsKey)
        }

        return Iso20ContractVerdict(signaturePresent: true, references: references,
                                    digestOk: digestOk, signatureOk: signatureOk)
    }
}
