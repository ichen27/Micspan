import AppKit
import SwiftUI

final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private let controls = Controls()
    private var item: NSStatusItem!
    private var lastImage = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.action = #selector(toggle)
        controls.badge = { [weak self] mode, connected in self?.badge(mode, connected) }
        badge(.muted, false)
        controls.launch()
        let root = NSHostingController(rootView: Panel(app: controls))
        root.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        window = NSWindow(contentViewController: root)
        window.delegate = self
        window.title = productName
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua)
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.center()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleep),
                                                          name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleep),
                                                          name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        if controls.settings || !CommandLine.arguments.contains("--background") { show() }
    }

    @objc private func sleep() { controls.stop() }

    private func badge(_ mode: Mode, _ connected: Bool) {
        let icon = mode == .speech ? "mic.fill" : mode == .tone ? "tuningfork" :
                   connected ? "mic.slash" : "waveform.badge.exclamationmark"
        guard icon != lastImage else { return }
        lastImage = icon
        let button = item.button
        button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: productName)
        button?.imagePosition = .imageLeading
        button?.title = mode == .speech ? " LIVE" : mode == .tone ? " TEST" : ""
        button?.toolTip = controls.sending ? "\(productName) · Right-click to toggle mic" : productName
    }

    @objc private func toggle() {
        if NSApp.currentEvent?.type == .rightMouseUp, controls.sending, !controls.settings {
            if controls.status.ready || controls.talking { controls.toggleMic() }
            else { show() }
        } else if window.isVisible && window.isKeyWindow { window.orderOut(nil) }
        else { show() }
    }

    private func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) { controls.shutdown() }
}

func renderPreview(at path: String) throws {
    let controls = Controls()
    controls.pairing = try Pairing(role: .send, local: "100.64.0.1", peer: "100.64.0.2", secret: Pairing.generate())
    controls.shortcutAvailable = true
    controls.status = LinkStatus(connected: true, mode: .tone, installed: true, reading: true,
                                 remoteLevel: 0.18, peak: 0.18, rtt: 8, bufferedMs: 30)
    controls.history = (0..<62).map { $0 < 37 ? 0 : 0.75 }
    let view = NSHostingView(rootView: Panel(app: controls))
    view.frame.size = view.fittingSize
    view.layoutSubtreeIfNeeded()
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2),
                                  pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    image.size = view.bounds.size
    view.cacheDisplay(in: view.bounds, to: image)
    guard let png = image.representation(using: .png, properties: [:]) else { throw RelayError("Preview unavailable.") }
    try png.write(to: URL(fileURLWithPath: path))
}
