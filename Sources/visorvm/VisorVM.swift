import ArgumentParser
import Foundation
import VisorVMKit

@main
struct VisorVM: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "visorvm",
        abstract: "Run Windows, Linux and macOS VMs on Apple silicon.",
        version: VisorVMVersion.current,
        subcommands: [
            List.self, Create.self, Start.self, Stop.self, Status.self, Wait.self, Delete.self,
            SSH.self, Exec.self, Launch.self, Copy.self, GuestTools.self,
            Screenshot.self, Key.self, TypeText.self, Click.self,
            SnapshotCommand.self, Forward.self, Configure.self,
            WindowsISO.self, MCP.self,
        ]
    )
}

func machine(_ name: String) throws -> Machine {
    try MachineStore.find(name)
}

func requireRunning(_ machine: Machine) throws {
    guard machine.isRunning else { throw VisorVMError("\(machine.name) isn't running. Start it with `visorvm start \(machine.name)`.") }
}

func requireEngine(_ machine: Machine, _ engine: Engine, _ action: String) throws {
    guard machine.config.engine == engine else {
        throw VisorVMError(engine == .qemu
            ? "\(action) works with Windows VMs and Linux VMs made by `visorvm create linux`. \(machine.name) runs in VisorVM.app."
            : "\(action) works with VMs that run in VisorVM.app.")
    }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
}

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List VMs.")
    @Flag(help: "Print JSON.") var json = false

    func run() throws {
        let machines = MachineStore.all()
        if json {
            let rows = machines.map { m -> [String: Any] in
                ["name": m.name, "os": m.config.os.rawValue, "running": m.isRunning, "installed": m.config.installed,
                 "sshPort": m.config.sshPort, "path": m.url.path]
            }
            print(String(decoding: try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
            return
        }
        guard !machines.isEmpty else {
            print("No VMs yet. Make one with `visorvm create windows <name>`.")
            return
        }
        print("NAME".padding(toLength: 24, withPad: " ", startingAt: 0) + "OS       STATE        SSH")
        for m in machines {
            let state = m.isRunning ? (m.config.installed ? "running" : "installing") : "stopped"
            print(m.name.padding(toLength: 24, withPad: " ", startingAt: 0)
                + m.config.os.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)
                + state.padding(toLength: 13, withPad: " ", startingAt: 0)
                + "127.0.0.1:\(m.config.sshPort)")
        }
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show a VM's settings and state.")
    @Argument(help: "VM name.") var name: String

    func run() throws {
        let m = try machine(name)
        let c = m.config
        print("""
        \(c.name) (\(c.os.displayName), \(c.engine.rawValue))
          state:      \(m.isRunning ? "running" : "stopped")\(c.installed ? "" : ", not installed yet")
          cpus:       \(c.cpus)
          memory:     \(c.memoryMB / 1024) GB
          display:    \(c.displayWidth)x\(c.displayHeight)
          disk:       \(c.diskGB) GB (\(m.disk.path))
          user:       \(c.username)  password: \(m.password)
          ssh:        visorvm ssh \(c.name)  (127.0.0.1:\(c.sshPort))
          forwards:   \(c.portForwards.isEmpty ? "none" : c.portForwards.map { "\($0.hostPort)->\($0.guestPort)/\($0.proto)\($0.lan ? " (LAN)" : "")" }.joined(separator: ", "))
          agents:     \(c.agentControl ? "allowed" : "not allowed")
        """)
    }
}

struct Delete: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Delete a VM and its disk.")
    @Argument(help: "VM name.") var name: String
    @Flag(name: .shortAndLong, help: "Don't ask.") var yes = false

    func run() throws {
        let m = try machine(name)
        if !yes {
            print("Delete \(m.name) and its disk? Type its name to confirm: ", terminator: "")
            guard readLine() == m.name else { throw VisorVMError("Not deleted.") }
        }
        try MachineStore.delete(m)
        print("Deleted \(m.name).")
    }
}

struct Configure: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set", abstract: "Change a stopped VM's CPUs, memory or agent access.")
    @Argument(help: "VM name.") var name: String
    @Option(help: "CPU cores.") var cpus: Int?
    @Option(help: "Memory in GB.") var memory: Int?
    @Option(help: "Allow coding agents to control this VM (true/false).") var agentControl: Bool?
    @Option(help: "Play the VM's sound (true/false).") var audio: Bool?
    @Option(help: "Screen size such as 2560x1440. Windows applies it at the next start.") var display: String?

    func run() throws {
        let m = try machine(name)
        if cpus != nil || memory != nil, m.isRunning { throw VisorVMError("Stop \(m.name) before changing its hardware.") }
        let size = try display.map { text -> (Int, Int) in
            let parts = text.lowercased().split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2, (640...7680).contains(parts[0]), (480...4320).contains(parts[1]) else {
                throw VisorVMError("Use WIDTHxHEIGHT, like 2560x1440.")
            }
            return (parts[0], parts[1])
        }
        try m.update { config in
            if let cpus { config.cpus = cpus }
            if let memory { config.memoryMB = memory * 1024 }
            if let agentControl { config.agentControl = agentControl }
            if let audio { config.audio = audio }
            if let size {
                config.displayWidth = size.0
                config.displayHeight = size.1
            }
        }
        if size != nil, m.isRunning { print("Restart \(m.name) for the new screen size.") }
        try Status.parse([name]).run()
    }
}
