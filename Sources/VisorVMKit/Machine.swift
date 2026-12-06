import Foundation

/// A VM on disk: a `<name>.visorvm` folder holding its settings, disk, firmware
/// variables and, while it runs, its control sockets.
public final class Machine: @unchecked Sendable {
    public let url: URL
    public private(set) var config: MachineConfig

    public init(url: URL) throws {
        self.url = url
        let data = try Data(contentsOf: url.appending(path: "config.json"))
        config = try JSONDecoder.visorvm.decode(MachineConfig.self, from: data)
    }

    init(url: URL, config: MachineConfig) {
        self.url = url
        self.config = config
    }

    public var name: String { config.name }

    public var disk: URL { url.appending(path: config.engine == .qemu ? "disk.qcow2" : "disk.img") }
    public var efiVars: URL { url.appending(path: "efi-vars.qcow2") }
    public var passwordFile: URL { url.appending(path: "password") }
    public var unattendImage: URL { url.appending(path: "unattend.iso") }
    public var auxiliaryStorage: URL { url.appending(path: "aux.img") }
    public var hardwareModel: URL { url.appending(path: "hardware-model") }
    public var machineIdentifier: URL { url.appending(path: "machine-id") }
    public var savedState: URL { url.appending(path: "state.vzvmsave") }
    public var snapshotsDirectory: URL { url.appending(path: "snapshots", directoryHint: .isDirectory) }

    /// Sockets and pid files live in a short path under /tmp: unix socket paths max out at 104 bytes.
    public var runDirectory: URL {
        // FNV-1a: String.hashValue changes between processes.
        var hash: UInt32 = 2_166_136_261
        for byte in url.standardizedFileURL.path.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return URL(fileURLWithPath: "/tmp/visorvm-\(getuid())/\(String(hash, radix: 36))", isDirectory: true)
    }
    public var qmpSocket: URL { runDirectory.appending(path: "qmp.sock") }
    /// Whether the screen is the virtio GPU: Linux drives it from boot, Windows once it's installed.
    public var showsGPU: Bool { config.os == .linux || (config.os == .windows && config.installed) }
    /// The screen: the virtio GPU, or the boot framebuffer while Windows installs.
    public var vncSocket: URL { showsGPU ? gpuVNCSocket : bootVNCSocket }
    public var gpuVNCSocket: URL { runDirectory.appending(path: "vnc.sock") }
    /// Windows' boot framebuffer (ramfb), which shows the firmware and Windows until its GPU driver loads.
    public var bootVNCSocket: URL { runDirectory.appending(path: "vnc-boot.sock") }
    public var pidFile: URL { runDirectory.appending(path: "vm.pid") }
    public var logFile: URL { url.appending(path: "qemu.log") }

    public var password: String {
        (try? String(contentsOf: passwordFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    public var pid: pid_t? {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              Shell.isRunning(pid: pid) else { return nil }
        return pid
    }

    public var isRunning: Bool { pid != nil }

    public func update(_ change: (inout MachineConfig) -> Void) throws {
        var copy = config
        change(&copy)
        try JSONEncoder.visorvm.encode(copy).write(to: url.appending(path: "config.json"), options: .atomic)
        config = copy
    }

    func save() throws {
        try JSONEncoder.visorvm.encode(config).write(to: url.appending(path: "config.json"), options: .atomic)
    }
}

extension JSONEncoder {
    static var visorvm: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var visorvm: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
