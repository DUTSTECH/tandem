import Foundation

public enum TandemError: Error, Equatable {
    case closed, timeout, authentication, malformed, tooLarge, rejected, noSpace, busy
}

/// An ordered, reliable byte pipe. It provides no security of its own.
public protocol ByteStream: AnyObject, Sendable {
    func read(exactly count: Int) async throws -> Data
    func write(_ data: Data) async throws
    func close()
}

/// First come, first served mutual exclusion that can be held across `await`.
public actor FIFOLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    public init() {}
    public func lock() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    public func unlock() {
        if waiters.isEmpty { locked = false } else { waiters.removeFirst().resume() }
    }
}

/// Runs `work`, closing the stream if it takes too long. Closing makes pending reads and writes throw.
public func withDeadline<T: Sendable>(_ seconds: Double, closing stream: ByteStream,
                                      _ work: @Sendable () async throws -> T) async throws -> T {
    let timer = Task {
        try await Task.sleep(for: .seconds(seconds))
        stream.close()
    }
    defer { timer.cancel() }
    return try await work()
}
