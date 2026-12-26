import Foundation

enum MessageType: UInt8 {
    case hello = 1, ping, pong, clip, fileOffer, fileAccept, fileData, fileEnd, fileDone, fileCancel, pairOK, unpair
}

public protocol SessionHandler: AnyObject, Sendable {
    func session(_ s: Session, hello name: String)
    func session(_ s: Session, clip text: String, seq: UInt64)
    /// Return a receiver to accept the file, or throw to refuse it.
    func session(_ s: Session, offered name: String, size: UInt64) throws -> FileReceiver
    func session(_ s: Session, id: UInt64, received: UInt64, of size: UInt64, name: String)
    func session(_ s: Session, id: UInt64, saved url: URL?, name: String)
    func sessionUnpaired(_ s: Session)
}

/// The message layer on one authenticated link.
public actor Session {
    public nonisolated let isBluetooth: Bool
    public static let maxClip = 1 << 20
    public static let maxBluetoothFile: UInt64 = 2 << 20
    static let chunk = 60 * 1024
    static let maxIncoming = 8

    private let channel: SecureChannel
    private weak var handler: SessionHandler?
    private var incoming: [UInt64: (file: FileReceiver, name: String)] = [:]
    private var replies: [UInt64: CheckedContinuation<MessageType, Error>] = [:]
    private var clip: (seq: UInt64, data: Data)?
    private let clipLock = FIFOLock()
    private var lastReceived = ContinuousClock.now
    private var closed = false

    public init(channel: SecureChannel, bluetooth: Bool, handler: SessionHandler) {
        self.channel = channel; isBluetooth = bluetooth; self.handler = handler
    }

    /// Runs until the link ends.
    public func run(name: String) async {
        let keepAlive = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self, await self.checkAlive() else { return }
            }
        }
        defer { keepAlive.cancel(); shutDown() }
        do {
            var short = name
            while short.utf8.count > 64 { short.removeLast() }
            try await send(.hello, Data(short.utf8))
            while true {
                let message = try await channel.receive()
                lastReceived = .now
                try await handle(message)
            }
        } catch {}
    }

    private func checkAlive() async -> Bool {
        guard !closed, lastReceived.duration(to: .now) < .seconds(65) else { channel.close(); return false }
        try? await send(.ping)
        return true
    }

    private func shutDown() {
        closed = true
        channel.close()
        for (id, entry) in incoming { entry.file.abort(); handler?.session(self, id: id, saved: nil, name: entry.name) }
        incoming = [:]
        for r in replies.values { r.resume(throwing: TandemError.closed) }
        replies = [:]
    }

    public nonisolated func close() { channel.close() }

    private func send(_ type: MessageType, _ body: Data = Data()) async throws {
        try await channel.send(Data([type.rawValue]) + body)
    }

    // MARK: Receiving

    private func handle(_ message: Data) async throws {
        let m = Data(message)
        guard let type = MessageType(rawValue: m[0]) else { throw TandemError.malformed }
        var body = Reader(m.dropFirst())
        switch type {
        case .hello:
            guard body.remaining <= 64 else { throw TandemError.malformed }
            handler?.session(self, hello: FileNames.clean(try body.text()))
        case .ping: try body.end(); try await send(.pong)
        case .pong: try body.end()
        case .clip:
            let seq = try body.u64(), flags = try body.u8(), chunk = body.rest()
            guard flags <= 1 else { throw TandemError.malformed }
            if clip?.seq != seq { clip = (seq, Data()) }
            guard clip!.data.count + chunk.count <= Self.maxClip else { throw TandemError.tooLarge }
            clip!.data.append(chunk)
            if flags == 1 {
                guard let text = String(validating: clip!.data, as: UTF8.self) else { throw TandemError.malformed }
                clip = nil
                handler?.session(self, clip: text, seq: seq)
            }
        case .fileOffer:
            let id = try body.u64(), size = try body.u64()
            guard body.remaining <= 1024, incoming[id] == nil else { throw TandemError.malformed }
            let name = try body.text()
            guard incoming.count < Self.maxIncoming, !isBluetooth || size <= Self.maxBluetoothFile,
                  let file = try? handler?.session(self, offered: name, size: size) else {
                try await send(.fileCancel, id.bigEndianData + [1]); return
            }
            incoming[id] = (file, FileNames.clean(name))
            try await send(.fileAccept, id.bigEndianData)
        case .fileData:
            let id = try body.u64(), offset = try body.u64(), data = body.rest()
            guard let entry = incoming[id] else { return }   // cancelled a moment ago
            do { try entry.file.write(data, at: offset) } catch TandemError.malformed { throw TandemError.malformed } catch {
                drop(id); try await send(.fileCancel, id.bigEndianData + [2]); return
            }
            handler?.session(self, id: id, received: offset + UInt64(data.count), of: entry.file.size, name: entry.name)
        case .fileEnd:
            let id = try body.u64(); try body.end()
            guard let entry = incoming[id] else { return }
            do {
                let url = try entry.file.finish()
                incoming[id] = nil
                handler?.session(self, id: id, saved: url, name: entry.name)
                try await send(.fileDone, id.bigEndianData)
            } catch TandemError.malformed { throw TandemError.malformed } catch {
                drop(id); try await send(.fileCancel, id.bigEndianData + [2])
            }
        case .fileAccept, .fileDone:
            let id = try body.u64(); try body.end()
            replies.removeValue(forKey: id)?.resume(returning: type)
        case .fileCancel:
            let id = try body.u64(); _ = try body.u8(); try body.end()
            drop(id)
            cancelled.insert(id)
            replies.removeValue(forKey: id)?.resume(throwing: TandemError.rejected)
        case .unpair: try body.end(); handler?.sessionUnpaired(self)
        case .pairOK: throw TandemError.malformed   // only ever sent by the Mac
        }
    }

    private func drop(_ id: UInt64) {
        guard let entry = incoming.removeValue(forKey: id) else { return }
        entry.file.abort()
        handler?.session(self, id: id, saved: nil, name: entry.name)
    }

    // MARK: Sending

    public func sendPairOK() async throws { try await send(.pairOK) }
    public func sendUnpair() async throws { try await send(.unpair) }

    public func sendClip(_ text: String, seq: UInt64) async throws {
        let data = Data(text.utf8)
        guard data.count <= Self.maxClip else { throw TandemError.tooLarge }
        await clipLock.lock()
        do {
            var start = 0
            repeat {
                let end = min(start + Self.chunk, data.count)
                try await send(.clip, seq.bigEndianData + [end == data.count ? 1 : 0] + data[start..<end])
                start = end
            } while start < data.count
            await clipLock.unlock()
        } catch { await clipLock.unlock(); throw error }
    }

    private var cancelled: Set<UInt64> = []   // our outgoing transfers that the other side stopped

    private func reply(to id: UInt64, sending type: MessageType, _ body: Data) async throws -> MessageType {
        guard !closed else { throw TandemError.closed }
        return try await withCheckedThrowingContinuation { c in
            replies[id] = c
            Task {
                do { try await send(type, body) } catch { replies.removeValue(forKey: id)?.resume(throwing: error) }
            }
        }
    }

    public func sendFile(_ url: URL, progress: @Sendable (UInt64, UInt64) -> Void) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        guard !isBluetooth || size <= Self.maxBluetoothFile else { throw TandemError.tooLarge }
        var name = url.lastPathComponent
        while name.utf8.count > 1024 { name.removeFirst() }
        let id = UInt64.random(in: 1...UInt64.max)
        defer { cancelled.remove(id) }

        guard try await reply(to: id, sending: .fileOffer, id.bigEndianData + size.bigEndianData + Data(name.utf8)) == .fileAccept
        else { throw TandemError.malformed }
        do {
            var offset: UInt64 = 0
            while offset < size {
                try Task.checkCancellation()
                guard !cancelled.contains(id) else { throw TandemError.rejected }
                let want = Int(min(UInt64(Self.chunk), size - offset))
                guard let data = try handle.read(upToCount: want), !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                try await send(.fileData, id.bigEndianData + offset.bigEndianData + data)
                offset += UInt64(data.count)
                progress(offset, size)
            }
            guard try await reply(to: id, sending: .fileEnd, id.bigEndianData) == .fileDone else { throw TandemError.malformed }
        } catch {
            if !cancelled.contains(id) { try? await send(.fileCancel, id.bigEndianData + [0]) }
            throw error
        }
    }
}

/// Bounds-checked parsing of a message body.
struct Reader {
    private var data: Data
    init(_ d: Data) { data = Data(d) }
    var remaining: Int { data.count }
    mutating func u8() throws -> UInt8 {
        guard let b = data.first else { throw TandemError.malformed }
        data = Data(data.dropFirst()); return b
    }
    mutating func u64() throws -> UInt64 {
        guard data.count >= 8 else { throw TandemError.malformed }
        let v = data.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        data = Data(data.dropFirst(8)); return v
    }
    mutating func rest() -> Data { defer { data = Data() }; return data }
    mutating func text() throws -> String {
        guard let s = String(validating: rest(), as: UTF8.self) else { throw TandemError.malformed }
        return s
    }
    func end() throws { guard data.isEmpty else { throw TandemError.malformed } }
}
