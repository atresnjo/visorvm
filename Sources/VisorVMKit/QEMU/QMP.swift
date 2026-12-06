import Foundation

/// A client for QEMU's machine protocol (QMP) on a unix socket.
/// https://www.qemu.org/docs/master/interop/qmp-spec.html
public final class QMP {
    private let fd: Int32
    private var buffer = Data()

    public init(socket path: String, timeout: TimeInterval = 10) throws {
        fd = try UnixSocket.connect(path: path, timeout: timeout)
        _ = try readMessage() // greeting
        _ = try execute("qmp_capabilities")
    }

    deinit { close(fd) }

    /// Runs a command and returns its `return` value. Events that arrive in between are skipped.
    @discardableResult
    public func execute(_ command: String, _ arguments: [String: Any] = [:]) throws -> Any {
        var message: [String: Any] = ["execute": command]
        if !arguments.isEmpty { message["arguments"] = arguments }
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(contentsOf: "\r\n".utf8)
        try UnixSocket.write(fd, data)
        while true {
            let reply = try readMessage()
            if let value = reply["return"] { return value }
            if let error = reply["error"] as? [String: Any] {
                throw VisorVMError("QEMU \(command): \(error["desc"] as? String ?? "\(error)")")
            }
        }
    }

    /// Runs a human monitor command, such as `savevm`, and returns its text.
    @discardableResult
    public func human(_ commandLine: String) throws -> String {
        let output = try execute("human-monitor-command", ["command-line": commandLine]) as? String ?? ""
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func readMessage() throws -> [String: Any] {
        while true {
            if let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<end]
                buffer.removeSubrange(buffer.startIndex...end)
                if line.allSatisfy({ $0 == 13 || $0 == 32 }) { continue }
                guard let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                    throw VisorVMError("QEMU sent something that isn't QMP")
                }
                return object
            }
            let chunk = try UnixSocket.read(fd)
            guard !chunk.isEmpty else { throw VisorVMError("QEMU closed its control socket") }
            buffer.append(chunk)
        }
    }
}

enum UnixSocket {
    static func connect(path: String, timeout: TimeInterval) throws -> Int32 {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw VisorVMError("socket() failed: \(String(cString: strerror(errno)))") }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
                close(fd)
                throw VisorVMError("Socket path too long: \(path)")
            }
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                raw.copyBytes(from: bytes)
                raw[bytes.count] = 0
            }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if result == 0 {
                var seconds = timeval(tv_sec: 30, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &seconds, socklen_t(MemoryLayout<timeval>.size))
                return fd
            }
            close(fd)
            if Date() > deadline {
                throw VisorVMError("Couldn't connect to \(path): \(String(cString: strerror(errno)))")
            }
            usleep(100_000)
        }
    }

    static func write(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw VisorVMError("Socket write failed: \(String(cString: strerror(errno)))")
                }
                offset += written
            }
        }
    }

    static func read(_ fd: Int32, max: Int = 65536) throws -> Data {
        var data = Data(count: max)
        while true {
            let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, max) }
            if count < 0 {
                if errno == EINTR { continue }
                throw VisorVMError("Socket read failed: \(String(cString: strerror(errno)))")
            }
            return data.prefix(count)
        }
    }
}
