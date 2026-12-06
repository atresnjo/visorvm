import Foundation

/// Runs Windows and Linux with QEMU on Apple's Hypervisor.framework.
///
/// QEMU runs as its own process, so VisorVM stays MIT while QEMU stays GPL.
/// The machine uses devices Windows on Arm has drivers for out of the box
/// (NVMe, XHCI USB keyboard and tablet, ramfb), plus virtio devices whose drivers
/// the unattended install adds from the virtio-win ISO. Linux drives them all.
public enum QEMUEngine {
    public enum Display: Sendable {
        /// No window; the screen is on a VNC socket for VisorVM.app, screenshots and agents.
        case headless
        /// QEMU's own Cocoa window, plus the VNC socket.
        case window
    }

    static let installHint = "Install it with `brew install qemu`."

    static func qemu() throws -> String {
        try Shell.require("qemu-system-aarch64", hint: installHint)
    }

    static func qemuImg() throws -> String {
        try Shell.require("qemu-img", hint: installHint)
    }

    /// QEMU's bundled firmware, next to its binary: <prefix>/share/qemu.
    static func firmware(_ name: String) throws -> URL {
        let binary = URL(fileURLWithPath: try qemu()).resolvingSymlinksInPath()
        let share = binary.deletingLastPathComponent().deletingLastPathComponent().appending(path: "share/qemu")
        let file = share.appending(path: name)
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw VisorVMError("QEMU's firmware \(name) is missing from \(share.path)")
        }
        return file
    }

    /// Creates the sparse disk and the firmware variable store.
    public static func prepare(_ machine: Machine) throws {
        if !FileManager.default.fileExists(atPath: machine.disk.path) {
            try Shell.check(qemuImg(), ["create", "-q", "-f", "qcow2", machine.disk.path, "\(machine.config.diskGB)G"])
        }
        if !FileManager.default.fileExists(atPath: machine.efiVars.path) {
            // qcow2, so snapshots of a running VM can include the firmware's variables.
            // pflash devices must all be 64 MiB, like the firmware image.
            let raw = machine.url.appending(path: "efi-vars.fd")
            try FileManager.default.copyItem(at: firmware("edk2-arm-vars.fd"), to: raw)
            let handle = try FileHandle(forWritingTo: raw)
            try handle.truncate(atOffset: 64 * 1024 * 1024)
            try handle.close()
            try Shell.check(qemuImg(), ["convert", "-q", "-f", "raw", "-O", "qcow2", raw.path, machine.efiVars.path])
            try FileManager.default.removeItem(at: raw)
        }
    }

    public static func arguments(for machine: Machine, display: Display, media: [URL]) throws -> [String] {
        let config = machine.config
        var args = [
            "-name", config.name,
            "-machine", "virt,highmem=on",
            "-accel", "hvf",
            "-cpu", "host",
            "-smp", "\(config.cpus)",
            "-m", "\(config.memoryMB)",
            "-drive", "if=pflash,format=raw,unit=0,readonly=on,file=\(try firmware("edk2-aarch64-code.fd").path)",
            "-drive", "if=pflash,format=qcow2,unit=1,file=\(machine.efiVars.path)",
            // Disk: NVMe has an in-box Windows driver and, with one namespace, supports snapshots.
            "-drive", "if=none,id=disk0,file=\(machine.disk.path),format=qcow2,discard=unmap,detect-zeroes=unmap",
            "-device", "nvme,drive=disk0,serial=VISORVM0,bootindex=1",
            // Input and display.
            "-device", "qemu-xhci,id=xhci",
            "-device", "usb-kbd,bus=xhci.0",
            "-device", "usb-tablet,bus=xhci.0",
        ]
        // Keep Windows' devices in this order: a memory snapshot only loads into the same machine.
        let windows = config.os == .windows
        if windows { args += ["-device", "ramfb,id=\(bootDisplay)"] }
        args += [
            // Network: QEMU's user-mode NAT, with SSH and the VM's port forwards on localhost.
            "-netdev", "user,id=net0,\(hostForwards(config).joined(separator: ","))",
            "-device", "virtio-net-pci,netdev=net0,mac=\(mac(for: config.name))",
            "-qmp", "unix:\(machine.qmpSocket.path),server=on,wait=off",
        ]
        if windows { args += ["-vnc", "unix:\(machine.bootVNCSocket.path),id=vncboot,display=\(bootDisplay)"] }
        args += [
            "-pidfile", machine.pidFile.path,
            // Windows keeps the RTC in local time, Linux in UTC.
            "-rtc", windows ? "base=localtime" : "base=utc",
            "-boot", "menu=off",
            "-smbios", "type=1,manufacturer=VisorVM,product=VisorVM Virtual Machine",
            // Linux and the firmware draw on this GPU from boot. Windows boots on ramfb, then Red Hat's
            // viogpudo driver (installed with the virtio drivers) takes it over at any resolution.
            "-device", "virtio-gpu-pci,id=\(gpuDisplay),xres=\(config.displayWidth),yres=\(config.displayHeight)",
            "-vnc", "unix:\(machine.gpuVNCSocket.path),id=vncgpu,display=\(gpuDisplay)",
        ]
        if !windows { args += ["-device", "virtio-rng-pci"] }
        if config.audio {
            // HD Audio, not usb-audio: usb-audio blocks snapshots of a running VM.
            args += ["-audiodev", "coreaudio,id=audio0", "-device", "ich9-intel-hda", "-device", "hda-duplex,audiodev=audio0"]
        }
        for (index, iso) in media.enumerated() {
            args += [
                "-drive", "if=none,id=cd\(index),media=cdrom,readonly=on,file=\(iso.path)",
                "-device", "usb-storage,id=\(mediaDevice)\(index),drive=cd\(index),removable=on,bus=xhci.0,bootindex=\(index + 2)",
            ]
        }
        args += clipboardDevices
        switch display {
        // Not -daemonize: QEMU forks after loading Cocoa, which the Objective-C runtime forbids.
        case .headless: args += ["-display", "none"]
        case .window: args += ["-display", "cocoa,show-cursor=on,zoom-to-fit=on"]
        }
        return args
    }

    /// Clipboard sharing: QEMU's built-in SPICE agent channel, which the guest's spice-vdagent
    /// talks to and which passes the clipboard on to VNC clients that ask for it. They come
    /// last so the devices before them keep their PCI slots, and snapshots taken before
    /// clipboard sharing existed still load. QEMU's agent would also take over the mouse
    /// from the USB tablet, which agents drive, so that stays off.
    static let clipboardDevices = [
        "-device", "virtio-serial-pci,id=vioserial0",
        "-chardev", "qemu-vdagent,id=vdagent0,name=vdagent,clipboard=on,mouse=off",
        "-device", "virtserialport,bus=vioserial0.0,chardev=vdagent0,name=com.redhat.spice.0",
    ]

    /// Whether a running VM has the clipboard channel; VMs started by older VisorVMs don't until they restart.
    public static func hasClipboard(_ machine: Machine) -> Bool {
        guard let qmp = try? QMP(socket: machine.qmpSocket.path, timeout: 3),
              let devices = try? qmp.execute("query-chardev") as? [[String: Any]] else { return false }
        return devices.contains { $0["label"] as? String == "vdagent0" }
    }

    /// QEMU device IDs of the boot framebuffer and the virtio GPU.
    public static let bootDisplay = "boot0"
    public static let gpuDisplay = "gpu0"
    /// Prefix of the install media's USB drives: media0, media1, ...
    static let mediaDevice = "media"

    /// Unplugs the install media from a running VM once setup is done, so it has
    /// the same devices as its next start and its snapshots load into either.
    public static func detachInstallMedia(_ machine: Machine) {
        guard let qmp = try? QMP(socket: machine.qmpSocket.path) else { return }
        for index in 0..<3 { _ = try? qmp.execute("device_del", ["id": "\(mediaDevice)\(index)"]) }
    }

    static func hostForwards(_ config: MachineConfig) -> [String] {
        var forwards = ["hostfwd=tcp:127.0.0.1:\(config.sshPort)-:22"]
        for forward in config.portForwards {
            forwards.append("hostfwd=\(forward.proto):\(forward.hostAddress):\(forward.hostPort)-:\(forward.guestPort)")
        }
        return forwards
    }

    /// Changes a running VM's port forwards without restarting it.
    public static func updateForwards(_ machine: Machine, removing: [PortForward], adding: [PortForward]) throws {
        let qmp = try QMP(socket: machine.qmpSocket.path)
        for forward in removing {
            _ = try qmp.human("hostfwd_remove net0 \(forward.proto):\(forward.hostAddress):\(forward.hostPort)")
        }
        for forward in adding {
            let output = try qmp.human("hostfwd_add net0 \(forward.proto):\(forward.hostAddress):\(forward.hostPort)-:\(forward.guestPort)")
            if !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw VisorVMError("QEMU couldn't forward port \(forward.hostPort): \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
    }

    /// A stable, locally administered MAC address, so Windows keeps its network settings.
    static func mac(for name: String) -> String {
        var hash: UInt32 = 2_166_136_261
        for byte in name.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        let bytes = [0x52, 0x54, 0x00, Int(hash >> 16 & 0xff), Int(hash >> 8 & 0xff), Int(hash & 0xff)]
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// Starts QEMU, optionally straight into a snapshot. Returns once its control socket answers.
    public static func start(_ machine: Machine, display: Display = .headless, loadingSnapshot snapshot: String? = nil) throws {
        guard !machine.isRunning else { throw VisorVMError("\(machine.name) is already running.") }
        try prepare(machine)
        try Paths.ensure(machine.runDirectory)
        for socket in [machine.qmpSocket, machine.gpuVNCSocket, machine.bootVNCSocket, machine.pidFile] {
            try? FileManager.default.removeItem(at: socket)
        }

        // No TPM: Hypervisor.framework maps memory in 16 KiB pages and QEMU's Arm TPM
        // (tpm-tis-device) has a 20 KiB window, so HVF rejects it. The answer file
        // skips Windows Setup's TPM check instead.

        var media: [URL] = []
        if !machine.config.installed {
            if let iso = machine.config.installMedia { media.append(URL(fileURLWithPath: iso)) }
            if FileManager.default.fileExists(atPath: machine.unattendImage.path) { media.append(machine.unattendImage) }
            let drivers = Paths.cache.appending(path: "virtio-win.iso")
            if machine.config.os == .windows, FileManager.default.fileExists(atPath: drivers.path) { media.append(drivers) }
        }
        var args = try arguments(for: machine, display: display, media: media)
        if let snapshot { args += ["-loadvm", snapshot] }

        try spawnDetached(try qemu(), args, log: machine.logFile)
        do {
            _ = try QMP(socket: machine.qmpSocket.path, timeout: 20)
        } catch {
            let log = (try? String(contentsOf: machine.logFile, encoding: .utf8)) ?? ""
            throw VisorVMError("QEMU didn't start: \(log.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// Starts a program in its own session, so it outlives the terminal that started it.
    static func spawnDetached(_ executable: String, _ args: [String], log: URL) throws {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        let argv = ([executable] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        guard status == 0 else { throw VisorVMError("Couldn't start \(executable): \(String(cString: strerror(status)))") }
    }

    /// Asks the guest to shut down, or pulls the plug when `force` is set.
    public static func stop(_ machine: Machine, force: Bool = false) throws {
        guard let pid = machine.pid else { throw VisorVMError("\(machine.name) isn't running.") }
        do {
            let qmp = try QMP(socket: machine.qmpSocket.path, timeout: 3)
            try qmp.execute(force ? "quit" : "system_powerdown")
        } catch {
            guard force else { throw error }
            kill(pid, SIGTERM)
        }
    }

    /// Waits until QEMU exits, up to `timeout` seconds. Returns whether it exited.
    public static func waitForExit(_ machine: Machine, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while machine.isRunning {
            if Date() > deadline { return false }
            usleep(500_000)
        }
        return true
    }
}
