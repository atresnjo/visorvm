import AppKit
import VisorVMKit
import SwiftUI

struct NewMachineSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var request = AppModel.NewMachine()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New VM").font(.title2.weight(.semibold))
            Picker("System", selection: $request.os) {
                Text("Windows 11").tag(GuestOS.windows)
                Text("Linux").tag(GuestOS.linux)
                Text("macOS").tag(GuestOS.macos)
            }
            .pickerStyle(.segmented)
            .onChange(of: request.os) { _, os in
                request.iso = nil
                request.name = model.uniqueName(os.productName)
            }

            Form {
                TextField("Name", text: $request.name)
                LabeledContent(installerLabel) {
                    HStack {
                        Text(request.iso?.lastPathComponent ?? defaultInstaller)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Choose…", action: chooseInstaller)
                        if request.iso != nil { Button("Default") { request.iso = nil } }
                    }
                }
                Stepper("CPUs: \(request.cpus)", value: $request.cpus, in: 1...ProcessInfo.processInfo.activeProcessorCount)
                Stepper("Memory: \(request.memoryGB) GB", value: $request.memoryGB, in: 2...VMLimits.maxMemoryGB, step: 2)
                Stepper("Disk: \(request.diskGB) GB", value: $request.diskGB, in: 32...2048, step: 16)
            }
            .formStyle(.grouped)

            Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") {
                    model.create(request)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(request.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private var installerLabel: String { request.os == .macos ? "Restore image" : "ISO" }

    private var defaultInstaller: String {
        switch request.os {
        case .windows: WindowsSetup.cachedISO()?.lastPathComponent ?? "Download from Windows Update"
        case .linux: "Ubuntu \(LinuxSetup.version), set up for you"
        case .macos: "Download the latest macOS"
        }
    }

    private var note: String {
        switch request.os {
        case .windows:
            "Windows installs on its own: no product key, no Microsoft account. VisorVM creates a local administrator and sets up SSH, so `visorvm exec` and coding agents can reach it."
        case .linux:
            request.iso == nil
                ? "Ubuntu sets itself up with a GNOME desktop and SSH, so `visorvm exec` and coding agents can reach it."
                : "Your ISO installs by hand on Apple's Virtualization framework, with Rosetta for x86 programs. Agents can't drive it."
        case .macos:
            "macOS runs on Apple's Virtualization framework. The restore image is about 18 GB."
        }
    }

    private func chooseInstaller() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = request.os == .macos ? [.init(filenameExtension: "ipsw")!] : [.init(filenameExtension: "iso")!]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { request.iso = panel.url }
    }
}

struct SettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let machine: Machine
    @State private var config: MachineConfig
    @State private var newHost = ""
    @State private var newGuest = ""

    init(machine: Machine) {
        self.machine = machine
        _config = State(initialValue: machine.config)
    }

    static var screenSizes: [String] {
        let common = ["1280x800", "1440x900", "1920x1080", "1920x1200", "2560x1440", "2560x1600", "3840x2160"]
        guard let screen = NSScreen.main else { return common }
        // The Mac's own screen, in points, fills a full-screen window exactly.
        let own = "\(Int(screen.frame.width))x\(Int(screen.frame.height))"
        return common.contains(own) ? common : [own] + common
    }

    var body: some View {
        let running = model.isRunning(machine)
        VStack(alignment: .leading, spacing: 12) {
            Text("\(machine.name) Settings").font(.title2.weight(.semibold))
            Form {
                Section("Hardware") {
                    Stepper("CPUs: \(config.cpus)", value: $config.cpus, in: 1...ProcessInfo.processInfo.activeProcessorCount)
                    Stepper("Memory: \(config.memoryMB / 1024) GB", value: $config.memoryMB, in: 2048...max(2048, VMLimits.maxMemoryGB * 1024), step: 2048)
                    Picker("Screen", selection: Binding(
                        get: { "\(config.displayWidth)x\(config.displayHeight)" },
                        set: { value in
                            let parts = value.split(separator: "x").compactMap { Int($0) }
                            config.displayWidth = parts[0]
                            config.displayHeight = parts[1]
                        }
                    )) {
                        ForEach(Self.screenSizes, id: \.self) { Text($0.replacingOccurrences(of: "x", with: " × ")).tag($0) }
                    }
                    Toggle("Sound and microphone", isOn: $config.audio)
                    if running { Text("Hardware changes apply the next time the VM starts.").font(.caption).foregroundStyle(.secondary) }
                }
                Section("Agents") {
                    Toggle("Allow coding agents to control this VM", isOn: $config.agentControl)
                    LabeledContent("Claude Code") {
                        Button("Copy MCP Command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.mcpCommand, forType: .string)
                        }
                    }
                }
                if machine.config.engine == .qemu {
                    Section("Port forwarding (Mac → VM)") {
                        LabeledContent("SSH") { Text("127.0.0.1:\(config.sshPort) → 22") }
                        ForEach(config.portForwards, id: \.self) { forward in
                            HStack {
                                Text("\(forward.hostAddress):\(forward.hostPort) → \(forward.guestPort)/\(forward.proto)")
                                Spacer()
                                Button(role: .destructive) { config.portForwards.removeAll { $0 == forward } } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.borderless)
                            }
                        }
                        HStack {
                            TextField("Mac port", text: $newHost).frame(width: 90)
                            TextField("VM port", text: $newGuest).frame(width: 90)
                            Button("Add") {
                                if let host = Int(newHost), let guest = Int(newGuest) {
                                    config.portForwards.append(PortForward(hostPort: host, guestPort: guest))
                                    newHost = ""; newGuest = ""
                                }
                            }
                        }
                    }
                } else {
                    Section("Shared folders") {
                        ForEach(config.sharedFolders, id: \.self) { folder in
                            HStack {
                                Text(folder.path).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button(role: .destructive) { config.sharedFolders.removeAll { $0 == folder } } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.borderless)
                            }
                        }
                        Button("Add Folder…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            if panel.runModal() == .OK, let url = panel.url {
                                config.sharedFolders.append(SharedFolder(path: url.path, tag: url.lastPathComponent))
                            }
                        }
                        Text(machine.config.os == .linux ? "Mount in Linux with: sudo mount -t virtiofs visorvm /mnt" : "They appear in macOS under /Volumes/My Shared Files.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        try machine.update { $0 = config }
                        model.refresh()
                        dismiss()
                    } catch {
                        model.errorMessage = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 560)
    }
}

enum VMLimits {
    /// Three quarters of the Mac's memory, so the Mac keeps room for itself.
    static var maxMemoryGB: Int { Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) * 3 / 4 }
}
