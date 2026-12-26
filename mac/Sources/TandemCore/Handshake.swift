import CryptoKit
import Foundation

public enum HandshakeMode: UInt8, Sendable { case link = 0, pair = 1 }

public struct HandshakeResult: Sendable {
    public let mode: HandshakeMode
    public let channel: SecureChannel
    /// Six digits that both devices show while pairing.
    public let checkCode: String
    /// The new link key. Only meaningful, and only saved, after a confirmed pairing.
    public let newLinkKey: SymmetricKey
}

/// The Mac's half of the handshake in DESIGN.md.
public enum Handshake {
    static let label = Data("tandem1".utf8)
    static let kemKeySize = 1568, kemCiphertextSize = 1568
    static let msg1Size = 1 + 32 + 32 + 32 + kemKeySize + 32

    /// `secret` returns the key for a mode, or nil if that mode is not available now.
    public static func respond(on stream: ByteStream,
                               secret: @Sendable (HandshakeMode) -> SymmetricKey?) async throws -> HandshakeResult {
        // Until the MAC check passes, do nothing but a fixed-size read and one HMAC, and send nothing.
        let msg1 = try await stream.read(exactly: msg1Size)
        guard let mode = HandshakeMode(rawValue: msg1[0]), let psk = secret(mode) else { throw TandemError.authentication }
        let body = msg1.prefix(msg1Size - 32)
        let k1 = HKDF<SHA256>.deriveKey(inputKeyMaterial: psk, info: Data("tandem1 hello".utf8) + [mode.rawValue],
                                        outputByteCount: 32)
        guard HMAC<SHA256>.isValidAuthenticationCode(msg1.suffix(32), authenticating: body, using: k1) else {
            throw TandemError.authentication
        }

        let commit = Data(msg1[33..<65])
        let peerX = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(msg1[65..<97]))
        let peerKEM = try MLKEM1024.PublicKey(rawRepresentation: Data(msg1[97..<(97 + kemKeySize)]))

        let myX = Curve25519.KeyAgreement.PrivateKey()
        let xShared = try myX.sharedSecretFromKeyAgreement(with: peerX)
        let kem = try peerKEM.encapsulate()
        guard kem.encapsulated.count == kemCiphertextSize else { throw TandemError.malformed }

        let msg2Body = SymmetricKey(size: .bits256).bytes + myX.publicKey.rawRepresentation + kem.encapsulated
        let th = Data(SHA256.hash(data: label + msg1 + msg2Body))
        var ikm = kem.sharedSecret.bytes
        xShared.withUnsafeBytes { ikm.append(contentsOf: $0) }
        let prk = HKDF<SHA256>.extract(inputKeyMaterial: SymmetricKey(data: ikm), salt: psk.bytes)
        func key(_ name: String, _ extra: Data = Data()) -> SymmetricKey {
            HKDF<SHA256>.expand(pseudoRandomKey: prk, info: Data("tandem1 ".utf8) + Data(name.utf8) + extra + th,
                                outputByteCount: 32)
        }

        let mac2 = HMAC<SHA256>.authenticationCode(for: th, using: key("confirm r"))
        try await stream.write(msg2Body + Data(mac2))

        let msg3 = try await stream.read(exactly: 64)
        let reveal = Data(msg3.prefix(32))
        guard HMAC<SHA256>.isValidAuthenticationCode(msg3.suffix(32), authenticating: th + reveal, using: key("confirm i")),
              Data(SHA256.hash(data: reveal)) == commit else { throw TandemError.authentication }

        let channel = SecureChannel(stream: stream, sendKey: key("r2i"), receiveKey: key("i2r"))
        return HandshakeResult(mode: mode, channel: channel,
                               checkCode: checkCode(key("sas", reveal)), newLinkKey: key("link", reveal))
    }

    static func checkCode(_ key: SymmetricKey) -> String {
        let n = key.bytes.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
        return String(format: "%06llu", n)
    }
}

/// Identifiers that only the two paired devices can link to each other. They change at midnight UTC.
public enum BluetoothIDs {
    public static func day(_ date: Date = Date()) -> UInt32 { UInt32(date.timeIntervalSince1970 / 86400) }
    public static func service(_ psk: SymmetricKey, day: UInt32) -> UUID { derive("tandem1 ble", psk, day) }
    public static func port(_ psk: SymmetricKey, day: UInt32) -> UUID { derive("tandem1 psm", psk, day) }

    private static func derive(_ label: String, _ psk: SymmetricKey, _ day: UInt32) -> UUID {
        var b = HKDF<SHA256>.deriveKey(inputKeyMaterial: psk, info: Data(label.utf8) + day.bigEndianData, outputByteCount: 16).bytes
        b[6] = b[6] & 0x0f | 0x40
        b[8] = b[8] & 0x3f | 0x80
        return b.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

public extension SymmetricKey {
    var bytes: Data { withUnsafeBytes { Data($0) } }
}

public extension FixedWidthInteger {
    var bigEndianData: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
}
