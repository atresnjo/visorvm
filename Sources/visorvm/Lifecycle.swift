import ArgumentParser
import Foundation
import VisorVMKit

struct Create: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Create a VM and install its OS.",
        discussion: """
        visorvm create windows Win11            Builds a Windows 11 ISO from Windows Update (first time only),
                                               then installs Windows unattended.
        visorvm create windows Win11 --iso ~/Downloads/Win11_Arm64.iso
        visorvm create linux Ubuntu             Ubuntu \(LinuxSetup.version) with a GNOME desktop, set up unattended.
        visorvm create linux Server --no-desktop
        """
    )

    @Argument(help: "windows or linux") var os: String
    @Argument(help: "VM name.") var name: String
    @Option(help: "Installer ISO. Windows: an Arm64 ISO.") var iso: String?
    @Option(help: "CPU cores.") var cpus = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
    @Option(help: "Memory in GB.") var memory = 8
    @Option(help: "Disk size in GB. The disk only takes the space the VM uses.") var disk = 80
    @Flag(help: "Linux: skip the desktop, for a smaller server VM that agents reach over SSH only.") var noDesktop = false
    @Flag(help: "Show QEMU's window while it installs.") var window = false
    @Flag(help: "Return once the installer starts instead of waiting for it to finish.") var noWait = false

    func run() throws {
        let m: Machine
        switch os.lowercased() {
        case "windows":
            let media: URL
            if let iso {
                media = URL(fileURLWithPath: (iso as NSString).expandingTildeInPath)
            } else {
                media = try WindowsSetup.buildISO()
            }
            try WindowsSetup.fetchDrivers()
            try WindowsSetup.fetchGuestTools()
            m = try WindowsSetup.create(name: name, iso: media, cpus: cpus, memoryMB: memory * 1024, diskGB: disk)
            print("Created \(m.name) at \(m.url.path)")
            print("Installing Windows from \(media.lastPathComponent)...")
            try WindowsSetup.startInstall(m, display: window ? .window : .headless)
        case "linux", "ubuntu":
            guard iso == nil else {
                throw VisorVMError("`visorvm create linux` installs Ubuntu \(LinuxSetup.version) from its cloud image. For another ISO, use VisorVM.app.")
            }
            try LinuxSetup.fetchImage()
            m = try LinuxSetup.create(name: name, cpus: cpus, memoryMB: memory * 1024, diskGB: disk, desktop: !noDesktop)
            print("Created \(m.name) at \(m.url.path)")
            try QEMUEngine.start(m, display: window ? .window : .headless)
        default:
            throw VisorVMError("`visorvm create` makes windows or linux VMs. macOS VMs are made in VisorVM.app.")
        }
        if noWait {
            print("Setup is running. `visorvm wait \(m.name)` waits for it; `visorvm screenshot \(m.name)` shows the screen.")
            return
        }
        try waitForInstall(m)
    }
}

func waitForInstall(_ m: Machine) throws {
    let progress = { (elapsed: TimeInterval) in
        print("  \(formatDuration(elapsed)) elapsed", terminator: "\r")
        fflush(stdout)
    }
    if m.config.os == .linux {
        print("Waiting for Ubuntu to set itself up (usually 5 to 15 minutes with the desktop)...")
        try LinuxSetup.waitForInstall(m, timeout: 45 * 60, progress: progress)
    } else {
        print("Waiting for Windows to install and set itself up (usually 15 to 30 minutes)...")
        try WindowsSetup.waitForInstall(m, timeout: 90 * 60, progress: progress)
        print()
        do {
            try WindowsSetup.installClipboardAgent(m)
        } catch {
            print("Clipboard sharing isn't set up: \(error.localizedDescription) Retry with `visorvm guest-tools \(m.name)`.")
        }
    }
    print("\n\(m.config.os.displayName) is ready. Sign in with `visorvm ssh \(m.name)`; user \(m.config.username), password \(m.password).")
}

struct Wait: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Wait until a VM answers over SSH (or finishes installing).")
    @Argument(help: "VM name.") var name: String
    @Option(help: "Give up after this many minutes.") var timeout = 90

    func run() throws {
        let m = try machine(name)
        try requireRunning(m)
        if !m.config.installed, m.config.engine == .qemu {
            try waitForInstall(m)
            return
        }
        guard Guest.waitUntilReachable(m, timeout: TimeInterval(timeout * 60)) else {
            throw VisorVMError("\(m.name) didn't answer over SSH in \(timeout) minutes.")
        }
        print("\(m.name) is ready.")
    }
}

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start a VM.")
    @Argument(help: "VM name.") var name: String
    @Flag(help: "Show the VM in a window. Without it the VM runs in the background; open it in VisorVM.app.") var window = false
    @Flag(help: "Wait until the VM answers over SSH.") var wait = false

    func run() throws {
        let m = try machine(name)
        try requireEngine(m, .qemu, "`visorvm start`")
        try QEMUEngine.start(m, display: window ? .window : .headless)
        print("Started \(m.name).")
        if wait {
            guard Guest.waitUntilReachable(m, timeout: 600) else { throw VisorVMError("\(m.name) didn't answer over SSH.") }
            print("\(m.name) is ready.")
        }
    }
}

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Shut a VM down.")
    @Argument(help: "VM name.") var name: String
    @Flag(help: "Turn it off at once instead of asking the guest to shut down.") var force = false

    func run() throws {
        let m = try machine(name)
        try QEMUEngine.stop(m, force: force)
        if QEMUEngine.waitForExit(m, timeout: force ? 10 : 120) {
            print("Stopped \(m.name).")
        } else {
            throw VisorVMError("\(m.name) is still shutting down. `visorvm stop --force \(m.name)` turns it off.")
        }
    }
}

struct WindowsISO: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "windows-iso",
        abstract: "Build a Windows 11 Arm64 ISO from Windows Update into VisorVM's cache."
    )
    @Option(help: "Windows 11 version, such as \(WindowsSetup.defaultVersion).") var version = WindowsSetup.defaultVersion

    func run() throws {
        print(try WindowsSetup.buildISO(version: version).path)
    }
}
