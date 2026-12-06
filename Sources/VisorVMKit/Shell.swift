import Foundation

public struct ShellError: LocalizedError, Sendable {
    public var command: String
    public var status: Int32
    public var output: String

    public var errorDescription: String? {
        "\(command) exited with \(status): \(output.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}

public struct VisorVMError: LocalizedError, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum Shell {
    public struct Result: Sendable {
        public var status: Int32
        public var stdout: String
        public var stderr: String
    }

    /// Runs a program to completion and returns its exit status and output.
    /// With a `timeout`, the program is terminated when it runs longer and the result says so.
    @discardableResult
    public static func run(_ executable: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval? = nil) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let stdin = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        try process.run()
        if let input {
            try stdin.fileHandleForWriting.write(contentsOf: input)
            try stdin.fileHandleForWriting.close()
        }
        // Read both pipes while the process runs so a full pipe can't block it.
        let group = DispatchGroup()
        nonisolated(unsafe) var stdoutData = Data(), stderrData = Data()
        DispatchQueue.global().async(group: group) { stdoutData = out.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: group) { stderrData = err.fileHandleForReading.readDataToEndOfFile() }
        nonisolated(unsafe) var timedOut = false
        if let timeout {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning {
                    timedOut = true
                    process.terminate()
                }
            }
        }
        process.waitUntilExit()
        group.wait()
        var stderr = String(decoding: stderrData, as: UTF8.self)
        if timedOut { stderr += "\n(stopped after \(Int(timeout ?? 0)) seconds)" }
        return Result(
            status: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: stderr
        )
    }

    /// Like `run`, but throws when the program fails.
    @discardableResult
    public static func check(_ executable: String, _ arguments: [String], input: Data? = nil) throws -> String {
        let result = try run(executable, arguments, input: input)
        guard result.status == 0 else {
            let name = URL(fileURLWithPath: executable).lastPathComponent
            throw ShellError(command: name, status: result.status, output: result.stderr.isEmpty ? result.stdout : result.stderr)
        }
        return result.stdout
    }

    /// Finds a program in Homebrew's prefix, the app bundle's helpers, or PATH.
    public static func which(_ name: String) -> String? {
        var candidates: [String] = []
        if let helpers = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(helpers.appending(path: name).path)
        }
        candidates += ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)"]
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        candidates += path.split(separator: ":").map { "\($0)/\(name)" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func require(_ name: String, hint: String) throws -> String {
        guard let path = which(name) else { throw VisorVMError("\(name) isn't installed. \(hint)") }
        return path
    }

    public static func isRunning(pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }
}
