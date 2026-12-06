import Foundation

/// Creates Ubuntu VMs on QEMU from Ubuntu's cloud image, set up by cloud-init.
public enum LinuxSetup {
    public static let version = "26.04"
    static var imageName: String { "ubuntu-\(version)-server-cloudimg-arm64.img" }
    static var imageURL: String { "https://cloud-images.ubuntu.com/releases/\(version)/release/\(imageName)" }
    public static var cachedImage: URL { Paths.cache.appending(path: imageName) }

    /// Downloads Ubuntu's Arm64 cloud image and checks it against Ubuntu's SHA256SUMS.
    @discardableResult
    public static func fetchImage(log: (String) -> Void = { print($0) }) throws -> URL {
        guard !FileManager.default.fileExists(atPath: cachedImage.path) else { return cachedImage }
        try Paths.ensure(Paths.cache)
        log("Downloading Ubuntu \(version) (about 600 MB)...")
        let sums = try Shell.check("/usr/bin/curl", ["-fsSL", "https://cloud-images.ubuntu.com/releases/\(version)/release/SHA256SUMS"])
        guard let expected = sums.split(whereSeparator: \.isNewline)
            .first(where: { $0.hasSuffix("*\(imageName)") || $0.hasSuffix(" \(imageName)") })?
            .split(separator: " ").first.map(String.init) else {
            throw VisorVMError("Ubuntu's SHA256SUMS doesn't list \(imageName).")
        }
        let partial = cachedImage.appendingPathExtension("part")
        if let aria2 = Shell.which("aria2c") {
            try Shell.check(aria2, ["--no-conf", "--console-log-level=warn", "-x16", "-s16", "--allow-overwrite=true",
                                    "-d", partial.deletingLastPathComponent().path, "-o", partial.lastPathComponent, imageURL])
        } else {
            try Shell.check("/usr/bin/curl", ["-fL", "-o", partial.path, imageURL])
        }
        let actual = try Shell.check("/usr/bin/shasum", ["-a", "256", partial.path]).split(separator: " ").first.map(String.init)
        guard actual == expected else {
            try? FileManager.default.removeItem(at: partial)
            throw VisorVMError("The Ubuntu image's checksum doesn't match Ubuntu's SHA256SUMS. Try again.")
        }
        try FileManager.default.moveItem(at: partial, to: cachedImage)
        return cachedImage
    }

    /// Makes the VM bundle: its own copy of the cloud image, grown to `diskGB`, and the cloud-init seed.
    public static func create(name: String, cpus: Int, memoryMB: Int, diskGB: Int, desktop: Bool = true) throws -> Machine {
        let image = try fetchImage(log: { _ in })
        let publicKey = try Guest.ensureKey()
        let config = MachineConfig(name: name, os: .linux, engine: .qemu, cpus: cpus, memoryMB: memoryMB, diskGB: diskGB)
        let machine = try MachineStore.create(config)
        do {
            let qemuImg = try QEMUEngine.qemuImg()
            try Shell.check(qemuImg, ["convert", "-q", "-f", "qcow2", "-O", "qcow2", image.path, machine.disk.path])
            try Shell.check(qemuImg, ["resize", "-q", machine.disk.path, "\(diskGB)G"])
            let hostname = String(name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(63))
                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            try CloudInit(
                hostname: hostname.isEmpty ? "visorvm" : hostname,
                username: config.username,
                password: machine.password,
                authorizedKey: publicKey,
                desktop: desktop
            ).writeImage(to: machine.unattendImage)
            try QEMUEngine.prepare(machine)
        } catch {
            try? FileManager.default.removeItem(at: machine.url)
            throw error
        }
        return machine
    }

    /// Whether cloud-init finished VisorVM's setup.
    public static func isReady(_ machine: Machine) -> Bool {
        (try? Guest.exec(machine, "test -f /var/lib/visorvm/ready", connectTimeout: 5).status) == 0
    }

    /// Waits for cloud-init to finish, then detaches the seed for later boots.
    public static func waitForInstall(_ machine: Machine, timeout: TimeInterval, progress: (TimeInterval) -> Void = { _ in }) throws {
        let start = Date()
        while !isReady(machine) {
            guard machine.isRunning else { throw VisorVMError("\(machine.name) stopped before Ubuntu finished setting up. See \(machine.logFile.path).") }
            let elapsed = Date().timeIntervalSince(start)
            guard elapsed < timeout else { throw VisorVMError("Ubuntu didn't finish setting up in \(Int(timeout / 60)) minutes.") }
            progress(elapsed)
            sleep(10)
        }
        try machine.update { $0.installed = true }
        QEMUEngine.detachInstallMedia(machine)
        try? FileManager.default.removeItem(at: machine.unattendImage)
    }
}
