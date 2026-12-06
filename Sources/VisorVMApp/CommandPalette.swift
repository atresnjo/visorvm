import AppKit
import VisorVMKit
import SwiftUI

/// ⌘K: switch to a VM, create one, or act on the current one, by typing.
struct CommandPalette: View {
    @Environment(AppModel.self) private var model
    let mode: PaletteMode
    /// Opens the New VM sheet, for settings beyond the defaults.
    let createWithOptions: () -> Void
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    struct Item: Identifiable {
        let id: String
        let title: String
        var subtitle = ""
        let symbol: String
        let run: () -> Void
    }

    struct Section: Identifiable {
        let id: String
        let title: String
        let items: [Item]
        /// Index of the first item among all items, for highlighting and the arrow keys.
        var start = 0
    }

    var body: some View {
        let sections = self.sections
        let items = sections.flatMap(\.items)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(mode == .create ? "Name the new VM, or pick a system" : "Go to a VM, or create one", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { run(items) }
            }
            .padding(.horizontal, 16)
            .frame(height: 50)

            if !items.isEmpty {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(sections) { section in
                                header(section.title, first: section.start == 0)
                                ForEach(Array(section.items.enumerated()), id: \.element.id) { offset, item in
                                    let index = section.start + offset
                                    row(item, highlighted: index == highlighted)
                                        .id(index)
                                        .onTapGesture { highlighted = index; run(items) }
                                        .onHover { if $0 { highlighted = index } }
                                        .accessibilityElement(children: .ignore)
                                        .accessibilityLabel(item.title)
                                        .accessibilityAddTraits(.isButton)
                                        .accessibilityAction { highlighted = index; run(items) }
                                }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 340)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: highlighted) { _, index in proxy.scrollTo(index) }
                }
            }
        }
        .frame(width: 560)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 12)
        .onKeyPress(.upArrow) { move(-1, in: items); return .handled }
        .onKeyPress(.downArrow) { move(1, in: items); return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
        .onChange(of: query) { highlighted = 0 }
        .onAppear { focused = true }
    }

    private func header(_ title: String, first: Bool) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.top, first ? 4 : 10)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ item: Item, highlighted: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol)
                .frame(width: 20)
                .foregroundStyle(highlighted ? Color.white : Color.secondary)
            Text(item.title)
            Spacer()
            Text(item.subtitle)
                .font(.callout)
                .foregroundStyle(highlighted ? Color.white.opacity(0.8) : Color.secondary)
        }
        .foregroundStyle(highlighted ? Color.white : Color.primary)
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(highlighted ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }

    // MARK: Items

    private var sections: [Section] {
        let text = query.trimmingCharacters(in: .whitespaces)
        // Open tabs first, then the rest; the VM already on screen last, so Return switches.
        let all = model.tabs + model.machines.map(\.name).filter { !model.tabs.contains($0) }
        let vms = all.filter { $0 != model.selection } + all.filter { $0 == model.selection }
        let goTo = vms.filter { matches($0, text) }.map { name in
            Item(id: "go:\(name)", title: name, subtitle: status(name), symbol: symbol(name)) { model.show(name) }
        }

        // Typing a name that isn't taken offers to create a VM with it.
        let taken = vms.contains { $0.caseInsensitiveCompare(text) == .orderedSame }
        let newName = text.isEmpty || taken || systemNames.contains(text.lowercased()) ? nil : text
        let create = [GuestOS.linux, .windows, .macos].compactMap { os -> Item? in
            let title = newName.map { "New \(os.productName) VM “\($0)”" } ?? "New \(os.productName) VM"
            guard newName != nil || matches(title, text) || matches(os.displayName, text) else { return nil }
            return Item(id: "new:\(os.rawValue)", title: title, subtitle: os.setupNote, symbol: os.symbol) {
                model.quickCreate(os, name: newName)
            }
        } + (matches("New VM with options", text) ? [Item(id: "new:options", title: "New VM with Options…", symbol: "slider.horizontal.3", run: createWithOptions)] : [])

        let current = currentActions.filter { matches($0.title, text) }
        let general = [
            Item(id: "mcp", title: "Copy Claude Code MCP Command", symbol: "doc.on.clipboard") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.mcpCommand, forType: .string)
            },
        ].filter { matches($0.title, text) }

        let machines = Section(id: "machines", title: "Available Machines", items: goTo)
        let new = Section(id: "new", title: "New Machine", items: create)
        let actions = Section(id: "current", title: model.selected.map(\.name) ?? "", items: current)
        let app = Section(id: "app", title: "VisorVM", items: general)
        var start = 0
        return (mode == .create ? [new, machines, actions, app] : [machines, new, actions, app])
            .filter { !$0.items.isEmpty }
            .map { section in
                var section = section
                section.start = start
                start += section.items.count
                return section
            }
    }

    /// Actions on the VM in the selected tab.
    private var currentActions: [Item] {
        guard let machine = model.selected, model.activity[machine.name] == nil else { return [] }
        let name = machine.name
        if model.isRunning(machine) {
            var actions = [
                Item(id: "stop", title: "Shut Down \(name)", symbol: "stop.fill") { model.stop(machine) },
                Item(id: "off", title: "Turn Off \(name)", symbol: "power") { model.stop(machine, force: true) },
                Item(id: "snap", title: "Take Snapshot of \(name)", symbol: "camera") { model.takeSnapshot(machine) },
            ]
            if machine.config.os == .windows, machine.config.engine == .qemu {
                actions.append(Item(id: "clipboard", title: "Set Up Clipboard Sharing in \(name)", symbol: "doc.on.clipboard") { model.setUpClipboard(machine) })
            }
            actions += model.snapshots(machine).map { snapshot in
                Item(id: "revert:\(snapshot)", title: "Revert \(name) to \(snapshot)", symbol: "clock.arrow.circlepath") {
                    model.revert(machine, to: snapshot)
                }
            }
            return actions
        }
        return [Item(id: "start", title: "Start \(name)", symbol: "play.fill") { model.start(machine) }]
    }

    private var systemNames: Set<String> {
        Set([GuestOS.linux, .windows, .macos].flatMap { [$0.displayName.lowercased(), $0.productName.lowercased()] })
    }

    /// Every word of the query appears in the text, in any order.
    private func matches(_ text: String, _ query: String) -> Bool {
        query.split(separator: " ").allSatisfy { text.localizedCaseInsensitiveContains($0) }
    }

    private func status(_ name: String) -> String {
        if let activity = model.activity[name] { return activity }
        guard let machine = model.machines.first(where: { $0.name == name }) else { return "" }
        return "\(machine.config.os.displayName) · \(model.isRunning(machine) ? "Running" : "Stopped")"
    }

    private func symbol(_ name: String) -> String {
        model.machines.first { $0.name == name }?.config.os.symbol ?? "hourglass"
    }

    private func move(_ step: Int, in items: [Item]) {
        guard !items.isEmpty else { return }
        highlighted = (highlighted + step + items.count) % items.count
    }

    private func run(_ items: [Item]) {
        guard items.indices.contains(highlighted) else { return }
        let item = items[highlighted]
        dismiss()
        item.run()
    }

    private func dismiss() {
        model.palette = nil
    }
}

extension GuestOS {
    var productName: String {
        switch self {
        case .windows: "Windows 11"
        case .linux: "Ubuntu"
        case .macos: "macOS"
        }
    }

    /// What quick-creating one involves.
    var setupNote: String {
        switch self {
        case .windows: "Unattended, 15–30 min"
        case .linux: "Ubuntu \(LinuxSetup.version) with GNOME, ~6 min"
        case .macos: "Latest macOS, 18 GB download"
        }
    }
}
