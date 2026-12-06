import Foundation

/// A Model Context Protocol server on stdin/stdout, so coding agents can see
/// and drive VMs: `claude mcp add visorvm -- visorvm mcp`.
/// https://modelcontextprotocol.io/specification
public final class MCPServer {
    struct Tool {
        var name: String
        var description: String
        var properties: [String: [String: Any]]
        var required: [String]
        /// Tells clients the tool only looks, so they can skip asking the user.
        var readOnly = false
        var call: ([String: Any]) throws -> [[String: Any]]
    }

    private var tools: [Tool] = []

    public init() {
        tools = makeTools()
    }

    public func run() {
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            guard let id = message["id"] else { continue } // notifications need no reply
            let method = message["method"] as? String ?? ""
            let params = message["params"] as? [String: Any] ?? [:]
            do {
                respond(id: id, result: try handle(method, params))
            } catch {
                respond(id: id, error: error.localizedDescription)
            }
        }
    }

    private func handle(_ method: String, _ params: [String: Any]) throws -> Any {
        switch method {
        case "initialize":
            return [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "visorvm", "version": VisorVMVersion.current],
                "instructions": """
                VisorVM runs VMs on this Mac. Windows VMs run commands with PowerShell. \
                Take a screenshot before clicking: click coordinates are screenshot pixels. \
                Take a snapshot before risky changes so you can revert.
                """,
            ]
        case "ping":
            return [:] as [String: Any]
        case "tools/list":
            return ["tools": tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "inputSchema": ["type": "object", "properties": tool.properties, "required": tool.required],
                    "annotations": ["readOnlyHint": tool.readOnly],
                ] as [String: Any]
            }]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            guard let tool = tools.first(where: { $0.name == name }) else { throw VisorVMError("Unknown tool \(name)") }
            do {
                return ["content": try tool.call(arguments)]
            } catch {
                return ["content": [text(error.localizedDescription)], "isError": true]
            }
        default:
            throw VisorVMError("Unknown method \(method)")
        }
    }

    private func respond(id: Any, result: Any) {
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func respond(id: Any, error: String) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": -32603, "message": error]])
    }

    private func write(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(UInt8(ascii: "\n"))
        FileHandle.standardOutput.write(data)
    }

    // MARK: Tools

    private func text(_ string: String) -> [String: Any] { ["type": "text", "text": string] }

    /// Finds a VM the user lets agents control.
    private func machine(_ arguments: [String: Any], running: Bool = true) throws -> Machine {
        guard let name = arguments["vm"] as? String else { throw VisorVMError("Pass the VM's name as `vm`.") }
        let machine = try MachineStore.find(name)
        guard machine.config.agentControl else {
            throw VisorVMError("Agent control is off for \(machine.name). The user can allow it with `visorvm set \(machine.name) --agent-control true`.")
        }
        guard machine.config.engine == .qemu else {
            throw VisorVMError("\(machine.name) runs inside VisorVM.app, where agents can't reach it. Agents drive Windows VMs and Linux VMs made by `visorvm create linux`.")
        }
        if running, !machine.isRunning { throw VisorVMError("\(machine.name) isn't running. Start it with start_vm.") }
        return machine
    }

    private func makeTools() -> [Tool] {
        let vm: [String: Any] = ["type": "string", "description": "The VM's name, from list_vms."]
        return [
            Tool(name: "list_vms", description: "List the VMs on this Mac and whether they're running.", properties: [:], required: [], readOnly: true) { _ in
                let rows = MachineStore.all().map {
                    "\($0.name): \($0.config.os.displayName), \($0.isRunning ? "running" : "stopped")\($0.config.installed ? "" : ", installing")\($0.config.agentControl ? "" : ", agent control off")\($0.config.engine == .qemu ? "" : ", app only")"
                }
                return [self.text(rows.isEmpty ? "No VMs." : rows.joined(separator: "\n"))]
            },
            Tool(name: "start_vm", description: "Start a VM and wait until it accepts commands.", properties: ["vm": vm], required: ["vm"]) { args in
                let m = try self.machine(args, running: false)
                if !m.isRunning { try QEMUEngine.start(m) }
                let ready = Guest.waitUntilReachable(m, timeout: 300)
                return [self.text(ready ? "\(m.name) is running and accepts commands." : "\(m.name) started but doesn't answer over SSH yet.")]
            },
            Tool(name: "stop_vm", description: "Shut a VM down.", properties: [
                "vm": vm, "force": ["type": "boolean", "description": "Turn it off at once."],
            ], required: ["vm"]) { args in
                let m = try self.machine(args)
                try QEMUEngine.stop(m, force: args["force"] as? Bool ?? false)
                return [self.text(QEMUEngine.waitForExit(m, timeout: 120) ? "Stopped." : "Still shutting down.")]
            },
            Tool(name: "run_command", description: """
            Run a command in a VM and return its output. Windows runs it with PowerShell as the VM's administrator, \
            in a session with no screen: start GUI apps with launch_app instead. Linux runs it with bash as the VM's user, \
            who has passwordless sudo.
            """, properties: [
                "vm": vm, "command": ["type": "string"],
                "timeout_seconds": ["type": "integer", "description": "Stop the command after this long. Default 300."],
            ], required: ["vm", "command"]) { args in
                let m = try self.machine(args)
                let timeout = TimeInterval(args["timeout_seconds"] as? Int ?? 300)
                let result = try Guest.exec(m, args["command"] as? String ?? "", timeout: timeout)
                var output = "exit code \(result.status)"
                if !result.stdout.isEmpty { output += "\n--- stdout\n\(result.stdout)" }
                if !result.stderr.isEmpty { output += "\n--- stderr\n\(result.stderr)" }
                return [self.text(output)]
            },
            Tool(name: "launch_app", description: """
            Start a program on the VM's desktop, where the user and screenshots can see it. Returns its process ID; \
            stop it with run_command `Stop-Process -Id <pid>` on Windows or `kill <pid>` on Linux.
            """, properties: [
                "vm": vm,
                "path": ["type": "string", "description": "The program, such as C:/Users/visorvm/Desktop/app/App.exe on Windows, or /home/visorvm/app/App or firefox on Linux."],
                "arguments": ["type": "array", "items": ["type": "string"]],
                "working_directory": ["type": "string", "description": "Defaults to the program's folder."],
            ], required: ["vm", "path"]) { args in
                let m = try self.machine(args)
                let pid = try Guest.launch(m, path: args["path"] as? String ?? "", arguments: args["arguments"] as? [String] ?? [],
                                           workingDirectory: args["working_directory"] as? String)
                return [self.text("Started process \(pid). Take a screenshot to see it.")]
            },
            Tool(name: "copy_to_vm", description: "Copy a file or folder from the Mac into a VM. Windows paths look like C:/Users/visorvm/Desktop.", properties: [
                "vm": vm, "source": ["type": "string", "description": "Path on the Mac."], "destination": ["type": "string", "description": "Path in the VM."],
            ], required: ["vm", "source", "destination"]) { args in
                let m = try self.machine(args)
                try Guest.copy(m, from: args["source"] as? String ?? "", to: args["destination"] as? String ?? "", toGuest: true)
                return [self.text("Copied.")]
            },
            Tool(name: "copy_from_vm", description: "Copy a file or folder from a VM to the Mac.", properties: [
                "vm": vm, "source": ["type": "string", "description": "Path in the VM."], "destination": ["type": "string", "description": "Path on the Mac."],
            ], required: ["vm", "source", "destination"]) { args in
                let m = try self.machine(args)
                try Guest.copy(m, from: args["source"] as? String ?? "", to: args["destination"] as? String ?? "", toGuest: false)
                return [self.text("Copied.")]
            },
            Tool(name: "screenshot", description: "See a VM's screen.", properties: ["vm": vm], required: ["vm"], readOnly: true) { args in
                let m = try self.machine(args)
                let png = try Control.screenshot(m)
                let size = Control.screenSize(png).map { "\($0.width)x\($0.height)" } ?? "unknown size"
                return [
                    ["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"],
                    self.text("Screen is \(size). Click coordinates use these pixels."),
                ]
            },
            Tool(name: "click", description: "Click at a point on a VM's screen, in screenshot pixels.", properties: [
                "vm": vm, "x": ["type": "integer"], "y": ["type": "integer"],
                "button": ["type": "string", "enum": ["left", "right", "middle"]],
                "double": ["type": "boolean"],
            ], required: ["vm", "x", "y"]) { args in
                let m = try self.machine(args)
                guard let size = Control.screenSize(try Control.screenshot(m)) else { throw VisorVMError("Couldn't read the screen size.") }
                try Control.click(m, x: args["x"] as? Int ?? 0, y: args["y"] as? Int ?? 0,
                                  button: args["button"] as? String ?? "left", double: args["double"] as? Bool ?? false, screen: size)
                return [self.text("Clicked.")]
            },
            Tool(name: "scroll", description: "Scroll the mouse wheel where the pointer is. Positive scrolls down.", properties: [
                "vm": vm, "amount": ["type": "integer"],
            ], required: ["vm", "amount"]) { args in
                try Control.scroll(try self.machine(args), amount: args["amount"] as? Int ?? 3)
                return [self.text("Scrolled.")]
            },
            Tool(name: "type_text", description: "Type text into a VM with its keyboard.", properties: [
                "vm": vm, "text": ["type": "string"],
            ], required: ["vm", "text"]) { args in
                try Control.type(try self.machine(args), text: args["text"] as? String ?? "")
                return [self.text("Typed.")]
            },
            Tool(name: "press_keys", description: "Press a key combination, joined by dashes: ret, esc, tab, ctrl-c, alt-f4, meta_l-r, ctrl-alt-delete.", properties: [
                "vm": vm, "keys": ["type": "string"],
            ], required: ["vm", "keys"]) { args in
                try Control.press(try self.machine(args), combo: args["keys"] as? String ?? "")
                return [self.text("Pressed.")]
            },
            Tool(name: "snapshot", description: "List, take, revert to or delete a VM's snapshots. A running VM's snapshot includes its memory.", properties: [
                "vm": vm,
                "action": ["type": "string", "enum": ["list", "take", "revert", "delete"]],
                "snapshot": ["type": "string", "description": "Snapshot name: letters, digits, dots, dashes, underscores."],
            ], required: ["vm", "action"]) { args in
                let m = try self.machine(args, running: false)
                let name = args["snapshot"] as? String ?? ""
                switch args["action"] as? String {
                case "take": try Snapshots.create(m, name: name)
                case "revert": try Snapshots.revert(m, name: name)
                case "delete": try Snapshots.delete(m, name: name)
                default:
                    let list = try Snapshots.list(m).map { "\($0.name) (\($0.date))" }
                    return [self.text(list.isEmpty ? "No snapshots." : list.joined(separator: "\n"))]
                }
                return [self.text("Done.")]
            },
        ]
    }
}
