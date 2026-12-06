import ArgumentParser
import Foundation
import VisorVMKit

struct Screenshot: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Save a VM's screen as a PNG.")
    @Argument(help: "VM name.") var name: String
    @Option(name: .shortAndLong, help: "Output file.") var output = "screenshot.png"

    func run() throws {
        let m = try machine(name)
        try requireRunning(m)
        try Control.screenshot(m).write(to: URL(fileURLWithPath: output))
        print(output)
    }
}

struct Key: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Press a key combination in a VM.",
        discussion: "visorvm key Win11 ctrl-alt-delete    visorvm key Win11 win-r    visorvm key Win11 ret"
    )
    @Argument(help: "VM name.") var name: String
    @Argument(help: "Keys joined by dashes.") var combo: String

    func run() throws {
        let m = try machine(name)
        try requireRunning(m)
        try Control.press(m, combo: combo)
    }
}

struct TypeText: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "type", abstract: "Type text into a VM.")
    @Argument(help: "VM name.") var name: String
    @Argument(help: "Text.") var text: String

    func run() throws {
        let m = try machine(name)
        try requireRunning(m)
        try Control.type(m, text: text)
    }
}

struct Click: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Click at a point on a VM's screen, in screenshot pixels.")
    @Argument(help: "VM name.") var name: String
    @Argument var x: Int
    @Argument var y: Int
    @Option(help: "left, right or middle.") var button = "left"
    @Flag(help: "Double-click.") var double = false

    func run() throws {
        let m = try machine(name)
        try requireRunning(m)
        guard let size = Control.screenSize(try Control.screenshot(m)) else { throw VisorVMError("Couldn't read the screen size.") }
        try Control.click(m, x: x, y: y, button: button, double: double, screen: size)
    }
}
