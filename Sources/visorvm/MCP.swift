import ArgumentParser
import VisorVMKit

struct MCP: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Serve VisorVM's tools to coding agents over MCP (stdio).",
        discussion: """
        Claude Code:  claude mcp add visorvm -- visorvm mcp
        Codex:        codex mcp add visorvm -- visorvm mcp
        """
    )

    func run() throws {
        MCPServer().run()
    }
}
