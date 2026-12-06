import Foundation
import Observation
import VisorVMKit

@MainActor
@Observable
final class AppModel {
    var machines: [Machine] = []
    var selection: String?
    /// What a VM is busy with, such as "Installing Windows", keyed by VM name.
    var activity: [String: String] = [:]
    var errorMessage: String?
    /// The VMs open as tabs, in tab order. A closed tab hides a VM; it doesn't stop it.
    var tabs: [String] = [] {
        didSet { UserDefaults.standard.set(tabs, forKey: "tabs") }
    }
    /// The command palette, when it's open.
    var palette: PaletteMode?
    /// Bumped on every refresh so views re-read file-backed state like `isRunning`.
    private(set) var tick = 0

    /// macOS and Linux VMs run inside this process.
    private var apple: [String: AppleMachine] = [:]
    private var timer: Timer?

    init() {
        tabs = UserDefaults.standard.stringArray(forKey: "tabs") ?? MachineStore.all().map(\.name)
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    var selected: Machine? { machines.first { $0.name == selection } }

    func refresh() {
        machines = MachineStore.all()
        let names = Set(machines.map(\.name)).union(activity.keys)
        if tabs.contains(where: { !names.contains($0) }) { tabs.removeAll { !names.contains($0) } }
        if selection.map({ !tabs.contains($0) }) ?? true { selection = tabs.first }
        tick += 1
    }

    // MARK: Tabs

    /// Opens a VM's tab, if it isn't open, and switches to it.
    func show(_ name: String) {
        if !tabs.contains(name) { tabs.append(name) }
        selection = name
    }

    func closeTab(_ name: String) {
        guard let index = tabs.firstIndex(of: name) else { return }
        tabs.remove(at: index)
        if selection == name { selection = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)] }
    }

    func showTab(at index: Int) {
        if tabs.indices.contains(index) { selection = tabs[index] }
    }

    func appleMachine(for machine: Machine) -> AppleMachine {
        if let existing = apple[machine.name] { return existing }
        let created = AppleMachine(machine: machine)
        created.onChange = { [weak self] in self?.refresh() }
        apple[machine.name] = created
        return created
    }

    func isRunning(_ machine: Machine) -> Bool {
        _ = tick
        if machine.config.engine == .apple { return apple[machine.name]?.isRunning ?? false }
        return machine.isRunning
    }

    // MARK: Actions

    func start(_ machine: Machine) {
        perform(machine, "Starting") {
            switch machine.config.engine {
            case .qemu:
                try await Task.detached { try QEMUEngine.start(machine) }.value
            case .apple:
                try await self.appleMachine(for: machine).start()
            }
        }
    }

    func stop(_ machine: Machine, force: Bool = false) {
        perform(machine, "Shutting down") {
            switch machine.config.engine {
            case .qemu:
                try await Task.detached {
                    try QEMUEngine.stop(machine, force: force)
                    _ = QEMUEngine.waitForExit(machine, timeout: force ? 10 : 120)
                }.value
            case .apple:
                try await self.appleMachine(for: machine).stop(force: force)
            }
        }
    }

    func suspend(_ machine: Machine) {
        perform(machine, "Suspending") { try await self.appleMachine(for: machine).suspend() }
    }

    func snapshots(_ machine: Machine) -> [String] {
        _ = tick
        switch machine.config.engine {
        case .qemu: return ((try? Snapshots.list(machine)) ?? []).map(\.name)
        case .apple: return appleMachine(for: machine).snapshots()
        }
    }

    func takeSnapshot(_ machine: Machine) {
        let name = "snapshot-" + Date().formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
            .replacingOccurrences(of: "T", with: "-")
        perform(machine, "Taking a snapshot") {
            switch machine.config.engine {
            case .qemu: try await Task.detached { try Snapshots.create(machine, name: name) }.value
            case .apple: try await self.appleMachine(for: machine).takeSnapshot(name)
            }
        }
    }

    func revert(_ machine: Machine, to name: String) {
        perform(machine, "Reverting") {
            switch machine.config.engine {
            case .qemu: try await Task.detached { try Snapshots.revert(machine, name: name) }.value
            case .apple: try await self.appleMachine(for: machine).revert(to: name)
            }
        }
    }

    func deleteSnapshot(_ machine: Machine, _ name: String) {
        perform(machine, "Deleting a snapshot") {
            switch machine.config.engine {
            case .qemu: try await Task.detached { try Snapshots.delete(machine, name: name) }.value
            case .apple: try self.appleMachine(for: machine).deleteSnapshot(name)
            }
        }
    }

    func delete(_ machine: Machine) {
        do {
            try MachineStore.delete(machine)
            apple[machine.name] = nil
            closeTab(machine.name)
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Creating

    struct NewMachine {
        var os: GuestOS = .windows
        var name = "Windows 11"
        var iso: URL?
        var cpus = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        var memoryGB = 8
        var diskGB = 80
    }

    /// Creates a VM with the default settings, named `name` or after its system.
    func quickCreate(_ os: GuestOS, name: String? = nil) {
        var request = NewMachine()
        request.os = os
        request.name = name ?? uniqueName(os.productName)
        create(request)
    }

    /// "Ubuntu", or "Ubuntu 2" when that's taken.
    func uniqueName(_ base: String) -> String {
        let taken = Set(machines.map { $0.name.lowercased() }).union(activity.keys.map { $0.lowercased() })
        var name = base, number = 2
        while taken.contains(name.lowercased()) { name = "\(base) \(number)"; number += 1 }
        return name
    }

    func create(_ request: NewMachine) {
        let name = request.name
        activity[name] = "Preparing"
        show(name)
        Task {
            do {
                switch request.os {
                case .windows:
                    try await createWindows(request)
                case .linux:
                    guard let iso = request.iso else {
                        try await createUbuntu(request)
                        return
                    }
                    // Another distribution's ISO installs by hand on Apple's Virtualization framework.
                    let machine = try AppleMachine.createLinux(name: name, iso: iso, cpus: request.cpus, memoryMB: request.memoryGB * 1024, diskGB: request.diskGB)
                    refresh()
                    activity[name] = nil
                    start(machine)
                case .macos:
                    var ipsw = request.iso
                    if ipsw == nil {
                        ipsw = try await AppleMachine.downloadLatestMacOS { value in
                            Task { @MainActor in self.activity[name] = "Downloading macOS \(Int(value * 100))%" }
                        }
                    }
                    activity[name] = "Installing macOS"
                    let machine = try await AppleMachine.createMac(name: name, ipsw: ipsw!, cpus: request.cpus, memoryMB: request.memoryGB * 1024, diskGB: request.diskGB) { value in
                        Task { @MainActor in self.activity[name] = "Installing macOS \(Int(value * 100))%" }
                    }
                    refresh()
                    activity[name] = nil
                    start(machine)
                }
            } catch {
                activity[name] = nil
                errorMessage = error.localizedDescription
                refresh()
            }
        }
    }

    private func createWindows(_ request: NewMachine) async throws {
        let name = request.name
        activity[name] = request.iso == nil ? "Downloading Windows from Windows Update" : "Preparing"
        let machine = try await Task.detached {
            let iso = try request.iso ?? WindowsSetup.buildISO(log: { _ in })
            try WindowsSetup.fetchDrivers(log: { _ in })
            try WindowsSetup.fetchGuestTools(log: { _ in })
            let machine = try WindowsSetup.create(name: name, iso: iso, cpus: request.cpus, memoryMB: request.memoryGB * 1024, diskGB: request.diskGB)
            try WindowsSetup.startInstall(machine, display: .headless)
            return machine
        }.value
        refresh()
        activity[name] = "Installing Windows"
        try await Task.detached {
            try WindowsSetup.waitForInstall(machine, timeout: 90 * 60) { elapsed in
                let minutes = Int(elapsed / 60)
                Task { @MainActor in self.activity[name] = "Installing Windows (\(minutes) min)" }
            }
        }.value
        activity[name] = "Setting up clipboard sharing"
        do {
            try await Task.detached { try WindowsSetup.installClipboardAgent(machine, log: { _ in }) }.value
        } catch {
            errorMessage = "Clipboard sharing isn't set up: \(error.localizedDescription) Use “Set Up Clipboard Sharing” to retry."
        }
        activity[name] = nil
        refresh()
    }

    private func createUbuntu(_ request: NewMachine) async throws {
        let name = request.name
        activity[name] = "Downloading Ubuntu"
        let machine = try await Task.detached {
            try LinuxSetup.fetchImage(log: { _ in })
            let machine = try LinuxSetup.create(name: name, cpus: request.cpus, memoryMB: request.memoryGB * 1024, diskGB: request.diskGB)
            try QEMUEngine.start(machine)
            return machine
        }.value
        refresh()
        activity[name] = "Setting up Ubuntu"
        try await Task.detached {
            try LinuxSetup.waitForInstall(machine, timeout: 45 * 60) { elapsed in
                let minutes = Int(elapsed / 60)
                Task { @MainActor in self.activity[name] = "Setting up Ubuntu (\(minutes) min)" }
            }
        }.value
        activity[name] = nil
        refresh()
    }

    /// Installs the clipboard agent in a running Windows VM made before VisorVM set it up.
    func setUpClipboard(_ machine: Machine) {
        perform(machine, "Setting up clipboard sharing") {
            try await Task.detached { try WindowsSetup.installClipboardAgent(machine, log: { _ in }) }.value
            if !(await Task.detached { QEMUEngine.hasClipboard(machine) }.value) {
                self.errorMessage = "The clipboard agent is installed. Shut \(machine.name) down and start it again to turn clipboard sharing on."
            }
        }
    }

    private func perform(_ machine: Machine, _ label: String, _ work: @escaping () async throws -> Void) {
        activity[machine.name] = label
        Task {
            do { try await work() } catch { errorMessage = error.localizedDescription }
            activity[machine.name] = nil
            refresh()
        }
    }

    /// The command that adds VisorVM's MCP server to Claude Code.
    var mcpCommand: String {
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/visorvm")
        let cli = FileManager.default.isExecutableFile(atPath: helper.path) ? helper.path : "visorvm"
        return "claude mcp add visorvm -- \"\(cli)\" mcp"
    }
}

enum PaletteMode {
    /// Switching VMs first; creating one when nothing matches.
    case go
    /// Creating a VM first.
    case create
}
