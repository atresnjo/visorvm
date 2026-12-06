import AppKit
import VisorVMKit
import SwiftUI
import Virtualization

/// A QEMU VM's screen, through its VNC socket.
struct QEMUDisplay: NSViewRepresentable {
    let machine: Machine

    func makeNSView(context: Context) -> VNCView {
        let view = VNCView()
        view.windowsLineEndings = machine.config.os == .windows
        // QEMU's VNC server keeps the screen from before a snapshot loaded until the guest
        // redraws, which an idle guest doesn't. A screendump makes the display re-read the GPU.
        let machine = machine
        view.onConnect = { _ = try? Control.screenshot(machine) }
        view.connect(socket: machine.vncSocket.path)
        return view
    }

    func updateNSView(_ view: VNCView, context: Context) {}

    static func dismantleNSView(_ view: VNCView, coordinator: ()) {
        view.disconnect()
    }
}

/// Draws VNC frames, sends the keyboard and mouse back as scancodes and absolute positions,
/// and shares the clipboard with the guest's SPICE agent.
final class VNCView: NSView {
    private var client: VNCClient?
    private var buttons: UInt8 = 0
    private var modifiers: UInt = 0
    private let latestFrame = LatestFrame()
    private var retry: Timer?
    private var clipboardWatch: Timer?
    /// The Mac clipboard's change count when it was last offered to, or taken from, the guest.
    private var clipboardSeen = -1
    private let status = NSTextField(labelWithString: "Connecting…")
    /// The VNC clipboard passes text through as is; Windows wants CRLF, the Mac LF.
    var windowsLineEndings = false
    /// Runs on a background queue once each connection is up.
    var onConnect: (@Sendable () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
        status.textColor = .secondaryLabelColor
        status.translatesAutoresizingMaskIntoConstraints = false
        addSubview(status)
        NSLayoutConstraint.activate([
            status.centerXAnchor.constraint(equalTo: centerXAnchor),
            status.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    func connect(socket: String) {
        retry?.invalidate()
        do {
            let client = try VNCClient(socket: socket)
            // These run on the VNC thread.
            let frames = latestFrame
            client.onFrame = { [weak self] image in
                // Keep only the newest frame; the main thread draws when it gets to it.
                guard frames.put(image) else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.layer?.contents = frames.take()
                        self?.status.isHidden = true
                    }
                }
            }
            client.onClipboard = { [weak self] text in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.guestCopied(text) }
                }
            }
            client.onDisconnect = { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.scheduleRetry(socket: socket) }
                }
            }
            client.start()
            self.client = client
            clipboardSeen = -1
            offerClipboard()
            watchClipboard()
            if let onConnect { DispatchQueue.global().asyncAfter(deadline: .now() + 0.5, execute: onConnect) }
        } catch {
            scheduleRetry(socket: socket)
        }
    }

    private func scheduleRetry(socket: String) {
        client = nil
        status.isHidden = false
        retry = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.connect(socket: socket) }
        }
    }

    func disconnect() {
        retry?.invalidate()
        clipboardWatch?.invalidate()
        client?.stop()
        client = nil
    }

    // MARK: Clipboard

    /// The Mac has no clipboard notifications, so check its change count twice a second.
    private func watchClipboard() {
        guard clipboardWatch == nil else { return }
        clipboardWatch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.offerClipboard() }
        }
    }

    /// Offers the Mac's clipboard text to the guest when it changed.
    private func offerClipboard() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != clipboardSeen, let client else { return }
        clipboardSeen = pasteboard.changeCount
        guard var text = pasteboard.string(forType: .string) else { return }
        if windowsLineEndings {
            text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        }
        client.setClipboard(text)
    }

    private func guestCopied(_ text: String) {
        let text = windowsLineEndings ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        // Don't offer it straight back.
        clipboardSeen = pasteboard.changeCount
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    // MARK: Mouse

    /// Maps a point in the view to framebuffer pixels, inside the aspect-fit image.
    private func framebufferPoint(_ event: NSEvent) -> (Int, Int)? {
        guard let client, client.width > 0, client.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let scale = min(bounds.width / CGFloat(client.width), bounds.height / CGFloat(client.height))
        let drawn = CGSize(width: CGFloat(client.width) * scale, height: CGFloat(client.height) * scale)
        let origin = CGPoint(x: (bounds.width - drawn.width) / 2, y: (bounds.height - drawn.height) / 2)
        let x = Int((point.x - origin.x) / scale), y = Int((point.y - origin.y) / scale)
        return (min(max(x, 0), client.width - 1), min(max(y, 0), client.height - 1))
    }

    private func sendPointer(_ event: NSEvent, extra: UInt8 = 0) {
        guard let (x, y) = framebufferPoint(event) else { return }
        client?.pointer(x: x, y: y, buttons: buttons | extra)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) { sendPointer(event) }
    override func mouseDragged(with event: NSEvent) { sendPointer(event) }
    override func rightMouseDragged(with event: NSEvent) { sendPointer(event) }
    override func otherMouseDragged(with event: NSEvent) { sendPointer(event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        // Control-click is a right click, as on the Mac.
        buttons |= event.modifierFlags.contains(.control) ? 4 : 1
        sendPointer(event)
    }
    override func mouseUp(with event: NSEvent) { buttons &= ~5; sendPointer(event) }
    override func rightMouseDown(with event: NSEvent) { buttons |= 4; sendPointer(event) }
    override func rightMouseUp(with event: NSEvent) { buttons &= ~4; sendPointer(event) }
    override func otherMouseDown(with event: NSEvent) { buttons |= 2; sendPointer(event) }
    override func otherMouseUp(with event: NSEvent) { buttons &= ~2; sendPointer(event) }

    private var scrollRemainder: CGFloat = 0
    override func scrollWheel(with event: NSEvent) {
        scrollRemainder += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 12 : event.scrollingDeltaY
        while abs(scrollRemainder) >= 1 {
            let bit: UInt8 = scrollRemainder > 0 ? 8 : 16 // wheel up : wheel down
            sendPointer(event, extra: bit)
            sendPointer(event)
            scrollRemainder -= scrollRemainder > 0 ? 1 : -1
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) { key(event, down: true) }
    override func keyUp(with event: NSEvent) { key(event, down: false) }

    override func flagsChanged(with event: NSEvent) {
        guard let flag = Scancodes.modifierFlag(forMacKeyCode: event.keyCode) else { return }
        let down = event.modifierFlags.rawValue & flag != 0
        key(event, down: down)
    }

    /// VisorVM's own shortcuts: quit, the command palette, closing and switching tabs.
    static let appShortcuts: Set<String> = ["q", "n", "k", "W", "1", "2", "3", "4", "5", "6", "7", "8", "9"]

    /// Lets Command-key shortcuts reach the guest (as the Windows key) instead of the
    /// menu bar, except VisorVM's own.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        if event.modifierFlags.contains(.command), let key = event.charactersIgnoringModifiers, Self.appShortcuts.contains(key) {
            return super.performKeyEquivalent(with: event)
        }
        key(event, down: true)
        key(event, down: false)
        return true
    }

    private func key(_ event: NSEvent, down: Bool) {
        guard let scancode = Scancodes.xt(forMacKeyCode: event.keyCode) else { return }
        client?.key(scancode: scancode, down: down)
    }
}

/// The newest frame from the VNC thread, waiting for the main thread to draw it.
final class LatestFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: CGImage?

    /// Stores a frame. Returns true when the main thread needs a nudge to draw it.
    func put(_ image: CGImage) -> Bool {
        lock.withLock {
            defer { frame = image }
            return frame == nil
        }
    }

    func take() -> CGImage? {
        lock.withLock {
            defer { frame = nil }
            return frame
        }
    }
}

/// A macOS or Linux VM's screen, from the Virtualization framework.
struct AppleDisplay: NSViewRepresentable {
    let appleMachine: AppleMachine

    func makeNSView(context: Context) -> VZVirtualMachineView {
        let view = AppleScreenView()
        view.capturesSystemKeys = true
        view.automaticallyReconfiguresDisplay = true
        view.virtualMachine = appleMachine.vm
        return view
    }

    func updateNSView(_ view: VZVirtualMachineView, context: Context) {
        if view.virtualMachine !== appleMachine.vm { view.virtualMachine = appleMachine.vm }
    }
}

/// Sends Command-key shortcuts to the guest, except VisorVM's own.
final class AppleScreenView: VZVirtualMachineView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), let key = event.charactersIgnoringModifiers,
           VNCView.appShortcuts.contains(key), NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
