import Foundation

/// Talks to the OS inside a VM over SSH, with the key VisorVM put there at install.
public enum Guest {
    /// Makes VisorVM's SSH key the first time it's needed and returns its public half.
    @discardableResult
    public static func ensureKey() throws -> String {
        let key = Paths.sshKey
        if !FileManager.default.fileExists(atPath: key.path) {
            try Paths.ensure(Paths.home)
            try Shell.check("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "visorvm", "-f", key.path])
        }
        return try String(contentsOf: key.appendingPathExtension("pub"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func sshOptions(_ machine: Machine, connectTimeout: Int = 10) -> [String] {
        [
            "-i", Paths.sshKey.path,
            "-o", "IdentitiesOnly=yes",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=\(connectTimeout)",
        ]
    }

    static func destination(_ machine: Machine) -> String { "\(machine.config.username)@127.0.0.1" }

    /// Arguments for `ssh` that open a shell in the VM.
    public static func sshArguments(_ machine: Machine) -> [String] {
        sshOptions(machine) + ["-p", "\(machine.config.sshPort)", destination(machine)]
    }

    /// Runs a command in the VM. On Windows the command is PowerShell.
    public static func exec(_ machine: Machine, _ command: String, connectTimeout: Int = 10, timeout: TimeInterval? = nil) throws -> Shell.Result {
        var remote = command
        if machine.config.os == .windows {
            // An encoded command survives quoting through ssh and Windows' command line.
            // PowerShell sends errors and progress over a redirected stderr as CLIXML,
            // so write errors as plain text and turn progress off.
            let script = """
            $ProgressPreference = 'SilentlyContinue'
            $visorvmFailed = $false
            & {
            \(command)
            } 2>&1 | ForEach-Object {
              if ($_ -is [System.Management.Automation.ErrorRecord]) {
                $script:visorvmFailed = $true
                [Console]::Error.WriteLine(($_ | Out-String).TrimEnd())
              } else { $_ }
            } | Out-String -Stream -Width 250
            if ($LASTEXITCODE) { exit $LASTEXITCODE }
            if ($visorvmFailed) { exit 1 }
            """
            let encoded = Data(script.utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }).base64EncodedString()
            // sshd's shell is PowerShell too; without `exit $LASTEXITCODE` it reports any failure as 1.
            remote = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \(encoded); exit $LASTEXITCODE"
        }
        let args = sshOptions(machine, connectTimeout: connectTimeout) + ["-p", "\(machine.config.sshPort)", destination(machine), remote]
        return try Shell.run("/usr/bin/ssh", args, timeout: timeout)
    }

    /// Starts a program on the signed-in user's desktop and returns its process ID.
    ///
    /// Commands over SSH run in Windows' session 0, which has no screen, so a GUI app
    /// started that way never shows. A scheduled task with an interactive logon runs
    /// in the user's session instead.
    public static func launch(_ machine: Machine, path: String, arguments: [String] = [], workingDirectory: String? = nil) throws -> Int {
        switch machine.config.os {
        case .windows: break
        case .linux: return try launchLinux(machine, path: path, arguments: arguments, workingDirectory: workingDirectory)
        case .macos: throw VisorVMError("Launching on the desktop works with Windows and Linux VMs; use run_command elsewhere.")
        }
        let id = UUID().uuidString.prefix(8)
        let directory = workingDirectory ?? (path as NSString).deletingLastPathComponent
        var start = "Start-Process -PassThru -FilePath \(powershellQuote(path))"
        // Windows PowerShell joins -ArgumentList items with spaces and no quoting, so pass one
        // command line that's already quoted the way programs split it.
        if !arguments.isEmpty { start += " -ArgumentList \(powershellQuote(arguments.map(windowsQuote).joined(separator: " ")))" }
        if !directory.isEmpty { start += " -WorkingDirectory \(powershellQuote(directory))" }
        let pidFile = "C:\\VisorVM\\launch-\(id).pid"
        let inner = "(\(start)).Id | Set-Content -Encoding ascii \(powershellQuote(pidFile))"
        let encoded = Data(inner.utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }).base64EncodedString()
        let script = """
        $ErrorActionPreference = 'Stop'
        New-Item -ItemType Directory -Force C:\\VisorVM | Out-Null
        $task = 'VisorVM-launch-\(id)'
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -WindowStyle Hidden -EncodedCommand \(encoded)'
        $principal = New-ScheduledTaskPrincipal -UserId '\(machine.config.username)' -LogonType Interactive -RunLevel Highest
        Register-ScheduledTask -TaskName $task -Action $action -Principal $principal -Force | Out-Null
        Start-ScheduledTask -TaskName $task
        for ($i = 0; $i -lt 100 -and -not (Test-Path \(powershellQuote(pidFile))); $i++) { Start-Sleep -Milliseconds 100 }
        Unregister-ScheduledTask -TaskName $task -Confirm:$false
        if (-not (Test-Path \(powershellQuote(pidFile)))) { throw 'The program did not start. Is the user signed in?' }
        Get-Content \(powershellQuote(pidFile)); Remove-Item \(powershellQuote(pidFile))
        """
        let result = try exec(machine, script, timeout: 60)
        guard result.status == 0, let pid = Int(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw VisorVMError("Couldn't launch \(path): \(result.stderr.isEmpty ? result.stdout : result.stderr)")
        }
        return pid
    }

    /// SSH and the desktop run as the same user on Linux, so a program only needs the
    /// session's display variables. setsid detaches it from the SSH session.
    static func launchLinux(_ machine: Machine, path: String, arguments: [String], workingDirectory: String?) throws -> Int {
        let directory = workingDirectory ?? (path.hasPrefix("/") ? (path as NSString).deletingLastPathComponent : "~")
        let command = ([path] + arguments).map(shellQuote).joined(separator: " ")
        let script = """
        cd \(directory == "~" ? "~" : shellQuote(directory)) || exit 1
        export XDG_RUNTIME_DIR=/run/user/$(id -u) WAYLAND_DISPLAY=wayland-0 DISPLAY=:0
        export XAUTHORITY="$(ls "$XDG_RUNTIME_DIR"/.mutter-Xwaylandauth.* 2>/dev/null | head -n 1)"
        setsid \(command) >/tmp/visorvm-launch-$$.log 2>&1 </dev/null &
        echo $!
        """
        let result = try exec(machine, script, timeout: 30)
        guard result.status == 0, let pid = Int(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw VisorVMError("Couldn't launch \(path): \(result.stderr.isEmpty ? result.stdout : result.stderr)")
        }
        return pid
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quotes one argument for a Windows command line (the rules CommandLineToArgvW reverses).
    static func windowsQuote(_ argument: String) -> String {
        guard argument.isEmpty || argument.contains(where: { $0 == " " || $0 == "\t" || $0 == "\"" }) else { return argument }
        var quoted = "\""
        var backslashes = 0
        for character in argument {
            if character == "\\" {
                backslashes += 1
                continue
            }
            // Backslashes double only before a quote, which is then escaped itself.
            quoted += String(repeating: "\\", count: character == "\"" ? backslashes * 2 + 1 : backslashes)
            backslashes = 0
            quoted.append(character)
        }
        return quoted + String(repeating: "\\", count: backslashes * 2) + "\""
    }

    static func powershellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// Copies files into (`toGuest`) or out of the VM.
    public static func copy(_ machine: Machine, from source: String, to destination: String, toGuest: Bool) throws {
        let remote = { (path: String) in "\(self.destination(machine)):\(scpPath(path, os: machine.config.os))" }
        let args = sshOptions(machine) + ["-r", "-P", "\(machine.config.sshPort)"]
            + (toGuest ? [source, remote(destination)] : [remote(source), destination])
        try Shell.check("/usr/bin/scp", args)
    }

    /// scp to Windows wants forward slashes and a leading slash before the drive letter.
    static func scpPath(_ path: String, os: GuestOS) -> String {
        guard os == .windows else { return path }
        var converted = path.replacingOccurrences(of: "\\", with: "/")
        if converted.range(of: #"^[A-Za-z]:"#, options: .regularExpression) != nil { converted = "/" + converted }
        return converted
    }

    /// Whether the guest answers over SSH yet.
    public static func isReachable(_ machine: Machine) -> Bool {
        let probe = machine.config.os == .windows ? "exit 0" : "true"
        return (try? exec(machine, probe, connectTimeout: 5).status) == 0
    }

    /// Waits until the guest answers over SSH. Calls `progress` every poll.
    public static func waitUntilReachable(_ machine: Machine, timeout: TimeInterval, progress: (TimeInterval) -> Void = { _ in }) -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if !machine.isRunning { return false }
            if isReachable(machine) { return true }
            progress(Date().timeIntervalSince(start))
            sleep(10)
        }
        return false
    }
}
