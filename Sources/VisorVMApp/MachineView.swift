import VisorVMKit
import SwiftUI

struct MachineView: View {
    @Environment(AppModel.self) private var model
    let machine: Machine
    @State private var editing = false
    @State private var confirmingDelete = false

    var body: some View {
        let running = model.isRunning(machine)
        Group {
            if running {
                switch machine.config.engine {
                case .qemu: QEMUDisplay(machine: machine)
                case .apple: AppleDisplay(appleMachine: model.appleMachine(for: machine))
                }
            } else {
                stoppedView
            }
        }
        .navigationTitle(machine.name)
        .navigationSubtitle(model.activity[machine.name] ?? (running ? (machine.config.installed ? "Running" : "Installing") : "Stopped"))
        .toolbar {
            ToolbarItemGroup {
                if running {
                    Menu {
                        Button("Shut Down") { model.stop(machine) }
                        Button("Turn Off") { model.stop(machine, force: true) }
                        if machine.config.engine == .apple {
                            Button("Suspend") { model.suspend(machine) }
                        }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    } primaryAction: {
                        model.stop(machine)
                    }
                } else {
                    Button { model.start(machine) } label: { Label("Start", systemImage: "play.fill") }
                        .disabled(model.activity[machine.name] != nil)
                }
                SnapshotMenu(machine: machine)
                Button { editing = true } label: { Label("Settings", systemImage: "slider.horizontal.3") }
            }
        }
        .sheet(isPresented: $editing) { SettingsSheet(machine: machine) }
        .confirmationDialog("Delete \(machine.name) and its disk?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { model.delete(machine) }
        }
    }

    private var stoppedView: some View {
        let config = machine.config
        return VStack(spacing: 18) {
            Image(systemName: config.os.symbol)
                .font(.system(size: 64, weight: .thin))
                .foregroundStyle(.secondary)
            Text(machine.name).font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow { Text("System").foregroundStyle(.secondary); Text("\(config.os.displayName) on \(config.engine == .qemu ? "QEMU + Hypervisor.framework" : "Virtualization.framework")") }
                GridRow { Text("CPUs").foregroundStyle(.secondary); Text("\(config.cpus)") }
                GridRow { Text("Memory").foregroundStyle(.secondary); Text("\(config.memoryMB / 1024) GB") }
                GridRow { Text("Disk").foregroundStyle(.secondary); Text("\(config.diskGB) GB, \(diskUsage) used") }
                if config.os == .windows {
                    GridRow { Text("Sign in").foregroundStyle(.secondary); Text("\(config.username) / \(machine.password)").textSelection(.enabled) }
                }
            }
            .font(.callout)
            HStack {
                Button { model.start(machine) } label: { Label("Start", systemImage: "play.fill").frame(minWidth: 80) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.activity[machine.name] != nil)
                Button("Delete…", role: .destructive) { confirmingDelete = true }
                    .controlSize(.large)
            }
            if let activity = model.activity[machine.name] {
                ProgressView(activity).controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var diskUsage: String {
        let values = try? machine.disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
        return ByteCountFormatter.string(fromByteCount: Int64(values?.totalFileAllocatedSize ?? 0), countStyle: .file)
    }
}

struct SnapshotMenu: View {
    @Environment(AppModel.self) private var model
    let machine: Machine

    var body: some View {
        Menu {
            Button("Take Snapshot") { model.takeSnapshot(machine) }
            let snapshots = model.snapshots(machine)
            if !snapshots.isEmpty {
                Divider()
                ForEach(snapshots, id: \.self) { name in
                    Menu(name) {
                        Button("Revert to This Snapshot") { model.revert(machine, to: name) }
                        Button("Delete", role: .destructive) { model.deleteSnapshot(machine, name) }
                    }
                }
            }
        } label: {
            Label("Snapshots", systemImage: "clock.arrow.circlepath")
        }
        .disabled(model.activity[machine.name] != nil)
    }
}
