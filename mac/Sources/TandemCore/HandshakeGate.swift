import CryptoKit
import Foundation

/// Runs handshakes for new connections, with a time limit and a cap on how many may wait at once.
/// At the cap the oldest one is closed, so idle connections cannot lock out the real phone.
public final class HandshakeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [ObjectIdentifier: (order: UInt64, stream: ByteStream)] = [:]
    private var order: UInt64 = 0
    private let limit: Int
    public init(limit: Int = 32) { self.limit = limit }

    public func admit(_ stream: ByteStream, seconds: Double,
                      secret: @escaping @Sendable (HandshakeMode) -> SymmetricKey?,
                      done: @escaping @Sendable (HandshakeResult?) async -> Void) {
        let evicted: ByteStream? = lock.withLock {
            order += 1
            pending[ObjectIdentifier(stream)] = (order, stream)
            guard pending.count > limit, let oldest = pending.min(by: { $0.value.order < $1.value.order }) else { return nil }
            pending[oldest.key] = nil
            return oldest.value.stream
        }
        evicted?.close()
        Task {
            let result = try? await withDeadline(seconds, closing: stream) { try await Handshake.respond(on: stream, secret: secret) }
            _ = lock.withLock { pending.removeValue(forKey: ObjectIdentifier(stream)) }
            if result == nil { stream.close() }
            await done(result)
        }
    }
}
