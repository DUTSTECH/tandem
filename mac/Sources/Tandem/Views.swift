import CoreImage.CIFilterBuiltins
import SwiftUI
import TandemCore

struct PopoverView: View {
    @ObservedObject var model: Model
    var chooseFiles: () -> Void, close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let p = model.problem { Notice(text: p) { model.problem = nil } }
            switch model.pairing {
            case .showing(let uri, let expires): PairCode(model: model, uri: uri, expires: expires)
            case .confirming(let code): PairConfirm(model: model, code: code)
            case .failed(let why): Notice(text: why) { model.pairing = .idle }; content
            case .idle: content
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    @ViewBuilder private var content: some View {
        if model.isPaired { Home(model: model, chooseFiles: chooseFiles, close: close) } else { Welcome(model: model, close: close) }
    }
}

private struct CloseButton: View {
    let close: () -> Void
    var body: some View {
        Button("Close", systemImage: "xmark.circle.fill", action: close).labelStyle(.iconOnly).buttonStyle(.plain)
            .font(.title3).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
            .keyboardShortcut(.cancelAction).help("Close")
    }
}

private struct Notice: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Dismiss", systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(10).background(.orange.opacity(0.12), in: .rect(cornerRadius: 10))
    }
}

private struct Welcome: View {
    @ObservedObject var model: Model
    var close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("Pair your phone").font(.title3.bold()); Spacer(); CloseButton(close: close) }
            Text("Open Tandem on your phone, then scan the code this Mac shows.").foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button { model.startPairing() } label: { Text("Show code").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
            Footer(model: model)
        }
    }
}

struct PairCode: View {
    @ObservedObject var model: Model
    let uri: String, expires: Date
    var body: some View {
        VStack(spacing: 12) {
            Text("Scan with Tandem on your phone").font(.headline)
            if let qr = Self.image(uri) {
                Image(nsImage: qr).interpolation(.none).resizable().frame(width: 220, height: 220)
                    .padding(12).background(.white, in: .rect(cornerRadius: 12))
                    .accessibilityLabel("Pairing QR code")
            }
            TimelineView(.periodic(from: .now, by: 1)) { t in
                Text("Works once. Expires in \(max(0, Int(expires.timeIntervalSince(t.date)))) seconds.")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            Button("Cancel") { model.cancelPairing() }.keyboardShortcut(.cancelAction)
        }.frame(maxWidth: .infinity)
    }
    static func image(_ s: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(s.utf8); f.correctionLevel = "M"
        guard let o = f.outputImage, let c = CIContext().createCGImage(o, from: o.extent) else { return nil }
        return NSImage(cgImage: c, size: o.extent.size)
    }
}

private struct PairConfirm: View {
    @ObservedObject var model: Model
    let code: String
    var body: some View {
        VStack(spacing: 12) {
            Text("Does your phone show this number?").font(.headline)
            Text("\(code.prefix(3)) \(code.suffix(3))").font(.system(size: 40, weight: .semibold, design: .rounded)).monospacedDigit()
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
            Text("If the numbers differ, someone else may be trying to connect.").font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button { model.answerPairing(false) } label: { Text("No, cancel").frame(maxWidth: .infinity) }
                Button { model.answerPairing(true) } label: { Text("Yes, pair").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            }.controlSize(.large)
        }.frame(maxWidth: .infinity)
    }
}

private struct Home: View {
    @ObservedObject var model: Model
    var chooseFiles: () -> Void, close: () -> Void
    private var targeted: Bool { model.dropTargeted }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
          HStack(spacing: 12) {
            Image(systemName: "smartphone").font(.system(size: 24)).foregroundStyle(model.isConnected ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.phoneName).font(.headline).lineLimit(1)
                Text(status).font(.callout).foregroundStyle(.secondary)
            }
          }
          .accessibilityElement(children: .combine)
          Spacer(minLength: 0)
          CloseButton(close: close)
        }
        if let hint { Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }

        Button(action: chooseFiles) {
            VStack(spacing: 6) {
                Image(systemName: "arrow.up.doc").font(.title2)
                Text(targeted ? "Release to send" : "Drop files here, or click to choose").font(.callout)
            }
            .frame(maxWidth: .infinity).frame(height: 92).contentShape(.rect)
            .background(targeted ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.04), in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(targeted ? Color.accentColor : .secondary.opacity(0.35), style: .init(lineWidth: 1, dash: [5, 4])))
        }
        .buttonStyle(.plain)

        if !model.transfers.isEmpty {
            ScrollView {
                VStack(spacing: 10) { ForEach(model.transfers) { TransferRow(t: $0, cancel: model.cancel) } }
            }
            .frame(maxHeight: 190).fixedSize(horizontal: false, vertical: true)
            if model.transfers.contains(where: { $0.state != .moving && $0.state != .waiting }) {
                Button("Clear finished") { model.clearFinished() }.buttonStyle(.link).font(.callout)
            }
        }

        Divider()
        Toggle(isOn: $model.autoClipboard) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Send copied text to phone")
                Text(model.clipboardNote ?? "Skips items marked private").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.toggleStyle(.switch).controlSize(.small)
        if model.autoClipboard, model.clipboard.isBlocked || model.clipboard.asksEveryTime {
            Text("To stop macOS asking each time, open System Settings, then Privacy & Security, then Paste from Other Apps, and allow Tandem.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if !model.autoClipboard { Button("Send clipboard now") { model.sendClipboardNow() } }
        Footer(model: model)
    }

    private var status: String {
        switch (model.wifi != nil, model.bluetooth != nil) {
        case (true, true): "Connected by Wi-Fi and Bluetooth"
        case (true, false): "Connected by Wi-Fi"
        case (false, true): "Connected by Bluetooth"
        default: "Not connected"
        }
    }
    private var hint: String? {
        if model.bluetoothState == .denied { return "Bluetooth is not allowed. Turn it on for Tandem in System Settings, under Privacy & Security." }
        if model.bluetoothState == .stuck, model.bluetooth == nil { return "macOS has no free Bluetooth channels. Restart your Mac to connect by Bluetooth again." }
        if model.bluetoothState == .off, !model.isConnected { return "Bluetooth is off, so Tandem can only connect by Wi-Fi." }
        if model.wifi == nil, model.bluetooth != nil { return "Copied text works now. Files over 2 MB wait for Wi-Fi." }
        if !model.isConnected { return "Tandem connects by itself when the phone is near or on the same Wi-Fi." }
        return nil
    }
}

private struct TransferRow: View {
    @ObservedObject var t: Transfer
    let cancel: (Transfer) -> Void
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: t.outgoing ? "arrow.up.circle" : "arrow.down.circle").foregroundStyle(.secondary)
                .accessibilityLabel(t.outgoing ? "Sending" : "Receiving")
            VStack(alignment: .leading, spacing: 3) {
                Text(t.url?.lastPathComponent ?? t.name).lineLimit(1).truncationMode(.middle)
                switch t.state {
                case .moving: ProgressView(value: t.fraction)
                case .waiting: Text("Waiting for a connection").font(.caption).foregroundStyle(.secondary)
                case .done: Text(t.outgoing ? "Sent" : "Saved in Downloads").font(.caption).foregroundStyle(.secondary)
                case .failed(let why): Text(why).font(.caption).foregroundStyle(.red)
                }
            }
            Spacer(minLength: 0)
            if let url = t.url {
                Button("Show in Finder", systemImage: "magnifyingglass") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Show in Finder")
            } else if t.outgoing, t.state == .moving || t.state == .waiting {
                Button("Cancel", systemImage: "xmark") { cancel(t) }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Cancel")
            }
        }
    }
}

private struct Footer: View {
    @ObservedObject var model: Model
    var body: some View {
        HStack {
            Toggle("Open at login", isOn: Binding(get: { model.opensAtLogin }, set: { model.setOpensAtLogin($0) })).toggleStyle(.checkbox)
            Spacer()
            Menu("More") {
                if model.isPaired {
                    Button("Pair a different phone") { model.startPairing() }
                    Button("Unpair \(model.phoneName)") { model.confirmUnpair = true }
                    Divider()
                }
                Button("Quit Tandem") { NSApp.terminate(nil) }
            }.menuStyle(.borderlessButton).fixedSize()
        }
        .font(.callout)
        if model.confirmUnpair {
            VStack(alignment: .leading, spacing: 8) {
                Text("Unpair \(model.phoneName)? You will need to scan a new code to connect again.").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Keep") { model.confirmUnpair = false }
                    Button("Unpair", role: .destructive) { model.confirmUnpair = false; model.unpair() }
                }
            }
        }
    }
}
