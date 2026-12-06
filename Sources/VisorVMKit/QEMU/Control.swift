import Foundation

/// The screen, keyboard and mouse of a running QEMU VM, for agents and the CLI.
public enum Control {
    /// Saves the screen as a PNG and returns its bytes.
    public static func screenshot(_ machine: Machine) throws -> Data {
        let qmp = try QMP(socket: machine.qmpSocket.path)
        let file = machine.runDirectory.appending(path: "screen-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        // The Windows installer only has the boot framebuffer; everything else draws on the virtio GPU.
        let device = machine.showsGPU ? QEMUEngine.gpuDisplay : QEMUEngine.bootDisplay
        try qmp.execute("screendump", ["filename": file.path, "format": "png", "device": device])
        return try Data(contentsOf: file)
    }

    /// The guest screen's size in pixels, read from a screenshot's PNG header.
    public static func screenSize(_ png: Data) -> (width: Int, height: Int)? {
        guard png.count > 24 else { return nil }
        let bytes = [UInt8](png[16..<24])
        let width = Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
        let height = Int(bytes[4]) << 24 | Int(bytes[5]) << 16 | Int(bytes[6]) << 8 | Int(bytes[7])
        return (width, height)
    }

    /// Presses a key combination such as "ctrl-alt-delete", "meta_l-r" or "ret".
    /// Names are QEMU key codes: https://www.qemu.org/docs/master/interop/qemu-qmp-ref.html#enum-QKeyCode
    public static func press(_ machine: Machine, combo: String) throws {
        let keys = combo.split(separator: "-").map { alias(String($0).lowercased()) }
        let qmp = try QMP(socket: machine.qmpSocket.path)
        try qmp.execute("send-key", ["keys": keys.map { ["type": "qcode", "data": $0] }])
    }

    /// Types text as US-layout key presses.
    public static func type(_ machine: Machine, text: String) throws {
        let qmp = try QMP(socket: machine.qmpSocket.path)
        for character in text {
            guard let keys = keys(for: character) else { continue }
            try qmp.execute("send-key", ["keys": keys.map { ["type": "qcode", "data": $0] }, "hold-time": 20])
            // QEMU's USB keyboard reports one key event per 8 ms poll and drops events past
            // 16 queued, which loses key releases and leaves keys repeating. Let it drain.
            usleep(UInt32(20_000 + keys.count * 2 * 12_000))
        }
    }

    /// Moves the pointer to (x, y) in screen pixels and clicks.
    public static func click(_ machine: Machine, x: Int, y: Int, button: String = "left", double: Bool = false, screen: (width: Int, height: Int)) throws {
        let qmp = try QMP(socket: machine.qmpSocket.path)
        // The USB tablet takes absolute positions from 0 to 32767.
        let absX = max(0, min(32767, x * 32767 / max(1, screen.width - 1)))
        let absY = max(0, min(32767, y * 32767 / max(1, screen.height - 1)))
        try qmp.execute("input-send-event", ["events": [
            ["type": "abs", "data": ["axis": "x", "value": absX]],
            ["type": "abs", "data": ["axis": "y", "value": absY]],
        ]])
        // GNOME drops a press that arrives in the same frame as the move to it.
        usleep(50_000)
        for _ in 0..<(double ? 2 : 1) {
            for down in [true, false] {
                try qmp.execute("input-send-event", ["events": [["type": "btn", "data": ["button": button, "down": down]]]])
                usleep(40_000)
            }
        }
    }

    /// Scrolls the wheel at the pointer: positive scrolls down.
    public static func scroll(_ machine: Machine, amount: Int) throws {
        let qmp = try QMP(socket: machine.qmpSocket.path)
        let button = amount > 0 ? "wheel-down" : "wheel-up"
        for _ in 0..<abs(amount) {
            for down in [true, false] {
                try qmp.execute("input-send-event", ["events": [["type": "btn", "data": ["button": button, "down": down]]]])
            }
        }
    }

    static func alias(_ key: String) -> String {
        switch key {
        case "enter", "return": "ret"
        case "win", "windows", "cmd", "super", "meta": "meta_l"
        case "escape": "esc"
        case "del": "delete"
        case "space": "spc"
        case "control": "ctrl"
        case "pageup": "pgup"
        case "pagedown": "pgdn"
        default: key
        }
    }

    static func keys(for character: Character) -> [String]? {
        let shifted: [Character: String] = [
            "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
            "_": "minus", "+": "equal", "{": "bracket_left", "}": "bracket_right", "|": "backslash",
            ":": "semicolon", "\"": "apostrophe", "<": "comma", ">": "dot", "?": "slash", "~": "grave_accent",
        ]
        let plain: [Character: String] = [
            " ": "spc", "\n": "ret", "\t": "tab", "-": "minus", "=": "equal", "[": "bracket_left",
            "]": "bracket_right", "\\": "backslash", ";": "semicolon", "'": "apostrophe", ",": "comma",
            ".": "dot", "/": "slash", "`": "grave_accent",
        ]
        if let key = plain[character] { return [key] }
        if let key = shifted[character] { return ["shift", key] }
        guard character.isASCII, let scalar = character.unicodeScalars.first else { return nil }
        if character.isLetter {
            return character.isUppercase ? ["shift", String(character).lowercased()] : [String(character)]
        }
        if character.isNumber { return [String(scalar)] }
        return nil
    }
}
