import ArgumentParser
import Foundation
import VisorVMKit

struct SSH: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Open a shell in a VM.")
    @Argument(help: "VM name.") var name: String

    func run() throws {
        let m = try machine(name)
        try requireRunning(m)
        let args = ["ssh", "-t"] + Guest.sshArguments(m)
        let argv = args.map { strdup($0) } + [nil]
        execv("/usr/bin/ssh", argv)
        throw VisorVMError("Couldn't run ssh: \(String(cString: strerror(errno)))")
    }
}

struct Exec: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run a command in a VM and print its output.",
        discussion: "Windows runs the command with PowerShell: visorvm exec Win11 -- Get-ComputerInfo"
    )
    @Argument(help: "VM name.") var name: String
    @Argument(parsing: .captureForPassthrough, help: "The command.") var command: [String]

    func run() throws {
        let m = try machine(name)
        try requireRunning(m)
        let words = command.first == "--" ? Array(command.dropFirst()) : command
        let result = try Guest.exec(m, words.joined(separator: " "))
        FileHandle.standardOutput.write(Data(result.stdout.utf8))
        FileHandle.standardError.write(Data(result.stderr.utf8))
        if result.status != 0 { throw ExitCode(result.status) }
    }
}

struct Launch: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start a program on a VM's desktop, where you can see it.",
        discussion: "visorvm launch Win11 C:/Users/visorvm/Desktop/app/App.exe --arg --verbose"
    )
    @Argument(help: "VM name.") var name: String
    @Argument(help: "The program in the VM.") var path: String
    @Option(name: .customLong("arg"), help: "An argument; repeat for more.") var arguments: [String] = []
    @Option(help: "Working directory. Defaults to the program's folder.") var workingDirectory: String?

    func run() throws {
        let m = try machine(name)
        try requireRunning(m)
        print(try Guest.launch(m, path: path, arguments: arguments, workingDirectory: workingDirectory))
    }
}

struct Copy: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cp",
        abstract: "Copy files between the Mac and a VM.",
        discussion: """
        Prefix a VM path with the VM's name and a colon:
          visorvm cp ./publish Win11:C:/Users/visorvm/Desktop/app
          visorvm cp Win11:C:/VisorVM/setup.log .
        """
    )
    @Argument(help: "Source.") var source: String
    @Argument(help: "Destination.") var destination: String

    func run() throws {
        let (sourceVM, sourcePath) = split(source)
        let (destinationVM, destinationPath) = split(destination)
        switch (sourceVM, destinationVM) {
        case (nil, let vm?):
            let m = try machine(vm)
            try requireRunning(m)
            try Guest.copy(m, from: sourcePath, to: destinationPath, toGuest: true)
        case (let vm?, nil):
            let m = try machine(vm)
            try requireRunning(m)
            try Guest.copy(m, from: sourcePath, to: destinationPath, toGuest: false)
        default:
            throw VisorVMError("Name a VM on exactly one side, like Win11:C:/path.")
        }
    }

    /// "Win11:C:/x" → ("Win11", "C:/x"); a VM is only matched when one by that name exists.
    func split(_ argument: String) -> (String?, String) {
        guard let colon = argument.firstIndex(of: ":") else { return (nil, argument) }
        let name = String(argument[..<colon])
        guard name.count > 1, (try? MachineStore.find(name)) != nil else { return (nil, argument) }
        return (name, String(argument[argument.index(after: colon)...]))
    }
}

struct Forward: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Forward a Mac port to a VM port.",
        discussion: """
        visorvm forward Win11 8080:80         (applies at once to a running VM)
        visorvm forward Win11 8080:80 --lan   (reachable from other devices on the network)
        """
    )
    @Argument(help: "VM name.") var name: String
    @Argument(help: "HOST:GUEST port pair, such as 8080:80.") var ports: String?
    @Flag(help: "Remove the forward for HOST instead.") var remove = false
    @Flag(help: "UDP instead of TCP.") var udp = false
    @Flag(help: "Listen on every Mac interface instead of 127.0.0.1 only.") var lan = false

    func run() throws {
        let m = try machine(name)
        guard let ports else {
            m.config.portForwards.forEach { print($0.description) }
            return
        }
        let parts = ports.split(separator: ":").compactMap { Int($0) }
        guard let host = parts.first, remove || parts.count == 2, parts.allSatisfy({ (1...65535).contains($0) }) else {
            throw VisorVMError("Use HOST:GUEST with ports from 1 to 65535, like 8080:80.")
        }
        let proto = udp ? "udp" : "tcp"
        // A TCP and a UDP forward can share a port, so a forward is known by its port and protocol.
        let replaces = { (forward: PortForward) in forward.hostPort == host && forward.proto == proto }
        let old = m.config.portForwards.filter(replaces)
        let new = remove ? nil : PortForward(hostPort: host, guestPort: parts[1], proto: proto, lan: lan)
        if m.isRunning, m.config.engine == .qemu {
            try QEMUEngine.updateForwards(m, removing: old, adding: new.map { [$0] } ?? [])
        }
        try m.update { config in
            config.portForwards.removeAll(where: replaces)
            if let new { config.portForwards.append(new) }
        }
    }
}

struct SnapshotCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "snapshot",
        abstract: "List, take, revert to and delete snapshots.",
        discussion: """
        visorvm snapshot Win11                  list
        visorvm snapshot Win11 take clean       take one (a running VM's includes its memory)
        visorvm snapshot Win11 revert clean
        visorvm snapshot Win11 delete clean
        """
    )
    @Argument(help: "VM name.") var name: String
    @Argument(help: "take, revert or delete.") var action: String?
    @Argument(help: "Snapshot name.") var snapshot: String?

    func run() throws {
        let m = try machine(name)
        try requireEngine(m, .qemu, "`visorvm snapshot`")
        guard let action else {
            let snapshots = try Snapshots.list(m)
            if snapshots.isEmpty { print("No snapshots.") }
            snapshots.forEach { print("\($0.name.padding(toLength: 24, withPad: " ", startingAt: 0)) \($0.date)  memory \($0.vmStateSize)") }
            return
        }
        guard let snapshot else { throw VisorVMError("Name the snapshot.") }
        switch action {
        case "take", "create", "save": try Snapshots.create(m, name: snapshot)
        case "revert", "restore", "load": try Snapshots.revert(m, name: snapshot)
        case "delete", "rm": try Snapshots.delete(m, name: snapshot)
        default: throw VisorVMError("Use take, revert or delete.")
        }
        print("Done.")
    }
}

struct GuestTools: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guest-tools",
        abstract: "Install the clipboard agent in a Windows VM, so copy and paste work with the Mac.",
        discussion: "New Windows VMs get it at install; this is for VMs made before clipboard sharing."
    )
    @Argument(help: "VM name.") var name: String

    func run() throws {
        let m = try machine(name)
        try requireRunning(m)
        try requireEngine(m, .qemu, "guest-tools")
        try WindowsSetup.installClipboardAgent(m)
        if QEMUEngine.hasClipboard(m) {
            print("Done. Copy and paste now work between the Mac and \(m.name) in VisorVM.app.")
        } else {
            print("Installed. Restart \(m.name) once (`visorvm stop \(m.name)`, then `visorvm start \(m.name)`) to turn clipboard sharing on.")
        }
    }
}
