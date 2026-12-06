import Foundation
@preconcurrency import Virtualization

/// Runs macOS and Linux guests with Apple's Virtualization framework, inside
/// the process that creates it (VisorVM.app). Needs the
/// com.apple.security.virtualization entitlement.
@MainActor
public final class AppleMachine: NSObject, VZVirtualMachineDelegate {
    public let machine: Machine
    public private(set) var vm: VZVirtualMachine?
    /// Called when the VM starts, stops or fails.
    public var onChange: (() -> Void)?
    public private(set) var lastError: String?

    public init(machine: Machine) {
        self.machine = machine
    }

    public var isRunning: Bool {
        guard let vm else { return false }
        return [.running, .paused, .starting, .pausing, .resuming, .saving, .restoring].contains(vm.state)
    }

    // MARK: Creating

    /// Makes a Linux VM that boots `iso` with UEFI.
    public static func createLinux(name: String, iso: URL, cpus: Int, memoryMB: Int, diskGB: Int) throws -> Machine {
        let machine = try MachineStore.create(MachineConfig(
            name: name, os: .linux, engine: .apple, cpus: cpus, memoryMB: memoryMB, diskGB: diskGB,
            username: NSUserName(), installMedia: iso.path
        ))
        try createDisk(machine)
        _ = try VZEFIVariableStore(creatingVariableStoreAt: machine.efiVars)
        try VZGenericMachineIdentifier().dataRepresentation.write(to: machine.machineIdentifier)
        return machine
    }

    /// Makes a macOS VM and installs `ipsw` into it.
    public static func createMac(name: String, ipsw: URL, cpus: Int, memoryMB: Int, diskGB: Int,
                                 progress: @escaping @Sendable (Double) -> Void) async throws -> Machine {
        let image = try await VZMacOSRestoreImage.image(from: ipsw)
        guard let requirements = image.mostFeaturefulSupportedConfiguration else {
            throw VisorVMError("This Mac can't run macOS \(image.operatingSystemVersion.majorVersion) in a VM.")
        }
        let machine = try MachineStore.create(MachineConfig(
            name: name, os: .macos, engine: .apple,
            cpus: max(cpus, requirements.minimumSupportedCPUCount),
            memoryMB: max(memoryMB, Int(requirements.minimumSupportedMemorySize / 1_048_576)),
            diskGB: diskGB, username: NSUserName(), installMedia: ipsw.path
        ))
        do {
            try createDisk(machine)
            try requirements.hardwareModel.dataRepresentation.write(to: machine.hardwareModel)
            _ = try VZMacAuxiliaryStorage(creatingStorageAt: machine.auxiliaryStorage, hardwareModel: requirements.hardwareModel)
            try VZMacMachineIdentifier().dataRepresentation.write(to: machine.machineIdentifier)

            let apple = AppleMachine(machine: machine)
            let vm = VZVirtualMachine(configuration: try apple.configuration(installing: false))
            let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: ipsw)
            let observation = installer.progress.observe(\.fractionCompleted) { value, _ in progress(value.fractionCompleted) }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                installer.install { continuation.resume(with: $0) }
            }
            observation.invalidate()
            try machine.update {
                $0.installed = true
                $0.installMedia = nil
            }
            return machine
        } catch {
            try? FileManager.default.removeItem(at: machine.url)
            throw error
        }
    }

    /// Downloads the newest macOS this Mac supports to the cache.
    public static func downloadLatestMacOS(progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let image = try await VZMacOSRestoreImage.latestSupported
        try Paths.ensure(Paths.cache)
        let file = Paths.cache.appending(path: "macOS-\(image.buildVersion).ipsw")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        let downloader = Downloader(progress: progress)
        let temporary = try await downloader.download(image.url)
        try FileManager.default.moveItem(at: temporary, to: file)
        return file
    }

    /// A sparse raw disk: it only takes the space the guest writes.
    static func createDisk(_ machine: Machine) throws {
        FileManager.default.createFile(atPath: machine.disk.path, contents: nil)
        let handle = try FileHandle(forWritingTo: machine.disk)
        try handle.truncate(atOffset: UInt64(machine.config.diskGB) * 1_073_741_824)
        try handle.close()
    }

    // MARK: Running

    public func start() async throws {
        guard !isRunning else { return }
        let vm = VZVirtualMachine(configuration: try configuration(installing: !machine.config.installed))
        vm.delegate = self
        self.vm = vm
        lastError = nil
        if FileManager.default.fileExists(atPath: machine.savedState.path) {
            // Resume where the VM was suspended.
            do {
                try await vm.restoreMachineStateFrom(url: machine.savedState)
                try FileManager.default.removeItem(at: machine.savedState)
                try await vm.resume()
                didStart()
                return
            } catch {
                try? FileManager.default.removeItem(at: machine.savedState)
                self.vm = VZVirtualMachine(configuration: try configuration(installing: false))
                self.vm?.delegate = self
            }
        }
        try await self.vm!.start()
        didStart()
    }

    /// Asks the guest to shut down, or stops it at once when `force` is set.
    public func stop(force: Bool = false) async throws {
        guard let vm, isRunning else { return }
        if force || !vm.canRequestStop {
            try await vm.stop()
            didStop()
        } else {
            try vm.requestStop()
        }
    }

    /// Saves the VM's memory to disk and stops it; `start` resumes from there.
    public func suspend() async throws {
        guard let vm, vm.state == .running else { return }
        try await vm.pause()
        try await vm.saveMachineStateTo(url: machine.savedState)
        try await vm.stop()
        didStop()
    }

    public func pause() async throws { try await vm?.pause(); onChange?() }
    public func resume() async throws { try await vm?.resume(); onChange?() }

    // MARK: Snapshots

    public func snapshots() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: machine.snapshotsDirectory.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Clones the disk and firmware files (APFS clones cost nothing until they change)
    /// and, while running, the VM's memory too.
    public func takeSnapshot(_ name: String) async throws {
        try Snapshots.validate(name)
        let folder = machine.snapshotsDirectory.appending(path: name, directoryHint: .isDirectory)
        guard !FileManager.default.fileExists(atPath: folder.path) else { throw VisorVMError("There's already a snapshot named \(name).") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wasRunning = vm?.state == .running
        if wasRunning { try await vm!.pause() }
        do {
            if wasRunning { try await vm!.saveMachineStateTo(url: folder.appending(path: "state.vzvmsave")) }
            for file in snapshotFiles where FileManager.default.fileExists(atPath: file.path) {
                try clone(file, to: folder.appending(path: file.lastPathComponent))
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            if wasRunning { try? await vm!.resume() }
            throw error
        }
        if wasRunning { try await vm!.resume() }
    }

    public func revert(to name: String) async throws {
        let folder = machine.snapshotsDirectory.appending(path: name, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: folder.path) else { throw VisorVMError("No snapshot named \(name).") }
        if isRunning { try await stop(force: true) }
        for file in snapshotFiles {
            let saved = folder.appending(path: file.lastPathComponent)
            guard FileManager.default.fileExists(atPath: saved.path) else { continue }
            try? FileManager.default.removeItem(at: file)
            try clone(saved, to: file)
        }
        let state = folder.appending(path: "state.vzvmsave")
        if FileManager.default.fileExists(atPath: state.path) {
            try? FileManager.default.removeItem(at: machine.savedState)
            try clone(state, to: machine.savedState)
            try await start()
        }
    }

    public func deleteSnapshot(_ name: String) throws {
        try Snapshots.validate(name)
        try FileManager.default.removeItem(at: machine.snapshotsDirectory.appending(path: name, directoryHint: .isDirectory))
    }

    private var snapshotFiles: [URL] { [machine.disk, machine.efiVars, machine.auxiliaryStorage] }

    private func clone(_ source: URL, to destination: URL) throws {
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
            throw VisorVMError("Couldn't copy \(source.lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }

    // MARK: VZVirtualMachineDelegate

    nonisolated public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        MainActor.assumeIsolated { didStop() }
    }

    nonisolated public func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        MainActor.assumeIsolated {
            lastError = error.localizedDescription
            didStop()
        }
    }

    private func didStart() {
        try? Paths.ensure(machine.runDirectory)
        try? "\(getpid())".write(to: machine.pidFile, atomically: true, encoding: .utf8)
        onChange?()
    }

    private func didStop() {
        try? FileManager.default.removeItem(at: machine.pidFile)
        // A Linux installer ejects nothing on its own; once a VM has booted its disk, drop the ISO.
        if machine.config.os == .linux, !machine.config.installed, lastError == nil {
            try? machine.update { $0.installed = true; $0.installMedia = nil }
        }
        onChange?()
    }

    // MARK: Configuration

    func configuration(installing: Bool) throws -> VZVirtualMachineConfiguration {
        let config = machine.config
        let configuration = VZVirtualMachineConfiguration()
        configuration.cpuCount = max(VZVirtualMachineConfiguration.minimumAllowedCPUCount, min(config.cpus, VZVirtualMachineConfiguration.maximumAllowedCPUCount))
        configuration.memorySize = UInt64(config.memoryMB) * 1_048_576

        var storage: [VZStorageDeviceConfiguration] = [
            VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(
                url: machine.disk, readOnly: false, cachingMode: .automatic, synchronizationMode: .fsync)),
        ]
        if installing, config.os == .linux, let iso = config.installMedia {
            storage.append(VZUSBMassStorageDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: iso), readOnly: true)))
        }
        configuration.storageDevices = storage

        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        network.macAddress = VZMACAddress(string: QEMUEngine.mac(for: config.name)) ?? .randomLocallyAdministered()
        configuration.networkDevices = [network]
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        configuration.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        if config.audio {
            let sound = VZVirtioSoundDeviceConfiguration()
            let output = VZVirtioSoundDeviceOutputStreamConfiguration()
            output.sink = VZHostAudioOutputStreamSink()
            let input = VZVirtioSoundDeviceInputStreamConfiguration()
            input.source = VZHostAudioInputStreamSource()
            sound.streams = [output, input]
            configuration.audioDevices = [sound]
        }

        // Mac folders, mounted in the guest by tag "visorvm".
        if !config.sharedFolders.isEmpty {
            var directories: [String: VZSharedDirectory] = [:]
            for folder in config.sharedFolders {
                directories[folder.tag] = VZSharedDirectory(url: URL(fileURLWithPath: folder.path), readOnly: folder.readOnly)
            }
            let share = VZVirtioFileSystemDeviceConfiguration(tag: config.os == .macos ? VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag : "visorvm")
            share.share = VZMultipleDirectoryShare(directories: directories)
            configuration.directorySharingDevices = [share]
        }

        // Clipboard sharing through the SPICE agent.
        let console = VZVirtioConsoleDeviceConfiguration()
        let port = VZVirtioConsolePortConfiguration()
        port.name = VZSpiceAgentPortAttachment.spiceAgentPortName
        let agent = VZSpiceAgentPortAttachment()
        agent.sharesClipboard = true
        port.attachment = agent
        console.ports[0] = port
        configuration.consoleDevices = [console]

        switch config.os {
        case .macos:
            let platform = VZMacPlatformConfiguration()
            guard let model = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: machine.hardwareModel)),
                  let identifier = VZMacMachineIdentifier(dataRepresentation: try Data(contentsOf: machine.machineIdentifier)) else {
                throw VisorVMError("\(config.name)'s hardware files are damaged.")
            }
            platform.hardwareModel = model
            platform.machineIdentifier = identifier
            platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: machine.auxiliaryStorage)
            configuration.platform = platform
            configuration.bootLoader = VZMacOSBootLoader()
            let graphics = VZMacGraphicsDeviceConfiguration()
            graphics.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: config.displayWidth * 2, heightInPixels: config.displayHeight * 2, pixelsPerInch: 220)]
            configuration.graphicsDevices = [graphics]
            configuration.keyboards = [VZMacKeyboardConfiguration()]
            configuration.pointingDevices = [VZMacTrackpadConfiguration()]
        case .linux:
            let platform = VZGenericPlatformConfiguration()
            if let data = try? Data(contentsOf: machine.machineIdentifier), let identifier = VZGenericMachineIdentifier(dataRepresentation: data) {
                platform.machineIdentifier = identifier
            }
            configuration.platform = platform
            let loader = VZEFIBootLoader()
            loader.variableStore = VZEFIVariableStore(url: machine.efiVars)
            configuration.bootLoader = loader
            let graphics = VZVirtioGraphicsDeviceConfiguration()
            graphics.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: config.displayWidth, heightInPixels: config.displayHeight)]
            configuration.graphicsDevices = [graphics]
            configuration.keyboards = [VZUSBKeyboardConfiguration()]
            configuration.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
            if VZLinuxRosettaDirectoryShare.availability == .installed {
                let rosetta = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
                rosetta.share = try VZLinuxRosettaDirectoryShare()
                configuration.directorySharingDevices.append(rosetta)
            }
        case .windows:
            throw VisorVMError("Windows runs on QEMU, not Apple's Virtualization framework.")
        }

        try configuration.validate()
        return configuration
    }
}

/// Downloads a file with progress, for macOS restore images.
final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?

    init(progress: @escaping @Sendable (Double) -> Void) {
        self.progress = progress
    }

    func download(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is deleted when this returns, so move it first.
        let kept = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            continuation?.resume(returning: kept)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { continuation?.resume(throwing: error); continuation = nil }
    }
}
