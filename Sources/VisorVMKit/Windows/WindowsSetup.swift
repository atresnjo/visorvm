import Foundation

/// Creates Windows 11 VMs and walks them through an unattended install.
public enum WindowsSetup {
    /// The newest Windows ISO `visorvm windows-iso` built, if any.
    public static func cachedISO() -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.cache, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix("Windows11-") && $0.pathExtension.lowercased() == "iso" }
            .max { modified($0) < modified($1) }
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    public static var driversISO: URL { Paths.cache.appending(path: "virtio-win.iso") }

    /// Downloads Red Hat's signed virtio drivers. Windows needs them for the network.
    public static func fetchDrivers(log: (String) -> Void = { print($0) }) throws {
        guard !FileManager.default.fileExists(atPath: driversISO.path) else { return }
        try Paths.ensure(Paths.cache)
        let url = "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
        log("Downloading virtio-win drivers...")
        let partial = driversISO.appendingPathExtension("part")
        if let aria2 = Shell.which("aria2c") {
            try Shell.check(aria2, ["--no-conf", "--console-log-level=warn", "-x16", "-s16", "-d", partial.deletingLastPathComponent().path, "-o", partial.lastPathComponent, url])
        } else {
            try Shell.check("/usr/bin/curl", ["-fL", "-o", partial.path, url])
        }
        try FileManager.default.moveItem(at: partial, to: driversISO)
    }

    public static var guestToolsISO: URL { Paths.cache.appending(path: "utm-guest-tools.iso") }

    /// Downloads UTM's guest tools: the virtio drivers plus the SPICE agent, which shares the
    /// clipboard and which Red Hat's virtio-win doesn't ship for Arm64 Windows.
    public static func fetchGuestTools(log: (String) -> Void = { print($0) }) throws {
        guard !FileManager.default.fileExists(atPath: guestToolsISO.path) else { return }
        try Paths.ensure(Paths.cache)
        log("Downloading UTM guest tools for clipboard sharing...")
        let partial = guestToolsISO.appendingPathExtension("part")
        try Shell.check("/usr/bin/curl", ["-fsSL", "-o", partial.path, "https://getutm.app/downloads/utm-guest-tools-latest.iso"])
        try FileManager.default.moveItem(at: partial, to: guestToolsISO)
    }

    /// Installs the SPICE agent, which shares the clipboard with VisorVM.app, in a running VM.
    /// The agent talks to QEMU over a virtio serial port; a VM started by an older VisorVM
    /// doesn't have one until it restarts.
    public static func installClipboardAgent(_ machine: Machine, log: (String) -> Void = { print($0) }) throws {
        guard machine.config.os == .windows, machine.config.engine == .qemu else {
            throw VisorVMError("The clipboard agent is for Windows VMs; Linux guests use spice-vdagent from their package manager.")
        }
        try fetchGuestTools(log: log)
        let staging = FileManager.default.temporaryDirectory.appending(path: "visorvm-guest-tools-\(UUID().uuidString)")
        try Paths.ensure(staging)
        defer { try? FileManager.default.removeItem(at: staging) }
        // The installer's name carries its version, such as utm-guest-tools-0.1.271.exe.
        try Shell.check("/usr/bin/bsdtar", ["-xf", guestToolsISO.path, "-C", staging.path, "utm-guest-tools*.exe"])
        guard let installer = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension.lowercased() == "exe" }) else {
            throw VisorVMError("The guest tools ISO has no installer. Delete \(guestToolsISO.path) to download it again.")
        }

        log("Installing the clipboard agent in \(machine.name)...")
        _ = try Guest.exec(machine, "New-Item -ItemType Directory -Force C:\\VisorVM | Out-Null")
        try Guest.copy(machine, from: installer.path, to: "C:/VisorVM/utm-guest-tools.exe", toGuest: true)
        // NSIS installers run silently with /S. The agent's service starts it in each signed-in session.
        //
        // The installer sets up its Arm64 agent, an MSVC build that reads QEMU's (valid, empty)
        // clipboard release message as malformed and quits, losing whatever was being copied.
        // Its x64 agent, a MinGW build, doesn't, and Windows runs it under emulation.
        let result = try Guest.exec(machine, """
        $setup = Start-Process -Wait -PassThru -FilePath C:\\VisorVM\\utm-guest-tools.exe -ArgumentList '/S'
        Remove-Item C:\\VisorVM\\utm-guest-tools.exe -ErrorAction SilentlyContinue
        if ($setup.ExitCode) { throw "The guest tools installer failed with exit code $($setup.ExitCode)." }
        $key = 'HKLM:\\SYSTEM\\CurrentControlSet\\Services\\vdservice'
        if (-not (Test-Path $key)) { throw 'The installer finished, but the SPICE agent service is missing.' }
        $service = (Get-ItemProperty $key).ImagePath.Trim('"')
        $x64 = Join-Path (Split-Path (Split-Path $service)) '64\\vdservice.exe'
        if ($service -ne $x64) {
          if (-not (Test-Path $x64)) { throw "The guest tools have no x64 SPICE agent at $x64." }
          Stop-Service vdservice -ErrorAction SilentlyContinue
          & $service uninstall | Out-Null
          & $x64 install | Out-Null
        }
        Start-Service vdservice
        """, timeout: 15 * 60)
        guard result.status == 0 else {
            throw VisorVMError("Couldn't install the clipboard agent: \(result.stderr.isEmpty ? result.stdout : result.stderr)")
        }
    }

    /// The Windows 11 release `visorvm create windows` builds an ISO of.
    public static let defaultVersion = "25H2"

    /// Builds a Windows 11 Arm64 ISO from Windows Update with the bundled script.
    public static func buildISO(version: String = defaultVersion, log: (String) -> Void = { print($0) }) throws -> URL {
        if let iso = cachedISO() { return iso }
        let script = try Paths.resource("windows-iso.sh")
        log("Building a Windows 11 \(version) ISO from Windows Update. This downloads about 5 GB.")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, "--version", version]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let iso = cachedISO() else {
            throw VisorVMError("Building the Windows ISO failed. Pass --iso with an ISO from https://www.microsoft.com/software-download/windows11arm64 instead.")
        }
        return iso
    }

    /// Makes the VM bundle, its disk and the answer-file ISO.
    public static func create(name: String, iso: URL, cpus: Int, memoryMB: Int, diskGB: Int) throws -> Machine {
        guard FileManager.default.fileExists(atPath: iso.path) else { throw VisorVMError("No ISO at \(iso.path)") }
        let publicKey = try Guest.ensureKey()
        let config = MachineConfig(
            name: name, os: .windows, engine: .qemu,
            cpus: cpus, memoryMB: memoryMB, diskGB: diskGB,
            installMedia: iso.path
        )
        let machine = try MachineStore.create(config)
        do {
            let computerName = String(name.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(15))
            try Unattend(
                computerName: computerName.isEmpty ? "VISORVM" : computerName,
                username: config.username,
                password: machine.password,
                authorizedKey: publicKey
            ).writeImage(to: machine.unattendImage)
            try QEMUEngine.prepare(machine)
        } catch {
            try? FileManager.default.removeItem(at: machine.url)
            throw error
        }
        return machine
    }

    /// Starts the installer. The firmware asks to "press any key to boot from CD",
    /// so this presses space for a while.
    public static func startInstall(_ machine: Machine, display: QEMUEngine.Display) throws {
        try QEMUEngine.start(machine, display: display)
        let qmp = try QMP(socket: machine.qmpSocket.path)
        for _ in 0..<40 {
            _ = try? qmp.execute("send-key", ["keys": [["type": "qcode", "data": "spc"]]])
            usleep(500_000)
        }
    }

    /// Whether the first sign-in script finished.
    public static func isReady(_ machine: Machine) -> Bool {
        guard let result = try? Guest.exec(machine, "if (Test-Path C:\\VisorVM\\ready) { exit 0 } else { exit 1 }", connectTimeout: 5) else { return false }
        return result.status == 0
    }

    /// Waits for the install to finish, then detaches the install media for later boots.
    public static func waitForInstall(_ machine: Machine, timeout: TimeInterval, progress: (TimeInterval) -> Void = { _ in }) throws {
        let start = Date()
        while !isReady(machine) {
            guard machine.isRunning else { throw VisorVMError("\(machine.name) stopped before Windows finished installing. See \(machine.logFile.path).") }
            let elapsed = Date().timeIntervalSince(start)
            guard elapsed < timeout else { throw VisorVMError("Windows didn't finish installing in \(Int(timeout / 60)) minutes.") }
            progress(elapsed)
            sleep(15)
        }
        try machine.update {
            $0.installed = true
            $0.installMedia = nil
        }
        QEMUEngine.detachInstallMedia(machine)
        try? FileManager.default.removeItem(at: machine.unattendImage)
    }
}
