import Foundation

public enum GuestOS: String, Codable, Sendable, CaseIterable {
    case windows, linux, macos

    public var displayName: String {
        switch self {
        case .windows: "Windows"
        case .linux: "Linux"
        case .macos: "macOS"
        }
    }
}

/// Which engine runs a VM. Windows needs QEMU; macOS needs Apple's Virtualization framework.
public enum Engine: String, Codable, Sendable {
    case qemu
    case apple
}

public struct PortForward: Codable, Sendable, Hashable, CustomStringConvertible {
    public var hostPort: Int
    public var guestPort: Int
    public var proto: String
    /// Listen on every Mac interface, so other devices on the network can reach the VM, not just this Mac.
    public var lan: Bool

    public init(hostPort: Int, guestPort: Int, proto: String = "tcp", lan: Bool = false) {
        self.hostPort = hostPort
        self.guestPort = guestPort
        self.proto = proto
        self.lan = lan
    }

    /// Configs saved before `lan` existed don't have it.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hostPort = try container.decode(Int.self, forKey: .hostPort)
        guestPort = try container.decode(Int.self, forKey: .guestPort)
        proto = try container.decode(String.self, forKey: .proto)
        lan = try container.decodeIfPresent(Bool.self, forKey: .lan) ?? false
    }

    /// The Mac address QEMU listens on.
    public var hostAddress: String { lan ? "0.0.0.0" : "127.0.0.1" }

    public var description: String { "\(hostAddress):\(hostPort) -> \(guestPort)/\(proto)" }
}

public struct SharedFolder: Codable, Sendable, Hashable {
    public var path: String
    public var tag: String
    public var readOnly: Bool

    public init(path: String, tag: String, readOnly: Bool = false) {
        self.path = path
        self.tag = tag
        self.readOnly = readOnly
    }
}

/// A VM's settings, stored as `config.json` in its bundle.
public struct MachineConfig: Codable, Sendable {
    public var name: String
    public var os: GuestOS
    public var engine: Engine
    public var cpus: Int
    public var memoryMB: Int
    public var diskGB: Int
    public var displayWidth: Int
    public var displayHeight: Int
    /// The guest account VisorVM created; its password lives in the bundle's `password` file.
    public var username: String
    /// Host port that forwards to the guest's SSH server (QEMU's user network).
    public var sshPort: Int
    public var portForwards: [PortForward]
    public var sharedFolders: [SharedFolder]
    public var audio: Bool
    /// Coding agents may drive this VM through `visorvm mcp`.
    public var agentControl: Bool
    /// The installer ISO, until installation finishes.
    public var installMedia: String?
    public var installed: Bool
    public var createdAt: Date

    public init(
        name: String,
        os: GuestOS,
        engine: Engine,
        cpus: Int = 4,
        memoryMB: Int = 8192,
        diskGB: Int = 64,
        displayWidth: Int = 1920,
        displayHeight: Int = 1080,
        username: String = "visorvm",
        sshPort: Int = 0,
        portForwards: [PortForward] = [],
        sharedFolders: [SharedFolder] = [],
        audio: Bool = true,
        agentControl: Bool = true,
        installMedia: String? = nil,
        installed: Bool = false,
        createdAt: Date = Date()
    ) {
        self.name = name
        self.os = os
        self.engine = engine
        self.cpus = cpus
        self.memoryMB = memoryMB
        self.diskGB = diskGB
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.username = username
        self.sshPort = sshPort
        self.portForwards = portForwards
        self.sharedFolders = sharedFolders
        self.audio = audio
        self.agentControl = agentControl
        self.installMedia = installMedia
        self.installed = installed
        self.createdAt = createdAt
    }
}
