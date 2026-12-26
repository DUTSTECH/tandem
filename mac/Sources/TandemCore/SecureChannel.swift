import CryptoKit
import Foundation

/// Encrypted, authenticated and ordered records over a `ByteStream`. Any failure closes it for good.
public final class SecureChannel: @unchecked Sendable {
    public static let maxPlaintext = 65536
    private let stream: ByteStream
    private let sendKey: SymmetricKey, receiveKey: SymmetricKey
    private let sendLock = FIFOLock()
    private var sendCounter: UInt64 = 0      // guarded by sendLock
    private var receiveCounter: UInt64 = 0   // only used by the single reader

    init(stream: ByteStream, sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.stream = stream; self.sendKey = sendKey; self.receiveKey = receiveKey
    }

    private static func nonce(_ counter: UInt64) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: Data(count: 4) + counter.bigEndianData)
    }

    public func send(_ plaintext: Data) async throws {
        guard !plaintext.isEmpty, plaintext.count <= Self.maxPlaintext else { throw TandemError.tooLarge }
        await sendLock.lock()
        do {
            let length = UInt32(plaintext.count + 16).bigEndianData
            let box = try AES.GCM.seal(plaintext, using: sendKey, nonce: Self.nonce(sendCounter), authenticating: length)
            sendCounter += 1
            try await stream.write(length + box.ciphertext + box.tag)
            await sendLock.unlock()
        } catch {
            stream.close()
            await sendLock.unlock()
            throw error
        }
    }

    /// Call from one task at a time.
    public func receive() async throws -> Data {
        do {
            let header = try await stream.read(exactly: 4)
            let length = header.reduce(0) { $0 << 8 | Int($1) }
            guard length > 16, length <= Self.maxPlaintext + 16 else { throw TandemError.malformed }
            let sealed = try await stream.read(exactly: length)
            let box = try AES.GCM.SealedBox(nonce: Self.nonce(receiveCounter), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
            let plaintext = try AES.GCM.open(box, using: receiveKey, authenticating: header)
            receiveCounter += 1
            return plaintext
        } catch {
            stream.close()
            throw error
        }
    }

    public func close() { stream.close() }
}
