import AppKit
import Combine
import CryptoKit
import SwiftUI
import TandemCore

/// Takes files dropped on it or on anything inside it. macOS lets the sandboxed app read files that arrive this way.
private class DropView: NSView {
    var onDrop: (([URL]) -> Void)?
    var onHover: ((Bool) -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); registerForDraggedTypes([.fileURL]) }
    required init?(coder: NSCoder) { nil }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { onHover?(true); return .copy }
    override func draggingExited(_ s: NSDraggingInfo?) { onHover?(false) }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        onHover?(false)
        let urls = s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        onDrop?(urls)
        return !urls.isEmpty
    }
}

/// Lies over the menu bar button. Clicks go to the button below.
private final class IconDropView: DropView { override func hitTest(_ p: NSPoint) -> NSView? { nil } }

/// The box under the icon. All of it takes files.
private final class BoxController: NSViewController {
    private let host: NSHostingController<PopoverView>, drop = DropView(frame: .zero)
    init(_ root: PopoverView, onDrop: @escaping ([URL]) -> Void, onHover: @escaping (Bool) -> Void) {
        host = NSHostingController(rootView: root)
        super.init(nibName: nil, bundle: nil)
        host.sizingOptions = .preferredContentSize
        drop.onDrop = onDrop; drop.onHover = onHover
    }
    required init?(coder: NSCoder) { nil }
    override func loadView() {
        view = drop
        addChild(host)
        host.view.frame = drop.bounds
        host.view.autoresizingMask = [.width, .height]
        drop.addSubview(host.view)
        preferredContentSize = host.preferredContentSize
    }
    override func preferredContentSizeDidChange(for c: NSViewController) { preferredContentSize = c.preferredContentSize }
}

@main @MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = Model()
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var watcher: Any?, clicks: Any?
    private var pinned = false    // opened by the user, so it stays until they close it
    private var dropped = false
    private var dragTimer: Timer?

    static func main() {
        let app = NSApplication.shared, d = AppDelegate()
        app.delegate = d
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(d) { app.run() }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let button = item.button!
        button.action = #selector(toggle); button.target = self
        let drop = IconDropView(frame: button.bounds)
        drop.autoresizingMask = [.width, .height]
        drop.onDrop = { [weak self] in self?.receive($0); self?.show() }
        drop.onHover = { [weak self, weak button] inside in button?.highlight(inside); if inside { self?.dragArrived() } }
        button.addSubview(drop)
        updateIcon()
        watcher = model.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.updateIcon() } }

        popover.contentViewController = BoxController(
            PopoverView(model: model, chooseFiles: { [weak self] in self?.chooseFiles() }, close: { [weak self] in self?.popover.performClose(nil) }),
            onDrop: { [weak self] in self?.receive($0) }, onHover: { [weak self] in self?.model.dropTargeted = $0 })
        // Not .transient: that closes on any click elsewhere, including the one that starts dragging a file here.
        popover.behavior = .applicationDefined
        clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.clickedElsewhere() }
        }
        NotificationCenter.default.addObserver(forName: .showPopover, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.show() }
        }
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        model.start()
        #if TESTHOOKS
        TestHooks.start(model, self)
        #else
        if !model.isPaired { show(pinned: true) }
        #endif
    }

    private func updateIcon() {
        let name = model.isConnected ? "laptopcomputer.and.iphone" : "laptopcomputer.slash"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: model.isConnected ? "Tandem, connected" : "Tandem, not connected")
        image?.isTemplate = true
        item.button?.image = image
    }

    @objc private func toggle() { popover.isShown ? popover.performClose(nil) : show(pinned: true) }

    private func show(pinned: Bool = false, activate: Bool = true) {
        guard let b = item.button, !popover.isShown else { return }
        self.pinned = pinned
        if activate { NSApp.activate() }
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        if activate { popover.contentViewController?.view.window?.makeKey() }
    }

    private func receive(_ urls: [URL]) { dropped = true; model.send(files: urls) }

    /// A box that opened by itself goes away at the next click elsewhere.
    private func clickedElsewhere() {
        guard popover.isShown, !pinned, dragTimer == nil else { return }
        if let icon = item.button?.window?.frame, icon.contains(NSEvent.mouseLocation) { return }   // `toggle` handles it
        popover.performClose(nil)
    }

    /// Files are being dragged over the icon: open the box, and close it again if they are dropped somewhere else.
    private func dragArrived() {
        guard !popover.isShown else { return }
        dropped = false
        show(activate: false)   // the app the files come from keeps the drag
        dragTimer?.invalidate()
        dragTimer = .scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] t in MainActor.assumeIsolated {
            guard let self else { t.invalidate(); return }
            guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
            t.invalidate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {   // the drop arrives just after the button is released
                self.dragTimer = nil
                if !self.dropped, !self.pinned { self.popover.performClose(nil) }
            }
        } }
        RunLoop.main.add(dragTimer!, forMode: .common)
    }

    private func chooseFiles() {
        popover.performClose(nil)
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true; p.canChooseDirectories = true; p.prompt = "Send"
        NSApp.activate()
        if p.runModal() == .OK { model.send(files: p.urls); show() }
    }

    #if TESTHOOKS
    func testBox(_ what: String) -> String {
        switch what {
        case "paired": model.isPaired = true
        case "click": toggle()
        case "auto": show()
        case "elsewhere": clickedElsewhere()
        case "drag": dragArrived()
        case "drop box", "drop icon":   // what macOS does for a drop at this point, with files another program put on a pasteboard
            guard let w = what == "drop box" ? popover.contentViewController?.view.window : item.button?.window, let c = w.contentView else { return "no window" }
            var v = what == "drop box" ? c.hitTest(NSPoint(x: c.frame.midX, y: c.frame.midY + 30)) : item.button?.subviews.last
            while let x = v, x.registeredDraggedTypes.isEmpty { v = x.superview }
            guard let v else { return "nothing here takes files" }
            let d = TestDrag(w); let op = v.draggingEntered(d); let lit = model.dropTargeted
            return "op=\(op == .copy) lit=\(lit) took=\(v.performDragOperation(d)) open=\(popover.isShown) problem=\(model.problem ?? "-") files=\(model.transfers.map(\.name))"
        default: break
        }
        let i = item.button?.window?.frame ?? .zero, w = popover.contentViewController?.view.window?.frame ?? .zero
        return "open=\(popover.isShown) pinned=\(pinned) active=\(NSApp.isActive) icon=\(i) box=\(w) files=\(model.transfers.map(\.name))"
    }
    #endif

    /// Finder: right-click, Services, Send to Phone with Tandem.
    @objc func sendToPhone(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        model.send(files: board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
        show()
    }
}

#if TESTHOOKS
private final class TestDrag: NSObject, NSDraggingInfo {
    let window: NSWindow
    init(_ w: NSWindow) { window = w }
    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { NSPoint(x: window.frame.width / 2, y: window.frame.height / 2) }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { NSPasteboard(name: .init("tandem.test.drag")) }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to p: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

/// Drives a test build over stdin. Compiled only by `build-app.sh test`, never into the real app.
@MainActor enum TestHooks {
    static func start(_ m: Model, _ app: AppDelegate) {
        setvbuf(stdout, nil, _IOLBF, 0)
        var last = ""
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in MainActor.assumeIsolated {
            let t = m.transfers.first
            let now = "STATE port=\(m.port ?? 0) paired=\(m.isPaired) wifi=\(m.wifi != nil) pairing=\(m.pairing) phone=\(m.phoneName) problem=\(m.problem ?? "-") transfer=\(t.map { "\($0.name):\($0.state)" } ?? "-")"
            if now != last { print(now); last = now }
        } }
        Thread.detachNewThread {
            while let line = readLine() {
                let p = line.split(separator: " ", maxSplits: 1).map(String.init) + [""]
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    switch p[0] {
                    case "pair": m.startPairing()
                    case "box": print("BOX \(app.testBox(p[1]))")
                    case "yes": m.answerPairing(true)
                    case "no": m.answerPairing(false)
                    case "unpair": m.unpair()
                    case "file": m.send(files: [URL(filePath: p[1])])
                    case "copy", "secret":
                        m.clipboard.board.clearContents()
                        m.clipboard.board.setString(String(decoding: Data(base64Encoded: p[1])!, as: UTF8.self), forType: .string)
                        if p[0] == "secret" { m.clipboard.board.setString("", forType: .init("org.nspasteboard.ConcealedType")) }
                    case "paste": print("PASTE \(Data((m.clipboard.read() ?? "").utf8).base64EncodedString())")
                    case "make":   // name size
                        let a = p[1].split(separator: " ").map(String.init), u = FileManager.default.temporaryDirectory.appending(path: a[0])
                        var d = Data(count: Int(a[1])!); d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
                        try? d.write(to: u); print("MADE \(SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined())"); m.send(files: [u])
                    case "qr":   // the QR code as the window shows it, centred on a camera-sized picture
                        // The emulator reaches this Mac at 10.0.2.2, which the firewall treats as this Mac itself.
                        guard case .showing(let uri, _) = m.pairing, let qr = PairCode.image((uri.components(separatedBy: "&h=").first ?? "") + "&h=10.0.2.2:\(m.port ?? 0)"),
                              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1280, pixelsHigh: 960, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
                        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                        NSGraphicsContext.current?.imageInterpolation = .none
                        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 1280, height: 960).fill()
                        qr.draw(in: NSRect(x: 100, y: 310, width: 340, height: 340)); NSGraphicsContext.restoreGraphicsState()
                        print("QR \(rep.representation(using: .png, properties: [:])!.base64EncodedString())")
                    case "shot":   // draws the window's contents to a picture
                        let h = NSHostingView(rootView: PopoverView(model: m, chooseFiles: {}, close: {}).background(Color(nsColor: .windowBackgroundColor)))
                        h.frame = NSRect(origin: .zero, size: h.fittingSize)
                        let w = NSWindow(contentRect: h.frame, styleMask: .borderless, backing: .buffered, defer: false); w.contentView = h; h.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                        if let r = h.bitmapImageRepForCachingDisplay(in: h.bounds) { h.cacheDisplay(in: h.bounds, to: r); print("SHOT \(r.representation(using: .png, properties: [:])!.base64EncodedString())") }
                    case "take":   // prints a received file's hash, then deletes it
                        let u = SessionBridge.folder.appending(path: p[1])
                        let h = (try? Data(contentsOf: u)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? "none"
                        print("TOOK \(h) quarantined=\(getxattr(u.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)"); try? FileManager.default.removeItem(at: u)
                    case "read": print("READ \(FileManager.default.contents(atPath: p[1]) == nil ? "blocked" : "allowed")")
                    default: break
                    }
                } }
            }
            exit(0)
        }
    }
}
#endif
