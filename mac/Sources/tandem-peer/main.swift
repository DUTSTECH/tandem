// Test helper: the Mac side without a UI, driven over stdin and stdout.
// Usage: tandem-peer <link key hex> <pairing secret hex or -> <folder> [bt-limits]
import CryptoKit
import Foundation
import TandemCore

if CommandLine.arguments.contains("channel-slot") {
    // A pretend macOS that, like the real one, keeps any channel that was open when the radio went off.
    var open: Set<UInt16> = [], leaked = 0, next: UInt16 = 192, slot = ChannelSlot(), bad = 0, most = 0
    func run(_ a: [ChannelSlot.Action]) {
        for x in a { switch x {
        case .publish: open.insert(next); next += 1; most = max(most, open.count + leaked); run(slot.published(next - 1))
        case .release(let p): if open.remove(p) == nil { bad += 1 }
        } }
    }
    func radioOff() { leaked += open.count; open = []; run(slot.radio(on: false)) }
    run(slot.radio(on: true))
    for _ in 0..<200 {
        run(slot.willSleep()); radioOff()
        for _ in 0..<5 { run(slot.radio(on: true)); run(slot.retry()); radioOff() }   // short wakes
        if Bool.random() { run(slot.radio(on: true)); run(slot.didWake()) } else { run(slot.didWake()); run(slot.radio(on: true)) }
        if open.count != 1 { bad += 1 }
    }
    let sleepOK = bad == 0 && leaked == 0 && most == 1
    for _ in 0..<50 { radioOff(); run(slot.radio(on: true)) }   // radio lost without warning
    let capOK = leaked + open.count <= ChannelSlot.maxUnreleased
    run(slot.quit())
    print("RESULT channel-slot: \([sleepOK, capOK, open.isEmpty].filter { $0 }.count) passed, \([sleepOK, capOK, open.isEmpty].filter { !$0 }.count) failed")
    exit(sleepOK && capOK && open.isEmpty ? 0 : 1)
}

if CommandLine.arguments.contains("wifi-announce") {   // announces itself for 8 seconds; look for it with dns-sd
    let l = WiFiListener(port: 47877, advertise: true, stateChanged: { print("PORT \($0 ?? 0)"); fflush(stdout) }, accept: { $0.close() })
    l.start(); Thread.sleep(forTimeInterval: 8); l.stop(); Thread.sleep(forTimeInterval: 0.5); print("STOPPED"); exit(0)
}
if CommandLine.arguments.contains("wifi-listener") {
    var good = 0, bad = 0
    func check(_ name: String, _ ok: Bool) { if ok { good += 1 } else { bad += 1; print("FAIL \(name)") } }
    func local(_ t: String) -> Bool { var a = in6_addr(); precondition(inet_pton(AF_INET6, t, &a) == 1); return WiFiListener.isLocal(withUnsafeBytes(of: a) { [UInt8]($0) }) }
    for t in ["::1", "::ffff:127.0.0.1", "::ffff:192.168.1.20", "::ffff:10.0.0.2", "::ffff:172.16.0.1", "::ffff:172.31.9.9", "::ffff:169.254.3.4", "fe80::1", "febf::1", "fd12::1"] { check("local \(t)", local(t)) }
    for t in ["::", "::ffff:8.8.8.8", "::ffff:172.15.0.1", "::ffff:172.32.0.1", "::ffff:192.169.1.1", "2001:db8::1", "fec0::1", "::8.8.8.8", "::192.168.1.1"] { check("not local \(t)", !local(t)) }
    final class Box: @unchecked Sendable { let lock = NSLock(); var ports: [UInt16?] = [], streams = 0 }
    let box = Box()
    func listener() -> WiFiListener { WiFiListener(port: 47877, advertise: false, stateChanged: { p in box.lock.withLock { box.ports.append(p) } }, accept: { s in box.lock.withLock { box.streams += 1 }; s.close() }) }
    func connect(_ host: String, _ port: UInt16) -> Int32 {
        let fd = socket(AF_INET6, SOCK_STREAM, 0); var a = sockaddr_in6(); a.sin6_len = 28; a.sin6_family = sa_family_t(AF_INET6); a.sin6_port = port.bigEndian; inet_pton(AF_INET6, host, &a.sin6_addr)
        var off: Int32 = 0; setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, 4)
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, 28) } }
        if r != 0 { close(fd); return -1 }; return fd
    }
    func files() -> Int { (0..<getdtablesize()).filter { fcntl($0, F_GETFD) != -1 }.count }
    let one = listener(); one.start(); Thread.sleep(forTimeInterval: 0.3)
    let before = files()
    // Hang up at once, over and over, including with a reset, from many threads.
    DispatchQueue.concurrentPerform(iterations: 2000) { i in
        let fd = connect(i % 2 == 0 ? "::1" : "::ffff:127.0.0.1", 47877); guard fd >= 0 else { return }
        if i % 3 == 0 { var l = linger(l_onoff: 1, l_linger: 0); setsockopt(fd, SOL_SOCKET, SO_LINGER, &l, socklen_t(MemoryLayout<linger>.size)) }
        close(fd)
    }
    Thread.sleep(forTimeInterval: 1)
    check("no open files left behind (\(before) then \(files()))", files() <= before + 2)
    let n = box.lock.withLock { box.streams }; let last = connect("::1", 47877); Thread.sleep(forTimeInterval: 0.3)
    check("still accepts after 2000 dropped connections", last >= 0 && box.lock.withLock { box.streams } == n + 1)
    let two = listener(); two.start(); Thread.sleep(forTimeInterval: 3.6)
    let p = box.lock.withLock { box.ports }
    check("a taken port moves to another one \(p)", p.count == 3 && p[0] == 47877 && p[1] == nil && p[2] != nil && p[2] != 47877)
    one.stop(); Thread.sleep(forTimeInterval: 0.3); check("stop closes the port", connect("::1", 47877) == -1)
    print("RESULT wifi-listener: \(good) passed, \(bad) failed"); exit(bad == 0 ? 0 : 1)
}

setvbuf(stdout, nil, _IOLBF, 0)
func key(_ hex: String) -> SymmetricKey? {
    guard hex.count == 64 else { return nil }
    var d = Data(), i = hex.startIndex
    while i < hex.endIndex { let j = hex.index(i, offsetBy: 2); d.append(UInt8(hex[i..<j], radix: 16)!); i = j }
    return SymmetricKey(data: d)
}
func hex(_ k: SymmetricKey) -> String { k.bytes.map { String(format: "%02x", $0) }.joined() }

final class Peer: SessionHandler, @unchecked Sendable {
    let folder: URL
    let lock = NSLock()
    var current: Session?
    init(_ f: URL) { folder = f }
    func session(_ s: Session, hello name: String) { print("HELLO \(name)") }
    func session(_ s: Session, clip text: String, seq: UInt64) { print("CLIP \(seq) \(Data(text.utf8).base64EncodedString())") }
    func session(_ s: Session, offered name: String, size: UInt64) throws -> FileReceiver {
        try FileReceiver(folder: folder, rawName: name, size: size)
    }
    func session(_ s: Session, id: UInt64, received: UInt64, of size: UInt64, name: String) {}
    func session(_ s: Session, id: UInt64, saved url: URL?, name: String) { print("SAVED \(url?.lastPathComponent ?? "-")") }
    func sessionUnpaired(_ s: Session) { print("UNPAIRED") }
}

let args = CommandLine.arguments
let link = key(args[1]), pairing = key(args[2]), bt = args.count > 4
let peer = Peer(URL(filePath: args[3], directoryHint: .isDirectory))

let gate = HandshakeGate()
@Sendable func admit(_ stream: ByteStream) {
    gate.admit(stream, seconds: 3, secret: { $0 == .link ? link : pairing }) { result in
        guard let r = result else { print("REFUSED"); return }
        print("OK \(r.mode.rawValue) \(r.checkCode) \(hex(r.newLinkKey))")
        let s = Session(channel: r.channel, bluetooth: bt, handler: peer)
        peer.lock.withLock { peer.current = s }
        if r.mode == .pair { try? await s.sendPairOK() }
        await s.run(name: "Test Mac")
        print("ENDED")
    }
}
if let link { print("IDS \(BluetoothIDs.service(link, day: 20809)) \(BluetoothIDs.port(link, day: 20809))") }
let listener = WiFiListener(port: 0, advertise: false, stateChanged: { print("PORT \($0 ?? 0)") }, accept: admit)
if bt {
    // The app's Bluetooth stream code, fed by a local socket in place of the radio.
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
    var n = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { precondition(bind(fd, $0, n) == 0 && listen(fd, 128) == 0 && getsockname(fd, $0, &n) == 0) } }
    print("PORT \(UInt16(bigEndian: a.sin_port))")
    Thread.detachNewThread {
        while true {
            let c = accept(fd, nil, nil)
            var r: Unmanaged<CFReadStream>?, w: Unmanaged<CFWriteStream>?
            CFStreamCreatePairWithSocket(nil, c, &r, &w)
            let i = r!.takeRetainedValue() as InputStream, o = w!.takeRetainedValue() as OutputStream
            for s in [i, o] as [Stream] { s.setProperty(true, forKey: .init(kCFStreamPropertyShouldCloseNativeSocket as String)) }
            admit(RunLoopStream(input: i, output: o, owner: nil))
        }
    }
} else { listener.start() }

Task.detached {
    while let line = readLine() {
        let p = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard let s = peer.lock.withLock({ peer.current }) else { continue }
        switch p[0] {
        case "clip": try? await s.sendClip(String(decoding: Data(base64Encoded: p[1])!, as: UTF8.self), seq: UInt64(Date().timeIntervalSince1970 * 1000))
        case "file":
            let t0 = Date()
            do { try await s.sendFile(URL(filePath: p[1])) { _, _ in }; print("SENT \(Int(Date().timeIntervalSince(t0) * 1000))") }
            catch { print("SENDFAIL \(error)") }
        case "unpair": try? await s.sendUnpair()
        default: break
        }
    }
    exit(0)
}
dispatchMain()
