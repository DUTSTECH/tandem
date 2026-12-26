import CoreBluetooth
import CryptoKit
import Foundation

/// Advertises a Bluetooth LE L2CAP channel. Bluetooth's own encryption is not relied on; see DESIGN.md.
public final class BluetoothListener: NSObject, CBPeripheralManagerDelegate, @unchecked Sendable {
    public enum State: Sendable { case starting, on, off, denied, unsupported, stuck }
    private let queue = DispatchQueue(label: "tandem.bluetooth")
    private var manager: CBPeripheralManager!
    private var slot = ChannelSlot()
    private var key: SymmetricKey?
    private var day: UInt32 = 0
    private var timer: DispatchSourceTimer?
    private let accept: @Sendable (ByteStream) -> Void
    private let stateChanged: @Sendable (State) -> Void

    public init(stateChanged: @escaping @Sendable (State) -> Void, accept: @escaping @Sendable (ByteStream) -> Void) {
        self.accept = accept; self.stateChanged = stateChanged
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: queue)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 60, repeating: 60)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.act(self.slot.retry())
            if self.day != BluetoothIDs.day() { self.advertise() }
        }
        t.resume()
        timer = t
    }

    /// The key that the advertised identifiers come from, or nil to stop advertising.
    public func use(key: SymmetricKey?) { queue.async { self.key = key; self.advertise() } }

    public func willSleep() { queue.sync { manager.stopAdvertising(); act(slot.willSleep()) } }
    public func didWake() { queue.async { self.act(self.slot.didWake()); self.advertise() } }
    public func quit() { queue.sync { manager.stopAdvertising(); act(slot.quit()) } }

    private func act(_ actions: [ChannelSlot.Action]) {
        for a in actions {
            switch a {
            // No Bluetooth-level pairing, so there are no extra prompts. SecureChannel authenticates both sides.
            case .publish: manager.publishL2CAPChannel(withEncryption: false)
            case .release(let p): manager.unpublishL2CAPChannel(p)
            }
        }
    }

    private func advertise() {
        guard manager.state == .poweredOn else { return }
        manager.stopAdvertising()
        manager.removeAllServices()
        guard let key, let psm = slot.psm else { return }
        day = BluetoothIDs.day()
        let id = CBUUID(nsuuid: BluetoothIDs.service(key, day: day))
        let service = CBMutableService(type: id, primary: true)
        service.characteristics = [CBMutableCharacteristic(type: CBUUID(nsuuid: BluetoothIDs.port(key, day: day)),
                                                           properties: .read, value: psm.bigEndianData, permissions: .readable)]
        manager.add(service)
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [id]])
    }

    public func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        switch p.state {
        case .poweredOn:
            stateChanged(.on)
            act(slot.radio(on: true))
        case .poweredOff: act(slot.radio(on: false)); stateChanged(.off)
        case .unauthorized: act(slot.radio(on: false)); stateChanged(.denied)
        case .unsupported: act(slot.radio(on: false)); stateChanged(.unsupported)
        default: act(slot.radio(on: false)); stateChanged(.starting)
        }
    }

    public func peripheralManager(_ p: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM, error: Error?) {
        guard error == nil else { slot.failed(); stateChanged(.stuck); return }
        act(slot.published(psm))
        stateChanged(.on)
        advertise()
    }

    public func peripheralManager(_ p: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let channel, error == nil else { return }
        accept(RunLoopStream(input: channel.inputStream, output: channel.outputStream, owner: channel))
    }
}

/// Bridges run-loop based streams, such as those of an L2CAP channel, to `ByteStream`. All state lives on that run loop.
public final class RunLoopStream: NSObject, ByteStream, StreamDelegate, @unchecked Sendable {
    private static let maxBuffer = 256 * 1024
    private static let runLoop: CFRunLoop = {
        final class Box: @unchecked Sendable { var loop: CFRunLoop? }
        let box = Box(), ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.loop = CFRunLoopGetCurrent()
            RunLoop.current.add(Port(), forMode: .default)   // keeps the loop alive
            ready.signal()
            while true { RunLoop.current.run(mode: .default, before: .distantFuture) }
        }
        thread.name = "tandem.l2cap"
        thread.start()
        ready.wait()
        return box.loop!
    }()

    private let owner: AnyObject?   // keeps the connection open
    private let input: InputStream, output: OutputStream
    private var buffer = Data()
    private var reader: (count: Int, done: CheckedContinuation<Data, Error>)?
    private var writes: [(data: Data, sent: Int, done: CheckedContinuation<Void, Error>)] = []
    private var closed = false

    public init(input: InputStream, output: OutputStream, owner: AnyObject?) {
        self.input = input; self.output = output; self.owner = owner
        super.init()
        onLoop {
            for s in [self.input, self.output] as [Stream] {
                s.delegate = self
                s.schedule(in: .current, forMode: .default)
                s.open()
            }
        }
    }

    private func onLoop(_ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(Self.runLoop, CFRunLoopMode.defaultMode.rawValue, work)
        CFRunLoopWakeUp(Self.runLoop)
    }

    public func read(exactly count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            onLoop {
                guard !self.closed, self.reader == nil else { done.resume(throwing: TandemError.closed); return }
                self.reader = (count, done)
                self.fill()
            }
        }
    }

    public func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            onLoop {
                guard !self.closed else { done.resume(throwing: TandemError.closed); return }
                self.writes.append((data, 0, done))
                self.drain()
            }
        }
    }

    public func close() { onLoop { self.shutDown() } }

    private func shutDown() {
        guard !closed else { return }
        closed = true
        for s in [input, output] as [Stream] { s.delegate = nil; s.close(); s.remove(from: .current, forMode: .default) }
        reader?.done.resume(throwing: TandemError.closed); reader = nil
        for w in writes { w.done.resume(throwing: TandemError.closed) }
        writes = []
    }

    private func fill() {
        var chunk = [UInt8](repeating: 0, count: 8192)
        // Stops reading at the cap, so an unauthenticated peer cannot use up memory.
        while !closed, buffer.count < Self.maxBuffer, input.hasBytesAvailable {
            let n = input.read(&chunk, maxLength: chunk.count)
            if n <= 0 { shutDown(); return }
            buffer.append(contentsOf: chunk[0..<n])
        }
        if let r = reader, buffer.count >= r.count {
            reader = nil
            let out = Data(buffer.prefix(r.count))
            buffer = Data(buffer.dropFirst(r.count))
            r.done.resume(returning: out)
        }
    }

    private func drain() {
        while !closed, let w = writes.first, output.hasSpaceAvailable {
            let n = w.data.dropFirst(w.sent).withUnsafeBytes { p in
                output.write(p.bindMemory(to: UInt8.self).baseAddress!, maxLength: p.count)
            }
            if n <= 0 { shutDown(); return }
            writes[0].sent += n
            if writes[0].sent == w.data.count { writes.removeFirst().done.resume() }
        }
    }

    public func stream(_ s: Stream, handle event: Stream.Event) {
        switch event {
        case .hasBytesAvailable: fill()
        case .hasSpaceAvailable: drain()
        case .errorOccurred, .endEncountered: shutDown()
        default: break
        }
    }
}
