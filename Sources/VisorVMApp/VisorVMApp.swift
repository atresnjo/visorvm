import AppKit
import VisorVMKit
import SwiftUI

@main
struct VisorVMApp: App {
    @State private var model = AppModel()
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        // One window: VMs are tabs inside it.
        Window("VisorVM", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 600)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New VM…") { model.palette = .create }
                    .keyboardShortcut("n")
                Button("Go to VM…") { model.palette = .go }
                    .keyboardShortcut("k")
                Divider()
                Button("Copy Claude Code MCP Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.mcpCommand, forType: .string)
                }
            }
            CommandMenu("Tab") {
                Button("Close Tab") { if let name = model.selection { model.closeTab(name) } }
                    .keyboardShortcut("w", modifiers: [.command, .shift])
                    .disabled(model.selection == nil)
                Divider()
                ForEach(Array(model.tabs.prefix(9).enumerated()), id: \.element) { index, name in
                    Button(name) { model.showTab(at: index) }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Run as a regular app even when launched as a bare executable during development.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// QEMU VMs run in their own processes and outlive the app, so quitting asks whether to shut them down.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let running = MachineStore.all().filter { $0.config.engine == .qemu && $0.isRunning }
        guard !running.isEmpty else { return .terminateNow }

        let names = ListFormatter.localizedString(byJoining: running.map(\.name))
        let alert = NSAlert()
        alert.messageText = running.count == 1 ? "Shut down \(names)?" : "Shut down the running VMs?"
        alert.informativeText = "\(names) \(running.count == 1 ? "keeps" : "keep") running after VisorVM quits, "
            + "where agents can still use \(running.count == 1 ? "it" : "them"), unless you shut \(running.count == 1 ? "it" : "them") down."
        alert.addButton(withTitle: "Shut Down")
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            // Ask each guest to shut down; it finishes on its own after the app is gone.
            for machine in running { try? QEMUEngine.stop(machine) }
            return .terminateNow
        case .alertSecondButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}
