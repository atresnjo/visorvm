import AppKit
import VisorVMKit
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var creating = false

    var body: some View {
        VStack(spacing: 0) {
            TabStrip()
            Divider()
            detail
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { model.palette = .go } label: { Label("Go to VM", systemImage: "magnifyingglass") }
                    .help("Go to a VM or create one (⌘K)")
            }
        }
        .overlay(alignment: .top) {
            if let mode = model.palette {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.001).onTapGesture { model.palette = nil }
                    CommandPalette(mode: mode) { creating = true }
                        .padding(.top, 60)
                }
            }
        }
        .onChange(of: model.palette == nil) { _, closed in
            if closed { DispatchQueue.main.async { focusVMScreen() } }
        }
        .sheet(isPresented: $creating) { NewMachineSheet() }
        .alert("VisorVM", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    @ViewBuilder private var detail: some View {
        if let machine = model.selected {
            MachineView(machine: machine)
                .id(machine.name)
        } else if let name = model.selection, let activity = model.activity[name] {
            ProgressView(activity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(name)
        } else if model.machines.isEmpty {
            ContentUnavailableView {
                Label("No VMs", systemImage: "desktopcomputer")
            } description: {
                Text("Ubuntu sets itself up in a few minutes; Windows in under half an hour.")
            } actions: {
                HStack {
                    Button("New Ubuntu VM") { model.quickCreate(.linux) }.buttonStyle(.borderedProminent)
                    Button("New Windows 11 VM") { model.quickCreate(.windows) }
                    Button("More…") { model.palette = .create }
                }
            }
            .navigationTitle("VisorVM")
        } else {
            ContentUnavailableView {
                Label("No VM Open", systemImage: "rectangle.on.rectangle")
            } description: {
                Text("Open a VM with ⌘K, or make a new one with ⌘N.")
            } actions: {
                Button("Go to VM…") { model.palette = .go }.buttonStyle(.borderedProminent)
            }
            .navigationTitle("VisorVM")
        }
    }

    /// Gives the keyboard back to the VM's screen once the palette closes.
    private func focusVMScreen() {
        guard let window = NSApp.keyWindow, let content = window.contentView else { return }
        func find(_ view: NSView) -> NSView? {
            if view is VNCView || view is AppleScreenView { return view }
            return view.subviews.lazy.compactMap(find).first
        }
        if let screen = find(content) { window.makeFirstResponder(screen) }
    }
}

/// The open VMs, one tab each, with a button to create another.
struct TabStrip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(model.tabs, id: \.self) { name in
                        TabButton(name: name)
                    }
                }
                .padding(.horizontal, 8)
            }
            Button { model.palette = .create } label: {
                Image(systemName: "plus").frame(width: 28, height: 26)
            }
            .buttonStyle(.borderless)
            .help("New VM (⌘N)")
            .padding(.trailing, 8)
        }
        .frame(height: 36)
        .background(.bar)
    }
}

struct TabButton: View {
    @Environment(AppModel.self) private var model
    let name: String
    @State private var hovering = false

    var body: some View {
        let machine = model.machines.first { $0.name == name }
        let selected = model.selection == name
        let activity = model.activity[name]
        HStack(spacing: 7) {
            Image(systemName: machine?.config.os.symbol ?? "hourglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text(name).lineLimit(1)
            if activity != nil {
                ProgressView().controlSize(.mini)
            } else if let machine {
                Circle()
                    .fill(model.isRunning(machine) ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 6, height: 6)
            }
            Button { model.closeTab(name) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.borderless)
            .opacity(hovering || selected ? 1 : 0)
            .help("Close Tab. The VM keeps running.")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(selected ? AnyShapeStyle(.background) : hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
                .shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 1, y: 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture { model.selection = name }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.selection = name }
        .accessibilityAction(named: "Close Tab") { model.closeTab(name) }
        .help(activity ?? machine.map { "\($0.config.os.displayName), \(model.isRunning($0) ? "running" : "stopped")" } ?? name)
        .contextMenu {
            if let machine, activity == nil {
                if model.isRunning(machine) {
                    Button("Shut Down") { model.stop(machine) }
                    Button("Turn Off") { model.stop(machine, force: true) }
                } else {
                    Button("Start") { model.start(machine) }
                }
                Divider()
            }
            Button("Close Tab") { model.closeTab(name) }
        }
    }
}

extension GuestOS {
    var symbol: String {
        switch self {
        case .windows: "pc"
        case .linux: "terminal"
        case .macos: "apple.logo"
        }
    }
}
