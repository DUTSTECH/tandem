import Darwin
import dnssd
import Foundation

/// Accepts TCP connections from local addresses and hands each one over as an unauthenticated stream.
///
/// This uses plain sockets on purpose. With NWListener, macOS moves connections from other devices to a
/// user-space path, and refused all of them for this sandboxed app ("NECP_CLIENT_ACTION_ADD_FLOW: Operation not
/// permitted"). Connections from the Mac itself take another path, so local tests did not show it.
public final class WiFiListener: @unchecked Sendable {
    public static let preferredPort: UInt16 = 47823
    public static let serviceType = "_tandem._tcp"
    private let queue = DispatchQueue(label: "tandem.wifi")
    private var source: DispatchSourceRead?
    private var service: DNSServiceRef?
    private var port: UInt16 = 0
    private var stopped = false
    private let requested: UInt16, advertise: Bool
    private let accept: @Sendable (ByteStream) -> Void
    private let stateChanged: @Sendable (UInt16?) -> Void

    public init(port: UInt16 = preferredPort, advertise: Bool = true,
                stateChanged: @escaping @Sendable (UInt16?) -> Void, accept: @escaping @Sendable (ByteStream) -> Void) {
        requested = port; self.advertise = advertise; self.stateChanged = stateChanged; self.accept = accept
    }

    public func start() { queue.async { self.listen(on: self.requested) } }

    public func stop() { queue.async { self.stopped = true; self.source?.cancel(); self.source = nil; self.unregister() } }

    private func listen(on wanted: UInt16) {
        guard !stopped, source == nil else { return }
        guard let (fd, port) = Self.open(port: wanted) else {
            // Another program may hold the preferred port. Bonjour announces whichever one we get.
            stateChanged(nil)
            queue.asyncAfter(deadline: .now() + 3) { self.listen(on: 0) }
            return
        }
        self.port = port
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self] in self?.acceptAll(fd) }
        s.setCancelHandler { Darwin.close(fd) }
        source = s
        s.resume()
        stateChanged(port)
        register()
    }

    /// A listening socket for IPv4 and IPv6.
    private static func open(port: UInt16) -> (Int32, UInt16)? {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var a = sockaddr_in6(), size = socklen_t(MemoryLayout<sockaddr_in6>.size)
        a.sin6_len = UInt8(size); a.sin6_family = sa_family_t(AF_INET6); a.sin6_port = port.bigEndian; a.sin6_addr = in6addr_any
        let ok = set(fd, IPPROTO_IPV6, IPV6_V6ONLY, 0) && set(fd, SOL_SOCKET, SO_REUSEADDR, 1)
            && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
            && withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && Darwin.listen(fd, 64) == 0 && getsockname(fd, $0, &size) == 0
            } }
        guard ok else { Darwin.close(fd); return nil }
        return (fd, UInt16(bigEndian: a.sin6_port))
    }

    private func acceptAll(_ listening: Int32) {
        while true {
            var a = sockaddr_in6(), size = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let fd = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listening, $0, &size) } }
            if fd < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                if errno != EWOULDBLOCK, let s = source {   // for example, too many open files: pause instead of spinning
                    s.suspend(); queue.asyncAfter(deadline: .now() + 1) { s.resume() }
                }
                return
            }
            guard Self.isLocal(withUnsafeBytes(of: a.sin6_addr) { [UInt8]($0) }) else { Darwin.close(fd); continue }
            if let stream = SocketStream.open(fd) { accept(stream) }
        }
    }

    // MARK: Bonjour

    private func register() {
        guard advertise, !stopped, service == nil else { return }
        // The name is random, so it does not reveal whose Mac this is.
        let name = UUID().uuidString.prefix(8).lowercased()
        var ref: DNSServiceRef?
        let e = DNSServiceRegister(&ref, 0, 0, name, Self.serviceType, nil, nil, port.bigEndian, 0, nil, { _, _, error, _, _, _, context in
            guard error != kDNSServiceErr_NoError, let context else { return }
            Unmanaged<WiFiListener>.fromOpaque(context).takeUnretainedValue().registerAgain()
        }, Unmanaged.passUnretained(self).toOpaque())
        guard e == kDNSServiceErr_NoError, let ref else { registerAgain(); return }
        service = ref
        if DNSServiceSetDispatchQueue(ref, queue) != kDNSServiceErr_NoError { registerAgain() }
    }

    /// The system's Bonjour service can restart, or refuse until the user allows local network access.
    private func registerAgain() {
        queue.async { [weak self] in self?.unregister() }
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.register() }
    }

    private func unregister() { if let s = service { service = nil; DNSServiceRefDeallocate(s) } }

    deinit { source?.cancel(); unregister() }

    // MARK: Addresses

    /// `b` is an IPv6 address, or an IPv4 one in its IPv6 form (::ffff:a.b.c.d).
    public static func isLocal(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return false }
        if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {
            let v = b[12...].map { $0 }
            return v[0] == 127 || v[0] == 10 || (v[0] == 169 && v[1] == 254) || (v[0] == 172 && 16...31 ~= v[1]) || (v[0] == 192 && v[1] == 168)
        }
        let loopback = b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1
        return loopback || (b[0] == 0xfe && b[1] & 0xc0 == 0x80) || b[0] & 0xfe == 0xfc
    }

    fileprivate static func set(_ fd: Int32, _ level: Int32, _ option: Int32, _ value: Int32) -> Bool {
        var v = value
        return setsockopt(fd, level, option, &v, socklen_t(MemoryLayout<Int32>.size)) == 0
    }
}

/// A connected socket. Reads and writes block on their own queues; `close` wakes both.
public final class SocketStream: ByteStream, @unchecked Sendable {
    private let fd: Int32
    private let reads = DispatchQueue(label: "tandem.wifi.read"), writes = DispatchQueue(label: "tandem.wifi.write")

    /// Takes ownership of `fd`.
    private init(_ fd: Int32) { self.fd = fd }

    /// Returns nil and closes `fd` if the other side has already gone.
    static func open(_ fd: Int32) -> SocketStream? {
        let set = WiFiListener.set
        guard fcntl(fd, F_SETFL, 0) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              set(fd, SOL_SOCKET, SO_NOSIGPIPE, 1),       // a lost connection must not end the app
              set(fd, SOL_SOCKET, SO_KEEPALIVE, 1), set(fd, IPPROTO_TCP, TCP_KEEPALIVE, 30),
              set(fd, SOL_SOCKET, SO_SNDBUF, 512 * 1024), // so copied text does not wait behind much of a file
              set(fd, IPPROTO_TCP, TCP_NODELAY, 1) else { Darwin.close(fd); return nil }
        return SocketStream(fd)
    }

    // Every pending read or write holds `self`, so the number cannot be reused under one.
    deinit { Darwin.close(fd) }

    public func read(exactly count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            reads.async {
                var data = Data(count: count), got = 0
                while got < count {
                    let n = data.withUnsafeMutableBytes { recv(self.fd, $0.baseAddress! + got, count - got, 0) }
                    if n > 0 { got += n } else if n < 0, errno == EINTR { continue } else { done.resume(throwing: TandemError.closed); return }
                }
                done.resume(returning: data)
            }
        }
    }

    public func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            writes.async {
                var sent = 0
                while sent < data.count {
                    let n = data.withUnsafeBytes { send(self.fd, $0.baseAddress! + sent, data.count - sent, 0) }
                    if n > 0 { sent += n } else if n < 0, errno == EINTR { continue } else { done.resume(throwing: TandemError.closed); return }
                }
                done.resume()
            }
        }
    }

    public func close() { shutdown(fd, SHUT_RDWR) }
}
