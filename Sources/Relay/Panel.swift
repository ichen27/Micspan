import SwiftUI
import AppKit

private let mint = Color(red: 0.46, green: 0.91, blue: 0.77)
private let ink = Color(red: 0.065, green: 0.085, blue: 0.105)
private let quiet = Color(red: 0.67, green: 0.72, blue: 0.76)
private let coral = Color(red: 1, green: 0.53, blue: 0.45)

struct Panel: View {
    @ObservedObject var app: Controls
    private var link: LinkStatus { app.status }
    private var active: Bool { app.talking || link.mode != .muted }
    private var color: Color { link.mode == .tone ? .orange : active ? coral : mint }

    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 8) {
                Image(systemName: "waveform").font(.title3.weight(.semibold)).foregroundStyle(mint)
                Text(productName).font(.system(size: 17, weight: .semibold))
                Spacer()
                if !app.settings {
                    Button { app.openSettings() } label: { Image(systemName: "gearshape") }
                        .help("Pairing settings").disabled(active)
                }
                Button { NSApp.keyWindow?.orderOut(nil) } label: { Image(systemName: "minus") }
                    .help("Hide window and keep running")
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.help("Quit")
            }
            .font(.system(size: 15))
            .buttonStyle(.plain)
            if app.settings { PairForm(app: app) }
            else { dashboard }
        }
        .padding(.horizontal, 24).padding(.vertical, 22)
        .frame(width: 392)
        .background(LinearGradient(colors: [Color(red: 0.105, green: 0.135, blue: 0.16), ink],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var dashboard: some View {
        HStack(spacing: 9) {
            Image(systemName: app.sending ? "laptopcomputer" : "macmini")
            Text(app.sending ? "Send" : "Receive").fontWeight(.medium)
            Spacer()
            Circle().fill(link.connected ? mint : .orange).frame(width: 7, height: 7)
            Text(link.connected ? "Connected" : "Reconnecting").foregroundStyle(quiet)
        }.font(.system(size: 13))
        VStack(spacing: 10) {
            Text(title).font(.system(size: 29, weight: .medium, design: .rounded))
            Text(detail).foregroundStyle(quiet).font(.system(size: 13)).multilineTextAlignment(.center)
                .frame(minHeight: 32)
            Meter(samples: app.history, color: color).frame(height: 55)
            HStack {
                Label(link.reading ? "Input in use" : link.installed ? "Input idle" : "Input unavailable",
                      systemImage: link.reading ? "waveform.circle.fill" : "waveform.circle")
                Spacer()
                if app.sending && link.connected {
                    Text(link.remoteLevel > 0.001 ? "Signal confirmed" : active ? "Checking signal…" : "Standby")
                }
            }.font(.system(size: 11, weight: .medium)).foregroundStyle(quiet)
        }
        .padding(16).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 17))
        HStack {
            if app.sending { metric("Round trip", link.rtt.map { "\($0) ms" } ?? "—") }
            metric("Buffer", "\(link.bufferedMs) ms")
            metric("Recovered", "\(link.recovered)")
            metric("Lost", "\(link.lost)")
        }
        if let message = app.error ?? link.issue ?? app.result {
            Text(message).font(.callout).foregroundStyle(app.error != nil || link.issue != nil ? .orange : mint)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        if app.sending {
            HStack(spacing: 10) {
                Button(action: app.toggleMic) {
                    Label(app.requesting ? "Cancel" : active ? "Stop" : "Turn mic on",
                          systemImage: active ? "mic.slash.fill" : "mic.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(color, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(ink)
                }.disabled(!active && !link.ready && !app.requesting)
                Button(action: app.testTone) {
                    Label("Test", systemImage: "tuningfork")
                        .frame(width: 92, height: 44).background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                }.disabled(active || !link.ready || app.requesting)
                    .help("Send a two-second tone without turning on your mic")
            }
            .buttonStyle(.plain).font(.system(size: 14, weight: .semibold))
            Text(app.shortcutAvailable ? "Hold ⌃ ⌥ M to talk  ·  60 second limit" : "Shortcut unavailable  ·  Use the mic button")
                .font(.system(size: 12)).foregroundStyle(quiet)
        } else {
            HStack {
                Button(action: app.toggleReceiver) {
                    Text(link.paused ? "Resume receiving" : "Pause receiving")
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .contentShape(Rectangle())
                }
                    .background(mint, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(ink)
                    .buttonStyle(.plain).fontWeight(.semibold)
                    .contentShape(Rectangle())
                Button("Sound settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }.buttonStyle(.plain).padding(.horizontal, 9)
            }
        }
    }

    private var title: String {
        if link.paused { return "Receiver paused" }
        if !link.connected { return "Finding peer" }
        if !link.installed { return "Input missing" }
        if link.mode == .tone { return "Testing signal" }
        if app.requesting { return "Allow microphone" }
        if active { return app.sending ? "Mic is live" : "Receiving audio" }
        return app.sending ? "Mic is off" : "Ready to receive"
    }

    private var detail: String {
        if link.paused { return "Resume on the receiving Mac to allow audio." }
        if !link.connected { return "Check Tailscale and open \(productName) on both Macs." }
        if !link.installed { return "Install the virtual input on the receiving Mac with the included installer." }
        if link.mode == .tone { return "Sending a 1 kHz tone. The mic stays off." }
        if app.requesting { return "Respond to the macOS access prompt." }
        if active && link.reading { return "An app is using \(productName) on the receiving Mac." }
        if !app.sending || active { return "Choose \(productName) as your app’s microphone on the receiving Mac." }
        return "Use the default input on this Mac or send a short test tone."
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(value).monospacedDigit().font(.system(size: 15, weight: .medium))
            Text(label).foregroundStyle(quiet).font(.system(size: 11))
        }.frame(maxWidth: .infinity)
    }
}

private struct Meter: View {
    let samples: [Double]
    let color: Color
    var body: some View {
        Canvas { context, size in
            let dx = size.width / CGFloat(samples.count)
            for (i, sample) in samples.enumerated() {
                let h = max(3, size.height * sample)
                let box = CGRect(x: CGFloat(i) * dx, y: (size.height - h)/2, width: dx * 0.58, height: h)
                context.fill(Path(roundedRect: box, cornerRadius: 2),
                             with: .color(sample > 0.01 ? color : quiet.opacity(0.5)))
            }
        }.accessibilityLabel("Recent microphone levels")
    }
}

private struct PairForm: View {
    @ObservedObject var app: Controls
    @State private var role = Role.send
    @State private var local = Pairing.currentIP ?? ""
    @State private var peer = ""
    @State private var secret = ""
    @State private var copied = false
    @State private var changed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Pair two Macs").font(.title2.weight(.semibold))
            Text("Use the same private key on both Macs. Set one to send and the other to receive.")
                .foregroundStyle(quiet).fixedSize(horizontal: false, vertical: true)
            Picker("This Mac", selection: $role) {
                Text("Send").tag(Role.send)
                Text("Receive").tag(Role.receive)
            }.pickerStyle(.segmented)
            Text("This Mac’s Tailscale IPv4").foregroundStyle(quiet)
            TextField("100.x.x.x", text: $local)
            Text("Other Mac’s Tailscale IPv4").foregroundStyle(quiet)
            TextField("100.x.x.x", text: $peer)
            SecureField("Pairing key", text: $secret)
            HStack {
                Button("Generate key") { secret = Pairing.generate(); copied = false; changed = true }
                Button(copied ? "Copied" : "Copy key") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(secret, forType: .string)
                    let change = pasteboard.changeCount
                    DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                        if pasteboard.changeCount == change { pasteboard.clearContents() }
                    }
                    copied = true
                }.disabled(secret.isEmpty)
            }
            if changed { Text("Paste this key on the other Mac before saving both.").foregroundStyle(mint) }
            if let error = app.error { Text(error).foregroundStyle(.orange) }
            HStack {
                if app.pairing != nil { Button("Cancel") { app.error = nil; app.settings = false } }
                Spacer()
                Button("Save pairing") {
                    do {
                        let pair = try Pairing(role: role, local: local.trimmingCharacters(in: .whitespaces),
                                              peer: peer.trimmingCharacters(in: .whitespaces), secret: secret)
                        try pair.save()
                        app.connect(pair)
                    } catch { app.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent).tint(mint).foregroundStyle(ink)
            }
        }
        .textFieldStyle(.roundedBorder)
        .onAppear {
            if let p = app.pairing {
                role = p.role
                local = p.local
                peer = p.peer
                secret = p.key.base64EncodedString()
            }
        }
    }
}
