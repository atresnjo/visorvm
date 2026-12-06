import CoreGraphics
import Foundation
import zlib

/// A small RFB (VNC) client for QEMU's VNC unix socket: raw pixels, desktop
/// resizes, absolute pointer, QEMU's scancode key events and the extended clipboard.
/// https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst
public final class VNCClient: @unchecked Sendable {
    public private(set) var width = 0
    public private(set) var height = 0

    /// Called on a background thread whenever the screen changed.
    public var onFrame: (@Sendable (CGImage) -> Void)?
    public var onDisconnect: (@Sendable (String?) -> Void)?
    /// Called on a background thread with text copied in the guest.
    public var onClipboard: (@Sendable (String) -> Void)?

    private let fd: Int32
    private var buffer = Data()
    private var pixels: UnsafeMutableRawPointer?
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var stopped = false
    /// Whether the server said it speaks the extended clipboard.
    private var clipboardReady = false
    /// The Mac's clipboard text, offered to the guest and sent when it pastes.
    private var clipboardText: String?

    private enum Encoding: Int32 {
        case raw = 0
        case desktopSize = -223
        case qemuExtendedKeyEvent = -258
        case extendedClipboard = -1063131698 // 0xc0a1e5ce
    }

    /// Extended clipboard flags: formats in the low bits, actions in the high byte.
    private enum Clipboard {
        static let text: UInt32 = 1 << 0
        static let caps: UInt32 = 1 << 24
        static let request: UInt32 = 1 << 25
        static let peek: UInt32 = 1 << 26
        static let notify: UInt32 = 1 << 27
        static let provide: UInt32 = 1 << 28
        static let maxSize: UInt32 = 16 << 20
    }

    public init(socket path: String) throws {
        fd = try UnixSocket.connect(path: path, timeout: 10)
        try handshake()
    }

    deinit {
        close(fd)
        pixels?.deallocate()
    }

    public func start() {
        Thread.detachNewThread { [weak self] in self?.receiveLoop() }
    }

    public func stop() {
        lock.withLock { stopped = true }
        shutdown(fd, SHUT_RDWR)
    }

    // MARK: Input

    /// A key by its PC/XT scancode; `keysym` helps QEMU when it can't use the scancode.
    public func key(scancode: UInt32, keysym: UInt32 = 0, down: Bool) {
        var message = Data([255, 0])
        message.append(be16(down ? 1 : 0))
        message.append(be32(keysym))
        message.append(be32(scancode))
        send(message)
    }

    /// Moves the pointer to (x, y) in framebuffer pixels with these buttons held:
    /// bit 0 left, 1 middle, 2 right, 3 wheel up, 4 wheel down.
    public func pointer(x: Int, y: Int, buttons: UInt8) {
        var message = Data([5, buttons])
        message.append(be16(UInt16(clamping: max(0, x))))
        message.append(be16(UInt16(clamping: max(0, y))))
        send(message)
    }

    /// Offers the Mac's clipboard text to the guest. The guest fetches it when it pastes.
    public func setClipboard(_ text: String) {
        let ready = lock.withLock {
            clipboardText = text
            return clipboardReady
        }
        if ready { sendClipboard(Clipboard.notify | Clipboard.text) }
    }

    // MARK: Protocol

    private func handshake() throws {
        let version = try read(12)
        guard String(decoding: version, as: UTF8.self).hasPrefix("RFB ") else { throw VisorVMError("Not a VNC server") }
        try write(Data("RFB 003.008\n".utf8))

        let count = Int(try read(1)[0])
        guard count > 0 else { throw VisorVMError("VNC server refused the connection") }
        let types = try read(count)
        guard types.contains(1) else { throw VisorVMError("VNC server wants a password") }
        try write(Data([1]))
        guard try u32(read(4)) == 0 else { throw VisorVMError("VNC authentication failed") }

        try write(Data([1])) // shared
        let header = try read(24)
        let nameLength = Int(u32(header[20..<24]))
        _ = try read(nameLength)
        resize(width: Int(u16(header[0..<2])), height: Int(u16(header[2..<4])))

        // 32-bit little-endian BGRX, which CoreGraphics draws without conversion.
        var format = Data([0, 0, 0, 0, 32, 24, 0, 1])
        format.append(be16(255)); format.append(be16(255)); format.append(be16(255))
        format.append(contentsOf: [16, 8, 0, 0, 0, 0])
        try write(format)

        let encodings: [Encoding] = [.raw, .desktopSize, .qemuExtendedKeyEvent, .extendedClipboard]
        var setEncodings = Data([2, 0])
        setEncodings.append(be16(UInt16(encodings.count)))
        for encoding in encodings { setEncodings.append(be32(UInt32(bitPattern: encoding.rawValue))) }
        try write(setEncodings)
        requestUpdate(incremental: false)
    }

    private func requestUpdate(incremental: Bool) {
        var message = Data([3, incremental ? 1 : 0])
        message.append(be16(0)); message.append(be16(0))
        message.append(be16(UInt16(clamping: width))); message.append(be16(UInt16(clamping: height)))
        send(message)
    }

    private func receiveLoop() {
        var reason: String?
        do {
            while !lock.withLock({ stopped }) {
                switch try read(1)[0] {
                case 0: try framebufferUpdate()
                case 1: // colour map entries; unused with true colour
                    let header = try read(5)
                    _ = try read(Int(u16(header[3..<5])) * 6)
                case 2: break // bell
                case 3: // server cut text; a negative length is the extended clipboard
                    let header = try read(7)
                    let length = Int32(bitPattern: u32(header[3..<7]))
                    let body = try read(Int(length.magnitude))
                    if length < 0, body.count >= 4 { clipboardMessage(flags: u32(body.prefix(4)), payload: body.dropFirst(4)) }
                case let type: throw VisorVMError("Unknown VNC message \(type)")
                }
            }
        } catch {
            if !lock.withLock({ stopped }) { reason = error.localizedDescription }
        }
        onDisconnect?(reason)
    }

    // MARK: Clipboard

    private func clipboardMessage(flags: UInt32, payload: Data) {
        if flags & Clipboard.caps != 0 {
            // Answer with ours: the actions we handle, then a size limit for each format.
            var caps = Data()
            caps.append(be32(Clipboard.caps | Clipboard.request | Clipboard.peek | Clipboard.notify | Clipboard.provide | Clipboard.text))
            caps.append(be32(Clipboard.maxSize))
            sendCutText(caps)
            let pending = lock.withLock {
                clipboardReady = true
                return clipboardText != nil
            }
            if pending { sendClipboard(Clipboard.notify | Clipboard.text) }
            return
        }
        guard flags & Clipboard.text != 0 || flags & Clipboard.peek != 0 else { return }
        if flags & Clipboard.notify != 0 {
            // The guest copied text: fetch it now, so it's on the Mac clipboard before anyone pastes.
            sendClipboard(Clipboard.request | Clipboard.text)
        }
        if flags & Clipboard.peek != 0 {
            let has = lock.withLock { clipboardText != nil }
            sendClipboard(Clipboard.notify | (has ? Clipboard.text : 0))
        }
        if flags & Clipboard.request != 0, let text = lock.withLock({ clipboardText }) {
            // Each format is a 32-bit length and the bytes, all in one zlib stream.
            var plain = be32(UInt32(text.utf8.count))
            plain.append(Data(text.utf8))
            guard let compressed = Self.deflate(plain) else { return }
            var message = be32(Clipboard.provide | Clipboard.text)
            message.append(compressed)
            sendCutText(message)
        }
        if flags & Clipboard.provide != 0, let plain = Self.inflate(Data(payload)), plain.count >= 4 {
            let size = Int(u32(plain.prefix(4)))
            guard size <= plain.count - 4 else { return }
            var bytes = plain.dropFirst(4).prefix(size)
            // The protocol null-terminates text.
            while bytes.last == 0 { bytes = bytes.dropLast() }
            onClipboard?(String(decoding: bytes, as: UTF8.self))
        }
    }

    private func sendClipboard(_ flags: UInt32) {
        sendCutText(be32(flags))
    }

    /// A client cut text message carrying an extended clipboard payload.
    private func sendCutText(_ payload: Data) {
        var message = Data([6, 0, 0, 0])
        message.append(be32(UInt32(bitPattern: -Int32(payload.count))))
        message.append(payload)
        send(message)
    }

    static func deflate(_ data: Data) -> Data? {
        var size = compressBound(uLong(data.count))
        var output = Data(count: Int(size))
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                compress(out.bindMemory(to: Bytef.self).baseAddress, &size, input.bindMemory(to: Bytef.self).baseAddress, uLong(data.count))
            }
        }
        guard status == Z_OK else { return nil }
        return output.prefix(Int(size))
    }

    static func inflate(_ data: Data) -> Data? {
        // The uncompressed size isn't sent, so grow the buffer until it fits.
        var capacity = max(4096, data.count * 4)
        while capacity <= Int(Clipboard.maxSize) * 2 {
            var size = uLong(capacity)
            var output = Data(count: capacity)
            let status = output.withUnsafeMutableBytes { out in
                data.withUnsafeBytes { input in
                    uncompress(out.bindMemory(to: Bytef.self).baseAddress, &size, input.bindMemory(to: Bytef.self).baseAddress, uLong(data.count))
                }
            }
            if status == Z_OK { return output.prefix(Int(size)) }
            guard status == Z_BUF_ERROR else { return nil }
            capacity *= 4
        }
        return nil
    }

    private func framebufferUpdate() throws {
        let header = try read(3)
        let rectangles = Int(u16(header[1..<3]))
        for _ in 0..<rectangles {
            let rect = try read(12)
            let x = Int(u16(rect[0..<2])), y = Int(u16(rect[2..<4]))
            let w = Int(u16(rect[4..<6])), h = Int(u16(rect[6..<8]))
            switch Encoding(rawValue: Int32(bitPattern: u32(rect[8..<12]))) {
            case .raw:
                let data = try read(w * h * 4)
                blit(data, x: x, y: y, width: w, height: h)
            case .desktopSize:
                resize(width: w, height: h)
            case .qemuExtendedKeyEvent, .extendedClipboard:
                break
            case nil:
                throw VisorVMError("VNC server used an encoding VisorVM didn't ask for")
            }
        }
        if let image = makeImage() { onFrame?(image) }
        requestUpdate(incremental: true)
    }

    private func resize(width: Int, height: Int) {
        lock.withLock {
            pixels?.deallocate()
            self.width = width
            self.height = height
            pixels = UnsafeMutableRawPointer.allocate(byteCount: max(1, width * height * 4), alignment: 16)
            pixels?.initializeMemory(as: UInt8.self, repeating: 0, count: max(1, width * height * 4))
        }
    }

    private func blit(_ data: Data, x: Int, y: Int, width w: Int, height h: Int) {
        lock.withLock {
            guard let pixels, x + w <= width, y + h <= height else { return }
            data.withUnsafeBytes { source in
                for row in 0..<h {
                    memcpy(pixels + ((y + row) * width + x) * 4, source.baseAddress! + row * w * 4, w * 4)
                }
            }
        }
    }

    private func makeImage() -> CGImage? {
        lock.withLock {
            guard let pixels, width > 0, height > 0 else { return nil }
            let data = Data(bytes: pixels, count: width * height * 4)
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            )
        }
    }

    // MARK: Bytes

    private func read(_ count: Int) throws -> Data {
        while buffer.count < count {
            let chunk = try UnixSocket.read(fd, max: max(65536, count - buffer.count))
            guard !chunk.isEmpty else { throw VisorVMError("The VM's display closed") }
            buffer.append(chunk)
        }
        let result = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(result)
    }

    /// The UI and the receive thread both send; a long clipboard write mustn't interleave with a key.
    private func write(_ data: Data) throws { try writeLock.withLock { try UnixSocket.write(fd, data) } }

    private func send(_ data: Data) { try? write(data) }

    private func u16(_ data: Data) -> UInt16 { data.reduce(0) { $0 << 8 | UInt16($1) } }
    private func u32(_ data: Data) -> UInt32 { data.reduce(0) { $0 << 8 | UInt32($1) } }
    private func be16(_ value: UInt16) -> Data { Data([UInt8(value >> 8), UInt8(value & 0xff)]) }
    private func be32(_ value: UInt32) -> Data { Data([UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]) }
}
