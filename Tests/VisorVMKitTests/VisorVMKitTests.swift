import Foundation
@testable import VisorVMKit
import Testing

@Suite struct UnattendTests {
    let unattend = Unattend(computerName: "WIN11", username: "visorvm", password: "p<&>\"", authorizedKey: "ssh-ed25519 AAAA visorvm", timeZone: "W. Europe Standard Time")

    @Test func answerFileIsWellFormedXML() throws {
        let document = try XMLDocument(xmlString: unattend.answerFile)
        let passes = try document.nodes(forXPath: "//*[local-name()='settings']/@pass").compactMap(\.stringValue)
        #expect(passes == ["windowsPE", "specialize", "oobeSystem"])
    }

    @Test func passwordIsEscaped() throws {
        let document = try XMLDocument(xmlString: unattend.answerFile)
        let values = try document.nodes(forXPath: "//*[local-name()='LocalAccount']//*[local-name()='Value']").compactMap(\.stringValue)
        #expect(!values.isEmpty)
        #expect(values.allSatisfy { $0 == "p<&>\"" })
    }

    @Test func everyComponentTargetsArm64() throws {
        let document = try XMLDocument(xmlString: unattend.answerFile)
        let architectures = try document.nodes(forXPath: "//*[local-name()='component']/@processorArchitecture").compactMap(\.stringValue)
        #expect(!architectures.isEmpty)
        #expect(architectures.allSatisfy { $0 == "arm64" })
    }

    @Test func setupScriptInstallsSSHAndMarksReady() {
        #expect(unattend.setupScript.contains("OpenSSH.Server"))
        #expect(unattend.setupScript.contains("administrators_authorized_keys"))
        #expect(unattend.setupScript.contains(#"C:\VisorVM\ready"#))
    }
}

@Suite struct SnapshotParsingTests {
    @Test func parsesRunningVMTable() {
        let output = """
        List of snapshots present on all disks:
        ID      TAG               VM_SIZE                DATE        VM_CLOCK     ICOUNT
        --      a1               72.4 MiB 2026-11-06 06:32:05  0000:00:03.022         --
        """
        let snapshots = Snapshots.parse(output)
        #expect(snapshots.map(\.name) == ["a1"])
        #expect(snapshots.first?.vmStateSize == "72.4 MiB")
        #expect(snapshots.first?.date == "2026-11-06 06:32:05")
    }

    @Test func parsesMonitorCRLFLines() {
        let output = "List of snapshots present on all disks:\r\nID      TAG               VM_SIZE                DATE        VM_CLOCK     ICOUNT\r\n--      clean            7.98 GiB 2026-11-06 06:52:15  0000:11:00.119         --\r\n"
        #expect(Snapshots.parse(output).map(\.name) == ["clean"])
    }

    @Test func parsesQemuImgTable() {
        let output = """
        Snapshot list:
        ID        TAG               VM_SIZE                DATE        VM_CLOCK     ICOUNT
        1         clean                 0 B 2026-11-06 06:31:51  0000:00:00.000          0
        2         before-install        0 B 2026-11-06 07:00:00  0000:00:00.000          0
        """
        #expect(Snapshots.parse(output).map(\.name) == ["clean", "before-install"])
    }

    @Test func rejectsNamesTheMonitorWouldSplit() {
        #expect(throws: VisorVMError.self) { try Snapshots.validate("two words") }
        #expect(throws: VisorVMError.self) { try Snapshots.validate("a;quit") }
        #expect(throws: Never.self) { try Snapshots.validate("before-update.1") }
    }
}

@Suite struct GuestTests {
    @Test func quotesWindowsArguments() {
        #expect(Guest.windowsQuote("plain") == "plain")
        #expect(Guest.windowsQuote("two words") == #""two words""#)
        #expect(Guest.windowsQuote("") == #""""#)
        #expect(Guest.windowsQuote(#"say "hi""#) == #""say \"hi\"""#)
        #expect(Guest.windowsQuote(#"C:\dir with space\"#) == #""C:\dir with space\\""#)
    }

    @Test func windowsPathsWorkWithSCP() {
        #expect(Guest.scpPath(#"C:\Users\visorvm\Desktop"#, os: .windows) == "/C:/Users/visorvm/Desktop")
        #expect(Guest.scpPath("C:/x", os: .windows) == "/C:/x")
        #expect(Guest.scpPath("relative/file", os: .windows) == "relative/file")
        #expect(Guest.scpPath("/home/me", os: .linux) == "/home/me")
    }
}

@Suite struct QEMUTests {
    @Test func macIsStableAndLocallyAdministered() {
        let mac = QEMUEngine.mac(for: "Win11")
        #expect(mac == QEMUEngine.mac(for: "Win11"))
        #expect(mac != QEMUEngine.mac(for: "Win12"))
        #expect(mac.hasPrefix("52:54:00:"))
    }

    @Test func forwardsSSHAndExtraPortsOnLocalhostOnly() {
        var config = MachineConfig(name: "Win11", os: .windows, engine: .qemu, sshPort: 2222)
        config.portForwards = [PortForward(hostPort: 8080, guestPort: 80)]
        #expect(QEMUEngine.hostForwards(config) == ["hostfwd=tcp:127.0.0.1:2222-:22", "hostfwd=tcp:127.0.0.1:8080-:80"])
    }

    @Test func lanForwardsListenOnEveryInterface() {
        var config = MachineConfig(name: "Ubuntu", os: .linux, engine: .qemu, sshPort: 2223)
        config.portForwards = [PortForward(hostPort: 7101, guestPort: 7101, lan: true), PortForward(hostPort: 7101, guestPort: 7101, proto: "udp", lan: true)]
        #expect(QEMUEngine.hostForwards(config) == ["hostfwd=tcp:127.0.0.1:2223-:22", "hostfwd=tcp:0.0.0.0:7101-:7101", "hostfwd=udp:0.0.0.0:7101-:7101"])
    }

    @Test func forwardsSavedBeforeLANStayLocal() throws {
        let forward = try JSONDecoder().decode(PortForward.self, from: Data(#"{"hostPort":8080,"guestPort":80,"proto":"tcp"}"#.utf8))
        #expect(forward == PortForward(hostPort: 8080, guestPort: 80))
    }
}

@Suite struct ControlTests {
    @Test func typesShiftedCharacters() {
        #expect(Control.keys(for: "a") == ["a"])
        #expect(Control.keys(for: "A") == ["shift", "a"])
        #expect(Control.keys(for: "!") == ["shift", "1"])
        #expect(Control.keys(for: " ") == ["spc"])
        #expect(Control.keys(for: "é") == nil)
    }

    @Test func readsPNGSize() {
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52])
        png.append(contentsOf: [0, 0, 0x04, 0x00, 0, 0, 0x03, 0x00, 8, 2, 0, 0, 0])
        #expect(Control.screenSize(png)! == (width: 1024, height: 768))
    }

    @Test func scancodesCoverLettersArrowsAndCommand() {
        #expect(Scancodes.xt(forMacKeyCode: 0x00) == 0x1E) // A
        #expect(Scancodes.xt(forMacKeyCode: 0x7B) == 0xCB) // left arrow, extended
        #expect(Scancodes.xt(forMacKeyCode: 0x37) == 0xDB) // command → left Windows key
    }
}

@Suite struct WindowsTimeZoneTests {
    @Test func mapsIANANamesWithICU() {
        #expect(WindowsTimeZone.windowsID(for: "Europe/Berlin") == "W. Europe Standard Time")
        #expect(WindowsTimeZone.windowsID(for: "America/New_York") == "Eastern Standard Time")
    }
}

@Suite struct CloudInitTests {
    let seed = CloudInit(hostname: "ubuntu", username: "visorvm", password: #"p"a: ss"#, authorizedKey: "ssh-ed25519 AAAA visorvm", timeZone: "Europe/Lisbon")

    @Test func userDataIsCloudConfigWithQuotedValues() {
        let lines = seed.userData.split(separator: "\n").map(String.init)
        #expect(lines.first == "#cloud-config")
        #expect(lines.contains(#"    plain_text_passwd: "p\"a: ss""#))
        #expect(lines.contains(#"      - "ssh-ed25519 AAAA visorvm""#))
        #expect(lines.contains(#"timezone: "Europe/Lisbon""#))
    }

    @Test func setupScriptStaysInsideItsBlock() {
        let lines = seed.userData.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let start = lines.firstIndex(of: "    content: |")!
        let end = lines.firstIndex(of: "runcmd:")!
        #expect(lines[(start + 1)..<end].allSatisfy { $0.isEmpty || $0.hasPrefix("      ") })
        #expect(seed.setupScript.contains("/var/lib/visorvm/ready"))
    }

    @Test func desktopIsOptional() {
        #expect(seed.userData.contains("ubuntu-desktop-minimal"))
        #expect(seed.setupScript.contains("AutomaticLogin="))
        var server = seed
        server.desktop = false
        #expect(!server.userData.contains("ubuntu-desktop-minimal"))
        #expect(!server.setupScript.contains("gdm3"))
    }
}

@Suite struct LinuxGuestTests {
    @Test func quotesShellArguments() {
        #expect(Guest.shellQuote("plain") == "'plain'")
        #expect(Guest.shellQuote("it's") == #"'it'\''s'"#)
    }
}

@Suite struct ClipboardTests {
    @Test func clipboardTextSurvivesZlib() throws {
        let text = String(repeating: "Copy and paste: čćžšđ 📋\r\n", count: 2000)
        let compressed = try #require(VNCClient.deflate(Data(text.utf8)))
        #expect(compressed.count < text.utf8.count)
        #expect(VNCClient.inflate(compressed) == Data(text.utf8))
    }

    @Test func garbageDoesNotInflate() {
        #expect(VNCClient.inflate(Data([1, 2, 3, 4, 5])) == nil)
    }

    @Test func clipboardChannelComesLast() {
        // Devices before it keep their PCI slots, so older snapshots still load.
        let args = QEMUEngine.clipboardDevices
        #expect(args.contains("qemu-vdagent,id=vdagent0,name=vdagent,clipboard=on,mouse=off"))
        #expect(args.last == "virtserialport,bus=vioserial0.0,chardev=vdagent0,name=com.redhat.spice.0")
    }
}
