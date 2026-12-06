import Foundation
import Network

/// Finds, creates and deletes VMs under `~/.visorvm/vms`.
public enum MachineStore {
    public static func all() -> [Machine] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: Paths.machines, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.pathExtension == "visorvm" }
            .compactMap { try? Machine(url: $0) }
            .sorted { $0.config.createdAt < $1.config.createdAt }
    }

    /// Looks a VM up by name, or by the path of its `.visorvm` folder.
    public static func find(_ nameOrPath: String) throws -> Machine {
        if nameOrPath.hasSuffix(".visorvm") || nameOrPath.contains("/") {
            return try Machine(url: URL(fileURLWithPath: nameOrPath))
        }
        if let machine = all().first(where: { $0.name.caseInsensitiveCompare(nameOrPath) == .orderedSame }) {
            return machine
        }
        throw VisorVMError("No VM named \(nameOrPath). `visorvm list` shows your VMs.")
    }

    /// Makes an empty bundle with a config, a password and a free SSH port.
    public static func create(_ config: MachineConfig) throws -> Machine {
        guard config.name.range(of: #"^[A-Za-z0-9][A-Za-z0-9 ._-]{0,62}$"#, options: .regularExpression) != nil else {
            throw VisorVMError("Use letters, digits, spaces, dots, dashes and underscores in VM names.")
        }
        try Paths.ensure(Paths.machines)
        let url = Paths.machines.appending(path: "\(config.name).visorvm", directoryHint: .isDirectory)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw VisorVMError("A VM named \(config.name) already exists.")
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        var config = config
        if config.sshPort == 0 { config.sshPort = freePort(startingAt: 2222) }
        let machine = Machine(url: url, config: config)
        try machine.save()
        try Password.generate().write(to: machine.passwordFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: machine.passwordFile.path)
        return machine
    }

    public static func delete(_ machine: Machine) throws {
        guard !machine.isRunning else { throw VisorVMError("Stop \(machine.name) before deleting it.") }
        try FileManager.default.removeItem(at: machine.url)
        try? FileManager.default.removeItem(at: machine.runDirectory)
    }

    /// The first port at or after `start` that no VM uses and nothing listens on.
    static func freePort(startingAt start: Int) -> Int {
        let taken = Set(all().flatMap { [$0.config.sshPort] + $0.config.portForwards.map(\.hostPort) })
        var port = start
        while taken.contains(port) || !isFree(port) { port += 1 }
        return port
    }

    static func isFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

enum Password {
    /// 16 characters that are easy to type into a VM by hand.
    static func generate() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<16).map { _ in alphabet.randomElement()! })
    }
}
