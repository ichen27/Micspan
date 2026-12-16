import AVFoundation
import AppKit
import Carbon.HIToolbox
import SwiftUI

let productName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Mac Mic Relay"

/// A single registered shortcut avoids a system-wide keyboard listener.
/// Refuse a missing release by using a watchdog on every held session.
final class HoldShortcut {
    let action: (Bool) -> Void
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    init(_ action: @escaping (Bool) -> Void) {
        self.action = action
    }

    func register() -> Bool {
        let keys = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let target = GetApplicationEventTarget()
        let ok = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<HoldShortcut>.fromOpaque(context).takeUnretainedValue()
            owner.action(GetEventKind(event) == UInt32(kEventHotKeyPressed))
            return noErr
        }, 2, keys, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard ok == noErr else { return false }
        return RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(controlKey | optionKey),
                                   EventHotKeyID(signature: 0x4D524C31, id: 1),
                                   target, 0, &reference) == noErr
    }

    deinit {
        if let reference { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
    }
}

final class Controls: ObservableObject {
    @Published var status = LinkStatus()
    @Published var pairing: Pairing?
    @Published var settings = false
    @Published var error: String?
    @Published var talking = false
    @Published var requesting = false
    @Published var shortcutAvailable = false
    @Published var result: String?
    @Published var history = [Double](repeating: 0, count: 62)
    var badge: (Mode, Bool) -> Void = { _,_ in }
    private var link: Link?
    private let mic = Microphone()
    private var held = false
    private var requestID = UUID()
    private var session = UUID()
    private var shortcut: HoldShortcut?
    private var testSeen = false
    private var testStarted = false
    private var sessionDeadline: DispatchWorkItem?
    private var wasConnected = false
    var sending: Bool { pairing?.role == .send }

    func launch() {
        do { connect(try Pairing.load()) }
        catch {
            if FileManager.default.fileExists(atPath: Pairing.file.path) {
                self.error = "Pairing could not be loaded. Pair these Macs again."
            }
            settings = true
        }
    }

    func connect(_ pair: Pairing) {
        shutdown()
        status = LinkStatus()
        wasConnected = false
        pairing = pair
        settings = false
        error = nil
        result = nil
        let id = session
        link = Link(pair, update: { [weak self] state in
            guard let self, self.session == id else { return }
            self.receive(state)
        }, interrupted: { [weak self] in
            guard let self, self.session == id else { return }
            self.stop()
            self.error = "Audio stopped. Check the connection and microphone, then start again."
        })
        link?.start()
        if sending {
            shortcut = HoldShortcut { [weak self] down in self?.hold(down) }
            shortcutAvailable = shortcut?.register() ?? false
        }
    }

    private func receive(_ state: LinkStatus) {
        if sending, state.mode == .tone {
            testStarted = true
            testSeen = testSeen || state.remoteLevel > 0.05
        } else if testStarted {
            result = testSeen ? "Test tone reached the receiver." : "No return signal. Check the receiving Mac."
            testStarted = false
        }
        if sending && wasConnected && !state.ready && (requesting || talking) { stop() }
        wasConnected = state.connected
        if state.mode != .muted || status.peak > 0.0001 || history.contains(where: { $0 > 0 }) {
            let level = state.peak > 0.0001 ? min(1, max(0, (20 * log10(state.peak) + 60) / 60)) : 0
            history = Array(history.dropFirst()) + [level]
        }
        if status != state {
            status = state
            badge(talking ? .speech : state.mode, state.connected)
        }
    }

    func openSettings() {
        stop()
        settings = true
        error = nil
    }

    func hold(_ down: Bool) {
        if down {
            guard !settings, !talking, !requesting, !held else { return }
            held = true
            speak(momentary: true)
        } else if held { stop() }
    }

    func toggleMic() {
        if talking || requesting || status.mode == .tone { stop() }
        else { speak(momentary: false) }
    }

    private func speak(momentary: Bool) {
        guard sending, status.ready, status.mode == .muted, !settings else { held = false; return }
        error = nil
        result = nil
        let permission = AVCaptureDevice.authorizationStatus(for: .audio)
        if permission == .notDetermined {
            let id = UUID()
            requestID = id
            requesting = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
                DispatchQueue.main.async {
                    guard let self, self.requestID == id else { return }
                    self.requesting = false
                    self.held = false
                    if allowed && momentary {
                        self.result = "Microphone allowed. Hold the shortcut again to speak."
                    } else if allowed { self.speak(momentary: false) }
                    else { self.error = "Allow microphone access in System Settings → Privacy & Security." }
                }
            }
            return
        }
        guard permission == .authorized else {
            error = "Allow microphone access in System Settings → Privacy & Security."
            held = false
            return
        }
        guard let link, let token = link.begin(.speech) else { held = false; return }
        do {
            try mic.start(onFrame: { [weak link] in link?.push($0, stream: token) },
                          onFailure: { [weak self] message in self?.stop(); self?.error = message })
            talking = true
            badge(.speech, true)
            if momentary {
                let deadline = DispatchWorkItem { [weak self] in
                    guard let self, self.held else { return }
                    self.stop()
                    self.error = "Hold-to-talk stopped after 60 seconds. Press again to resume."
                }
                sessionDeadline = deadline
                DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: deadline)
            }
        } catch { stop(); self.error = error.localizedDescription }
    }

    func stop() {
        requestID = UUID()
        sessionDeadline?.cancel()
        sessionDeadline = nil
        held = false
        requesting = false
        talking = false
        link?.mute()
        mic.stop()
        badge(.muted, status.connected)
    }

    func shutdown() {
        session = UUID()
        stop()
        shortcut = nil
        link?.stop()
        link = nil
    }

    func testTone() {
        guard !talking, !requesting, status.ready, status.mode == .muted else { return }
        error = nil
        testSeen = false
        result = nil
        _ = link?.begin(.tone)
    }

    func toggleReceiver() {
        link?.pause(!status.paused)
    }
}
