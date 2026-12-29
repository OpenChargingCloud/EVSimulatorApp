import CommonCrypto
import CryptoKit
import Foundation
import V2GCertificates

/// What went wrong unwrapping an issued contract key.
public enum ContractProvisioningError: Error, CustomStringConvertible, Equatable {

    /// A wire field arrived at the wrong width. Refused before anything is decrypted, because a
    /// length check that runs after the cipher is a length check that ran too late.
    case badFieldWidth(field: String, expected: Int, got: Int)

    /// The AES-GCM tag did not authenticate — -20 only. -2 cannot reach this: CBC has no tag.
    case authenticationFailed

    /// The unwrapped scalar is not a valid private key on the curve.
    case notAValidScalar

    /// The car's OEM certificate has no common name, and so no PCID — -20 only.
    case noPcid

    public var description: String {
        switch self {
        case .badFieldWidth(let field, let expected, let got):
            return "\(field): expected \(expected) bytes, got \(got)."
        case .authenticationFailed:
            return "SECP521_EncryptedPrivateKey: the AES-GCM tag did not authenticate."
        case .notAValidScalar:
            return "the unwrapped bytes are not a valid private key on this curve."
        case .noPcid:
            return "the OEM provisioning certificate has no common name, so no PCID."
        }
    }
}


/// The ISO 15118-**2** contract-provisioning key transport (§7.9.2.4), receiving side.
///
/// The secondary actor generated an ephemeral **secp256r1** key pair, ran ECDH against this car's
/// public key, derived a 128-bit AES key and AES-128-**CBC**-encrypted the issued contract's raw
/// private scalar. Here the car repeats the ECDH with its own private key and the transmitted
/// `DHpublickey`, and unwraps. Wire shapes come from the schema: `DHpublickey` = 65 B (uncompressed
/// P-256 point `0x04‖X32‖Y32`), `ContractSignatureEncryptedPrivateKey` = 48 B (`IV16‖ciphertext32`).
///
/// **Who the receiver is depends on the message.** For a `CertificateInstallationRes` it is the OEM
/// provisioning key — the only key a car has before it has a contract. For a `CertificateUpdateRes`
/// it is the *expiring contract* key, which is what makes a renewal self-authenticating: only the
/// holder of the old contract can open the new one.
///
/// ## Nothing here can fail on a wrong key, and that is the point
///
/// CBC authenticates nothing. Decrypting with the wrong ECDH partner does not throw — it yields 32
/// bytes of nonsense that make a perfectly valid private key belonging to nobody. ``matches(_:_:)``
/// is the check that catches it, and the caller has to run it; the corpus case
/// `iso2/install-wrong-receiver` records the exact nonsense so that a port whose KDF or cipher
/// differs fails there rather than silently agreeing to disagree.
///
/// ## Differences from the -20 transport, none of them cosmetic
///
/// A different curve (secp256r1 against secp521r1), a different cipher mode (CBC against GCM, so
/// this one is unauthenticated), another hash in the KDF, and half the key length.
/// ``ContractProvisioning20`` shares no code with this, and making it would only hide that.
///
/// ## Honesty note
///
/// Until 2026-12-28 the KDF was another one, ANSI X9.63 with the counter after Z and nothing after
/// that. It agreed across C#, Kotlin and Swift, and with nobody else: a car could not have used a
/// contract from any other operator, and would have found out one session later. It is the one of
/// [V2G2-818] now, which RISE-V2G and Josev have too, and the C# side is held to a key that was
/// wrapped with other software.
public enum ContractProvisioning2 {

    /// secp256r1.
    public static let scalarBytes = 32
    /// AES block size, and the IV that prefixes the ciphertext.
    public static let ivBytes = 16
    /// AES-128, per §7.9.2.4.
    static let keyBytes = 16

    public static let dhPublicKeyLength         = 1 + 2 * scalarBytes   // 65
    public static let encryptedPrivateKeyLength = ivBytes + scalarBytes // 48

    /// Repeats the ECDH with the car's own private key and the station's transmitted point, then
    /// unwraps the scalar and rebuilds the contract private key.
    ///
    /// The returned key is *a* key, always — see the type comment. Whether it is *the* key is
    /// ``matches(_:_:)``'s question.
    public static func recoverContractKey(receiver: P256.KeyAgreement.PrivateKey,
                                          dhPublicKey: [UInt8],
                                          encryptedPrivateKey: [UInt8]) throws -> P256.Signing.PrivateKey {

        guard dhPublicKey.count == dhPublicKeyLength, dhPublicKey[0] == 0x04 else {
            throw ContractProvisioningError.badFieldWidth(field: "DHpublickey",
                                                          expected: dhPublicKeyLength, got: dhPublicKey.count)
        }
        guard encryptedPrivateKey.count == encryptedPrivateKeyLength else {
            throw ContractProvisioningError.badFieldWidth(field: "ContractSignatureEncryptedPrivateKey",
                                                          expected: encryptedPrivateKeyLength,
                                                          got: encryptedPrivateKey.count)
        }

        let ephemeral = try P256.KeyAgreement.PublicKey(x963Representation: Data(dhPublicKey))
        let aesKey    = deriveKey(try receiver.sharedSecretFromKeyAgreement(with: ephemeral))

        let scalar = try AesCbc.decrypt(key: aesKey,
                                        iv: Array(encryptedPrivateKey[..<ivBytes]),
                                        ciphertext: Array(encryptedPrivateKey[ivBytes...]))

        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: Data(scalar)) else {
            throw ContractProvisioningError.notAValidScalar
        }
        return key
    }

    /// Whether an unwrapped key really belongs to the certificate it arrived with — the check CBC's
    /// lack of authentication makes the caller's job.
    ///
    /// A sign/verify round trip rather than a comparison of parameters, because that is the property
    /// actually wanted: *this key can produce signatures that certificate verifies*.
    public static func matches(_ privateKey: P256.Signing.PrivateKey,
                               _ certificatePublicKey: P256.Signing.PublicKey) -> Bool {
        let probe = Data("contract-key-check".utf8)
        guard let signature = try? privateKey.signature(for: probe) else { return false }
        return certificatePublicKey.isValidSignature(signature, for: probe)
    }

    /// The concatenation KDF of NIST SP 800-56A with SHA-256: `SHA-256(counter=1 ‖ Z ‖ 01 55 56)`,
    /// truncated to the 16-byte AES-128 key. The three octets are the algorithm identifier and one
    /// letter for each party, U and V ([V2G2-818]). None of it is on the wire: a port that has it
    /// otherwise derives another key from the same shared secret, silently.
    static func deriveKey(_ sharedSecret: SharedSecret) -> [UInt8] {
        var input: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        input.append(contentsOf: sharedSecret.withUnsafeBytes { Array($0) })
        input.append(contentsOf: kdfOtherInfo)
        return Array(SHA256.hash(data: input).prefix(keyBytes))
    }
}


/// The ISO 15118-**20** contract-provisioning key transport (`SignedInstallationData`), receiving side.
///
/// The SECC generated an ephemeral **secp521r1** key pair, ran ECDH against this car's static OEM
/// provisioning key, derived an AES-256 key and AES-256-**GCM**-encrypted the issued contract's raw
/// private scalar. Wire shapes: `DHPublicKey` = 133 B (uncompressed P-521 point `0x04‖X66‖Y66`),
/// `SECP521_EncryptedPrivateKey` = 94 B (`IV12‖ciphertext66‖tag16`).
///
/// Unlike its -2 sibling this **does** fail on a wrong key: GCM's tag check refuses, and no
/// after-the-fact certificate comparison is needed. That difference is recorded in the corpus rather
/// than only described — `iso20/install-wrong-receiver` expects no key at all where the -2 case
/// expects nonsense.
///
/// ## What the key is bound to
///
/// GCM authenticates, besides the key, for whom it is and what it belongs to: the PCID the car asked
/// with and the subject key identifier of the contract certificate ([V2G20-2492]) — see
/// ``additionalData(pcid:contractCertificate:)``. Neither is a field of the response, so a port that
/// forgets them sees a failed tag and nothing that says why.
///
/// ## Honesty note
///
/// No external stack implements -20 provisioning to diff against — Josev raises `NotImplementedError`
/// on both sides. The corpus pins that C#, Kotlin and Swift read the standard the same way, and
/// nothing here can say that it is the right way.
public enum ContractProvisioning20 {

    /// secp521r1.
    public static let scalarBytes = 66
    public static let ivBytes  = 12
    public static let tagBytes = 16

    public static let dhPublicKeyLength         = 1 + 2 * scalarBytes            // 133
    public static let encryptedPrivateKeyLength = ivBytes + scalarBytes + tagBytes // 94

    /// Repeats the ECDH with the car's OEM private key and the station's transmitted point, then
    /// unwraps the scalar. Throws ``ContractProvisioningError/authenticationFailed`` when the tag
    /// does not hold — which is what a wrong key looks like here, and a key for another car or of
    /// another contract.
    ///
    /// `pcid` is the common name of the car's OEM certificate (``pcid(of:)``), `contractCertificate`
    /// the one that arrived with the key.
    public static func recoverContractKey(oemKey: P521.KeyAgreement.PrivateKey,
                                          dhPublicKey: [UInt8],
                                          encryptedPrivateKey: [UInt8],
                                          pcid: String,
                                          contractCertificate: V2GCertificate) throws -> P521.Signing.PrivateKey {

        guard dhPublicKey.count == dhPublicKeyLength, dhPublicKey[0] == 0x04 else {
            throw ContractProvisioningError.badFieldWidth(field: "DHPublicKey",
                                                          expected: dhPublicKeyLength, got: dhPublicKey.count)
        }
        guard encryptedPrivateKey.count == encryptedPrivateKeyLength else {
            throw ContractProvisioningError.badFieldWidth(field: "SECP521_EncryptedPrivateKey",
                                                          expected: encryptedPrivateKeyLength,
                                                          got: encryptedPrivateKey.count)
        }

        let ephemeral = try P521.KeyAgreement.PublicKey(x963Representation: Data(dhPublicKey))
        let aesKey    = SymmetricKey(data: deriveKey(try oemKey.sharedSecretFromKeyAgreement(with: ephemeral)))

        let sealed = try AES.GCM.SealedBox(
            nonce:      try AES.GCM.Nonce(data: Data(encryptedPrivateKey[..<ivBytes])),
            ciphertext: Data(encryptedPrivateKey[ivBytes ..< (ivBytes + scalarBytes)]),
            tag:        Data(encryptedPrivateKey[(ivBytes + scalarBytes)...]))

        let bound = Data(additionalData(pcid: pcid, contractCertificate: contractCertificate))

        guard let scalar = try? AES.GCM.open(sealed, using: aesKey, authenticating: bound) else {
            throw ContractProvisioningError.authenticationFailed
        }

        guard let key = try? P521.Signing.PrivateKey(rawRepresentation: scalar) else {
            throw ContractProvisioningError.notAValidScalar
        }
        return key
    }

    /// What the GCM tag covers besides the key ([V2G20-2492]): the PCID in capital letters and digits
    /// without separators, followed by the contract certificate's subject key identifier in upper-case
    /// hex.
    public static func additionalData(pcid: String, contractCertificate: V2GCertificate) -> [UInt8] {
        let name = pcid.utf8.compactMap { octet -> UInt8? in
            switch octet {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): return octet
            case UInt8(ascii: "a")...UInt8(ascii: "z"): return octet - 0x20
            default: return nil
            }
        }
        let digits = Array("0123456789ABCDEF".utf8)
        return name + contractCertificate.subjectKeyIdentifier.flatMap {
            [digits[Int($0 >> 4)], digits[Int($0 & 0x0F)]]
        }
    }

    /// The PCID of a car: the common name of its OEM provisioning certificate.
    public static func pcid(of oemCertificate: V2GCertificate) throws -> String {
        guard let name = oemCertificate.commonName else { throw ContractProvisioningError.noPcid }
        return name
    }

    /// The concatenation KDF of NIST SP 800-56A with SHA-512: `SHA-512(counter=1 ‖ Z ‖ 01 55 56)`,
    /// truncated to the 32-byte AES-256 key ([V2G20-2535]). The three octets are those of
    /// ``ContractProvisioning2/deriveKey(_:)``.
    static func deriveKey(_ sharedSecret: SharedSecret) -> [UInt8] {
        var input: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        input.append(contentsOf: sharedSecret.withUnsafeBytes { Array($0) })
        input.append(contentsOf: kdfOtherInfo)
        return Array(SHA512.hash(data: input).prefix(32))
    }
}

/// The other info of both KDFs: the algorithm identifier, and one letter for each party, U and V.
private let kdfOtherInfo: [UInt8] = [0x01, 0x55, 0x56]


/// AES-128-CBC with no padding, which CryptoKit does not offer at all.
///
/// ## Why CommonCrypto rather than our own AES
///
/// The same argument `Package.swift` makes for depending on swift-certificates instead of writing a
/// certificate parser: C# uses `System.Security.Cryptography.Aes`, Kotlin uses
/// `Cipher.getInstance("AES/CBC/NoPadding")`, and both get their platform's implementation. Writing
/// our own block cipher only here would make Swift the outlier in the risky direction. CommonCrypto
/// is the platform's, ships in the SDK, and needs no package dependency.
///
/// Padding is `None` deliberately: the scalar is exactly two AES blocks, so there is nothing to pad
/// and the field is the 48 bytes the schema expects. PKCS#7 would append a whole block and make it
/// 64 — a mistake that round-trips perfectly against itself.
enum AesCbc {

    static func decrypt(key: [UInt8], iv: [UInt8], ciphertext: [UInt8]) throws -> [UInt8] {

        var out = [UInt8](repeating: 0, count: ciphertext.count)
        var written = 0
        let capacity = out.count

        let status = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                ciphertext.withUnsafeBytes { inBytes in
                    out.withUnsafeMutableBytes { outBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0),
                                keyBytes.baseAddress, key.count,
                                ivBytes.baseAddress,
                                inBytes.baseAddress, ciphertext.count,
                                outBytes.baseAddress, capacity,
                                &written)
                    }
                }
            }
        }

        guard status == CCCryptorStatus(kCCSuccess), written == ciphertext.count else {
            throw ContractProvisioningError.badFieldWidth(field: "ContractSignatureEncryptedPrivateKey",
                                                          expected: ciphertext.count, got: written)
        }
        return out
    }
}
