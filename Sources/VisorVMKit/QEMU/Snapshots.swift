import Foundation

public struct Snapshot: Sendable, Codable {
    public var name: String
    public var date: String
    public var vmStateSize: String
}

/// Snapshots live inside the qcow2 disk. A running VM's snapshot also holds its
/// memory and devices, so reverting to it resumes exactly where it was.
public enum Snapshots {
    public static func list(_ machine: Machine) throws -> [Snapshot] {
        if machine.isRunning {
            let qmp = try QMP(socket: machine.qmpSocket.path)
            return parse(try qmp.human("info snapshots"))
        }
        let qemuImg = try QEMUEngine.qemuImg()
        let snapshots = parse(try Shell.check(qemuImg, ["snapshot", "-U", "-l", machine.disk.path]))
        // savevm puts the memory in the first image that takes snapshots, the firmware
        // variables, so the disk's own table shows 0 B for it.
        guard FileManager.default.fileExists(atPath: machine.efiVars.path),
              let vars = try? parse(Shell.check(qemuImg, ["snapshot", "-U", "-l", machine.efiVars.path])) else { return snapshots }
        return snapshots.map { snapshot in
            var merged = snapshot
            if let size = vars.first(where: { $0.name == snapshot.name })?.vmStateSize { merged.vmStateSize = size }
            return merged
        }
    }

    public static func create(_ machine: Machine, name: String) throws {
        try validate(name)
        if machine.isRunning {
            let qmp = try QMP(socket: machine.qmpSocket.path)
            try check(qmp.human("savevm \(name)"))
        } else {
            try offline(machine, "-c", name)
        }
    }

    public static func revert(_ machine: Machine, name: String) throws {
        try validate(name)
        if machine.isRunning {
            guard try list(machine).contains(where: { $0.name == name }) else { throw VisorVMError("\(machine.name) has no snapshot named \(name).") }
            // `loadvm` into a QEMU whose guest has been running can trip an assertion in QEMU's
            // vmstate loader (QEMU 11.1) and crash it, so start a fresh QEMU in the snapshot instead.
            try QEMUEngine.stop(machine, force: true)
            guard QEMUEngine.waitForExit(machine, timeout: 30) else { throw VisorVMError("\(machine.name) didn't stop to revert.") }
            do {
                try QEMUEngine.start(machine, loadingSnapshot: name)
            } catch {
                try QEMUEngine.start(machine)
                throw VisorVMError("Couldn't revert \(machine.name) to \(name), so it started without it. \(error.localizedDescription)")
            }
        } else {
            try offline(machine, "-a", name)
        }
    }

    public static func delete(_ machine: Machine, name: String) throws {
        try validate(name)
        if machine.isRunning {
            let qmp = try QMP(socket: machine.qmpSocket.path)
            try check(qmp.human("delvm \(name)"))
        } else {
            try offline(machine, "-d", name)
        }
    }

    /// A stopped VM's snapshot covers its disk and its firmware variables, like `savevm` does.
    static func offline(_ machine: Machine, _ flag: String, _ name: String) throws {
        for image in [machine.disk, machine.efiVars] where FileManager.default.fileExists(atPath: image.path) {
            try Shell.check(try QEMUEngine.qemuImg(), ["snapshot", flag, name, image.path])
        }
    }

    static func validate(_ name: String) throws {
        guard name.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil else {
            throw VisorVMError("Use letters, digits, dots, dashes and underscores in snapshot names.")
        }
    }

    /// The monitor reports errors as text instead of failing the command.
    static func check(_ output: String) throws {
        if output.localizedCaseInsensitiveContains("error") || output.localizedCaseInsensitiveContains("can't") {
            throw VisorVMError(output)
        }
    }

    /// Parses the table from `info snapshots` or `qemu-img snapshot -l`:
    /// ID  TAG  VM_SIZE  DATE  VM_CLOCK  ICOUNT
    static func parse(_ output: String) -> [Snapshot] {
        // The monitor ends lines with \r\n, which Swift treats as one Character.
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            // `info snapshots` on a running VM shows "--" for the ID.
            guard columns.count >= 6, Int(columns[0]) != nil || columns[0] == "--" else { return nil }
            // VM_SIZE is "0 B" or "1.2 GiB": two columns.
            return Snapshot(name: columns[1], date: "\(columns[4]) \(columns[5])", vmStateSize: "\(columns[2]) \(columns[3])")
        }
    }
}
