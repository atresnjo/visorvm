import Foundation

/// Where VisorVM keeps its VMs, downloads and keys. `VISORVM_HOME` moves it all.
public enum Paths {
    public static var home: URL {
        if let custom = ProcessInfo.processInfo.environment["VISORVM_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".visorvm", directoryHint: .isDirectory)
    }

    public static var machines: URL { home.appending(path: "vms", directoryHint: .isDirectory) }
    public static var cache: URL { home.appending(path: "cache", directoryHint: .isDirectory) }

    /// The key VisorVM signs in to guests with. Its public half goes into each guest at install.
    public static var sshKey: URL { home.appending(path: "id_ed25519") }

    /// A bundled resource: in VisorVM.app's Resources, or in SwiftPM's resource
    /// bundle next to a development build. (Bundle.module traps inside an app.)
    public static func resource(_ name: String) throws -> URL {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL { candidates.append(resources.appending(path: name)) }
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() {
            candidates.append(executable.appending(path: "VisorVM_VisorVMKit.bundle/\(name)"))
            candidates.append(executable.appending(path: "VisorVM_VisorVMKit.bundle/Contents/Resources/\(name)"))
        }
        guard let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw VisorVMError("\(name) is missing from VisorVM's resources")
        }
        return found
    }

    public static func ensure(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}
