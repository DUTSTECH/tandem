import AppKit
import CryptoKit
import ServiceManagement
import SwiftUI
import TandemCore
import UserNotifications

@MainActor final class Transfer: ObservableObject, Identifiable {
    enum State: Equatable { case waiting, moving, done, failed(String) }
    let id = UUID()
    let name: String, outgoing: Bool
    var source: URL?      // outgoing
    var temporary = false // delete `source` afterwards
    var remoteID: UInt64? // incoming
    @Published var url: URL?
    @Published var state: State = .waiting
    @Published var fraction = 0.0
    var size: UInt64 = 0
    var attempts = 0
    var task: Task<Void, Never>?
    init(name: String, outgoing: Bool) { self.name = name; self.outgoing = outgoing }
}

@MainActor final class Model: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    enum Pairing: Equatable { case idle, showing(uri: String, expires: Date), confirming(code: String), failed(String) }

    @Published var isPaired = false
    @Published var phoneName = UserDefaults.standard.string(forKey: "phoneName") ?? "Phone"
    @Published var wifi: Session?
    @Published var bluetooth: Session?
    @Published var bluetoothState = BluetoothListener.State.starting
    @Published var port: UInt16?
    @Published var transfers: [Transfer] = []
    @Published var pairing = Pairing.idle
    @Published var problem: String?
    @Published var dropTargeted = false
    @Published var confirmUnpair = false
    @Published var clipboardNote: String?
    @Published var autoClipboard = UserDefaults.standard.object(forKey: "autoClipboard") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoClipboard, forKey: "autoClipboard"); updateClipboard() }
    }
    @Published var opensAtLogin = SMAppService.mainApp.status == .enabled

    static let bothLinksLimit = 64 * 1024
    let secrets = Secrets()
    let clipboard = Clipboard()
    private let gate = HandshakeGate()
    private var wifiListener: WiFiListener!
    private var bluetoothListener: BluetoothListener?
    private var pairAnswer: CheckedContinuation<Bool, Never>?
    private var pairStream: SecureChannel?
    private var lastSeqOut: UInt64 = 0
    private var lastSeqIn: UInt64 = 0
    private var pendingClip: (text: String, seq: UInt64, at: Date)?
    private var sending = false
    lazy var bridge = SessionBridge(self)

    var isConnected: Bool { wifi != nil || bluetooth != nil }

    func start() {
        Task.detached { FileReceiver.removeStaleParts(in: SessionBridge.folder) }   // may wait for security software
        do {
            let key = try KeyStore.load()
            secrets.setLink(key); isPaired = key != nil
        } catch { problem = "Tandem could not read its key from the keychain. Quit and open it again, and choose Allow if asked." }
        #if TESTHOOKS
        let advertise = false
        #else
        let advertise = true
        #endif
        wifiListener = WiFiListener(port: advertise ? WiFiListener.preferredPort : 47899, advertise: advertise, stateChanged: { p in Task { @MainActor in self.port = p } }) { [weak self] s in self?.admit(s, bluetooth: false) }
        #if TESTHOOKS
        if TestHooks.driven { wifiListener.start() }
        #else
        wifiListener.start()
        #endif
        if advertise { bluetoothListener = BluetoothListener(stateChanged: { s in Task { @MainActor in self.bluetoothState = s } }) { [weak self] s in self?.admit(s, bluetooth: true) } }
        bluetoothListener?.use(key: secrets.key(for: .link))
        if let b = bluetoothListener {
            let c = NSWorkspace.shared.notificationCenter
            c.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in b.willSleep() }
            c.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in b.didWake() }
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in b.quit() }
        }
        clipboard.onCopy = { [weak self] in self?.send(clip: $0) }
        updateClipboard()
        UNUserNotificationCenter.current().delegate = self
    }

    private func updateClipboard() { isPaired && autoClipboard ? clipboard.start() : clipboard.stop() }

    // MARK: Connections

    private nonisolated func admit(_ stream: ByteStream, bluetooth: Bool) {
        let secrets = self.secrets
        gate.admit(stream, seconds: bluetooth ? 20 : 8, secret: { secrets.key(for: $0) }) { [weak self] result in
            guard let self, let result else { return }
            if result.mode == .pair { guard await self.confirmPairing(result) else { result.channel.close(); return } }
            await self.run(Session(channel: result.channel, bluetooth: bluetooth, handler: await self.bridge))
        }
    }

    private func run(_ s: Session) async {
        (s.isBluetooth ? bluetooth : wifi)?.close()
        if s.isBluetooth { bluetooth = s } else { wifi = s }
        if let c = pendingClip, c.at.timeIntervalSinceNow > -300 { Task { try? await s.sendClip(c.text, seq: c.seq) } }
        let running = Task { await s.run(name: Host.current().localizedName ?? "Mac") }
        pump()
        await running.value
        if s.isBluetooth { if bluetooth === s { bluetooth = nil } } else if wifi === s { wifi = nil }
    }

    private func closeAll() { wifi?.close(); bluetooth?.close(); wifi = nil; bluetooth = nil }

    // MARK: Pairing

    func startPairing() {
        let expires = Date().addingTimeInterval(120)
        let secret = secrets.startPairing(seconds: 120)
        bluetoothListener?.use(key: secret)
        let s = secret.bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let hosts = Self.localAddresses().map { "\($0):\(port ?? 0)" }.joined(separator: ",")
        pairing = .showing(uri: "tandem://pair?v=1&s=\(s)&h=\(port == nil ? "" : hosts)", expires: expires)
        Task {
            try? await Task.sleep(for: .seconds(120))
            if case .showing(_, expires) = pairing { cancelPairing() }
        }
    }

    func cancelPairing() {
        secrets.endPairing()
        pairing = .idle
        answerPairing(false)
        bluetoothListener?.use(key: secrets.key(for: .link))
    }

    func answerPairing(_ ok: Bool) { pairAnswer?.resume(returning: ok); pairAnswer = nil }

    private func confirmPairing(_ r: HandshakeResult) async -> Bool {
        // The QR code works once: only the first connection gets this far.
        guard case .showing = pairing, secrets.endPairing() else { return false }
        pairing = .confirming(code: r.checkCode)
        pairStream = r.channel
        NotificationCenter.default.post(name: .showPopover, object: nil)
        let ok = await withCheckedContinuation { c in
            pairAnswer = c
            Task { try? await Task.sleep(for: .seconds(60)); if self.pairStream === r.channel { self.answerPairing(false) } }
        }
        pairStream = nil
        defer { bluetoothListener?.use(key: secrets.key(for: .link)); updateClipboard() }
        guard ok else { pairing = .idle; return false }
        do {
            try KeyStore.save(r.newLinkKey)
            try await r.channel.send(Data([11]))   // PAIR_OK
            closeAll()
            secrets.setLink(r.newLinkKey); isPaired = true; lastSeqIn = 0; pairing = .idle; problem = nil
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) }
            return true
        } catch {
            if let old = secrets.key(for: .link) { try? KeyStore.save(old) } else { try? KeyStore.delete() }
            pairing = .failed("The phone disconnected before pairing finished. Try again.")
            return false
        }
    }

    func unpair() {
        let sessions = [wifi, bluetooth].compactMap { $0 }
        Task { for s in sessions { try? await s.sendUnpair(); s.close() } }
        forget()
    }

    fileprivate func forget() {
        do { try KeyStore.delete() } catch { problem = "The old key could not be removed from the keychain." }
        secrets.setLink(nil); isPaired = false; pendingClip = nil
        bluetoothListener?.use(key: nil)
        updateClipboard()
    }

    private static func localAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var out: [String] = []
        var p = list
        while let i = p?.pointee {
            p = i.ifa_next
            guard let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), String(cString: i.ifa_name).hasPrefix("en") else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a, socklen_t(a.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: name))
            }
        }
        return Array(out.prefix(6))
    }

    // MARK: Clipboard

    func sendClipboardNow() {
        guard let t = clipboard.read(), !t.isEmpty else { note("There is no text on the clipboard."); return }
        send(clip: t)
        note(isConnected ? "Clipboard sent" : "Will send when the phone connects")
    }

    private func send(clip text: String) {
        guard isPaired else { return }
        guard text.utf8.count <= Session.maxClip else { note("Copied text over 1 MB is not sent."); return }
        lastSeqOut = max(lastSeqOut + 1, UInt64(Date().timeIntervalSince1970 * 1000))
        let seq = lastSeqOut
        pendingClip = (text, seq, Date())
        let to = text.utf8.count <= Self.bothLinksLimit ? [wifi, bluetooth] : [wifi ?? bluetooth]
        for s in to.compactMap({ $0 }) { Task { try? await s.sendClip(text, seq: seq) } }
    }

    fileprivate func received(clip text: String, seq: UInt64) {
        guard seq > lastSeqIn else { return }
        lastSeqIn = seq
        pendingClip = nil
        clipboard.write(text)
        note("Copied from \(phoneName)")
        notify(title: "Copied from \(phoneName)", body: "Ready to paste.", url: nil)
    }

    func note(_ s: String) {
        clipboardNote = s
        Task { try? await Task.sleep(for: .seconds(4)); if clipboardNote == s { clipboardNote = nil } }
    }

    // MARK: Files

    func send(files urls: [URL]) {
        guard isPaired else { problem = "Pair your phone first."; return }
        for url in urls {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), FileManager.default.isReadableFile(atPath: url.path) else {
                problem = "Tandem could not open \(url.lastPathComponent)."; continue
            }
            let t = Transfer(name: isFolder.boolValue ? url.lastPathComponent + ".zip" : url.lastPathComponent, outgoing: true)
            transfers.insert(t, at: 0)
            if isFolder.boolValue {
                Task.detached {
                    let zip = Self.zip(url)
                    await MainActor.run {
                        if let zip { t.source = zip; t.temporary = true; self.pump() } else { t.state = .failed("The folder could not be compressed") }
                    }
                }
            } else { t.source = url }
        }
        trim()
        pump()
    }

    private nonisolated static func zip(_ folder: URL) -> URL? {
        var out: URL?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: nil) { z in
            let d = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            let target = d.appending(path: folder.lastPathComponent + ".zip")
            guard (try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)) != nil,
                  (try? FileManager.default.copyItem(at: z, to: target)) != nil else { return }
            out = target
        }
        return out
    }

    /// Sends waiting files one after another over the best link available.
    private func pump() {
        guard !sending, let t = transfers.last(where: { $0.outgoing && $0.state == .waiting && $0.source != nil }), let url = t.source else { return }
        let size = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard let s = wifi ?? (size <= Session.maxBluetoothFile ? bluetooth : nil) else { return }   // waits for a link
        sending = true
        t.size = size; t.state = .moving; t.attempts += 1
        t.task = Task {
            do {
                try await s.sendFile(url) { done, total in
                    let f = Double(done) / Double(max(total, 1))
                    Task { @MainActor in if f - t.fraction > 0.01 || f == 1 { t.fraction = f } }
                }
                t.fraction = 1; t.state = .done
            } catch is CancellationError { t.state = .failed("Cancelled") } catch TandemError.rejected {
                t.state = .failed("The phone could not save it")
            } catch {
                let stillThere = FileManager.default.isReadableFile(atPath: url.path)
                t.fraction = 0
                t.state = stillThere && t.attempts < 4 && !Task.isCancelled ? .waiting : .failed(stillThere ? "The connection was lost" : "The file could not be read")
                if t.state == .waiting { try? await Task.sleep(for: .seconds(1)) }
            }
            if t.temporary, t.state != .waiting { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            sending = false
            pump()
        }
    }

    func cancel(_ t: Transfer) {
        if t.state == .waiting { t.state = .failed("Cancelled") } else { t.task?.cancel() }
    }

    func clearFinished() { transfers.removeAll { $0.state != .moving && $0.state != .waiting } }
    private func trim() { while transfers.count > 30, let i = transfers.lastIndex(where: { $0.state != .moving && $0.state != .waiting }) { transfers.remove(at: i) } }

    fileprivate func receiving(_ id: UInt64, name: String, done: UInt64, size: UInt64) {
        let t = transfers.first { $0.remoteID == id } ?? {
            let t = Transfer(name: name, outgoing: false)
            t.remoteID = id; t.state = .moving; transfers.insert(t, at: 0); trim(); return t
        }()
        t.size = size; t.fraction = Double(done) / Double(max(size, 1))
    }

    fileprivate func received(_ id: UInt64, name: String, url: URL?) {
        if transfers.first(where: { $0.remoteID == id }) == nil { receiving(id, name: name, done: 0, size: 0) }
        guard let t = transfers.first(where: { $0.remoteID == id }) else { return }
        t.remoteID = nil; t.url = url; t.fraction = 1
        t.state = url == nil ? .failed("The transfer was interrupted") : .done
        if let url { notify(title: "Received \(url.lastPathComponent)", body: "Saved in Downloads. Click to show it.", url: url) }
    }

    // MARK: Notifications and settings

    private func notify(title: String, body: String, url: URL?) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body
        if let url { c.userInfo = ["path": url.path] }
        UNUserNotificationCenter.current().add(.init(identifier: url == nil ? "clipboard" : UUID().uuidString, content: c, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        guard let path = r.notification.request.content.userInfo["path"] as? String else { return }
        await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)]) }   // shows it, never opens it
    }
    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions { [.banner] }

    func setOpensAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { problem = "macOS did not allow that change. Check Login Items in System Settings." }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    fileprivate func hello(_ name: String) { phoneName = name; UserDefaults.standard.set(name, forKey: "phoneName") }
}

/// Moves session callbacks onto the main actor, in order.
final class SessionBridge: SessionHandler, @unchecked Sendable {
    #if TESTHOOKS
    static let folder = FileManager.default.temporaryDirectory
    #else
    static let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    #endif
    private weak var model: Model?
    init(_ m: Model) { model = m }
    private func main(_ f: @escaping @MainActor (Model) -> Void) {
        DispatchQueue.main.async { [weak model] in MainActor.assumeIsolated { if let model { f(model) } } }
    }
    private let lock = NSLock()
    private var lastUpdate: [UInt64: ContinuousClock.Instant] = [:]

    func session(_ s: Session, hello name: String) { main { $0.hello(name) } }
    func session(_ s: Session, clip text: String, seq: UInt64) { main { $0.received(clip: text, seq: seq) } }
    func session(_ s: Session, offered name: String, size: UInt64) throws -> FileReceiver {
        do { return try FileReceiver(folder: Self.folder, rawName: name, size: size) } catch {
            let why = error as? TandemError == .noSpace ? "There is not enough free space for \(FileNames.clean(name))."
                : "macOS or your security software stopped Tandem from saving to Downloads. If you use Bitdefender, allow Tandem in it, then send the file again."
            main { $0.problem = why }
            throw error
        }
    }
    func session(_ s: Session, id: UInt64, received: UInt64, of size: UInt64, name: String) {
        let due = lock.withLock {
            guard (lastUpdate[id].map { $0.duration(to: .now) > .milliseconds(100) }) ?? true else { return false }
            lastUpdate[id] = .now; return true
        }
        if due { main { $0.receiving(id, name: name, done: received, size: size) } }
    }
    func session(_ s: Session, id: UInt64, saved url: URL?, name: String) {
        _ = lock.withLock { lastUpdate.removeValue(forKey: id) }
        main { $0.received(id, name: name, url: url) }
    }
    func sessionUnpaired(_ s: Session) { s.close(); main { $0.forget() } }
}

extension Notification.Name { static let showPopover = Notification.Name("tandem.showPopover") }
