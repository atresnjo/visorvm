import Foundation

/// The cloud-init seed that sets up an Ubuntu cloud image without a keyboard:
/// a user with passwordless sudo and VisorVM's SSH key, and, with `desktop`, GNOME
/// signed in on its own with no lock screen, so `visorvm exec` and agents can reach it.
public struct CloudInit: Sendable {
    public var hostname: String
    public var username: String
    public var password: String
    public var authorizedKey: String
    public var timeZone: String
    public var desktop: Bool

    public init(hostname: String, username: String, password: String, authorizedKey: String,
                timeZone: String = TimeZone.current.identifier, desktop: Bool = true) {
        self.hostname = hostname
        self.username = username
        self.password = password
        self.authorizedKey = authorizedKey
        self.timeZone = timeZone
        self.desktop = desktop
    }

    /// Writes `user-data` and `meta-data` to an ISO labeled "cidata", which
    /// cloud-init's NoCloud source reads from any attached drive.
    public func writeImage(to iso: URL) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "visorvm-cidata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try userData.write(to: folder.appending(path: "user-data"), atomically: true, encoding: .utf8)
        try metaData.write(to: folder.appending(path: "meta-data"), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: iso)
        try Shell.check("/usr/bin/hdiutil", [
            "makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "cidata",
            "-o", iso.path, folder.path,
        ])
    }

    var metaData: String {
        "instance-id: \(yaml(UUID().uuidString.lowercased()))\nlocal-hostname: \(yaml(hostname))\n"
    }

    var userData: String {
        var lines = [
            "#cloud-config",
            "hostname: \(yaml(hostname))",
            "timezone: \(yaml(timeZone))",
            "users:",
            "  - name: \(yaml(username))",
            "    gecos: VisorVM",
            "    groups: [adm, sudo, audio, video, plugdev]",
            "    shell: /bin/bash",
            "    sudo: \(yaml("ALL=(ALL) NOPASSWD:ALL"))",
            "    lock_passwd: false",
            "    plain_text_passwd: \(yaml(password))",
            "    ssh_authorized_keys:",
            "      - \(yaml(authorizedKey))",
            "ssh_pwauth: true",
            "package_update: true",
            "package_upgrade: false",
        ]
        if desktop { lines += ["packages:", "  - ubuntu-desktop-minimal"] }
        lines += ["write_files:", "  - path: /usr/local/sbin/visorvm-setup", "    permissions: '0755'", "    content: |"]
        lines += setupScript.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "      \($0)" }
        lines += ["runcmd:", "  - [/usr/local/sbin/visorvm-setup]"]
        return lines.joined(separator: "\n") + "\n"
    }

    /// Runs once, after the packages are installed, as root.
    var setupScript: String {
        var script = """
        #!/bin/bash
        # VisorVM first-boot setup. cloud-init logs it to /var/log/cloud-init-output.log.
        set -x
        # A VM shouldn't sleep.
        systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target

        """
        if desktop {
            script += """
            # Sign in on its own, with no lock screen, screen blanking or first-run screens.
            mkdir -p /etc/gdm3
            printf '[daemon]\\nAutomaticLoginEnable=true\\nAutomaticLogin=%s\\n' '\(username)' > /etc/gdm3/custom.conf
            mkdir -p /etc/dconf/profile /etc/dconf/db/local.d
            printf 'user-db:user\\nsystem-db:local\\n' > /etc/dconf/profile/user
            cat > /etc/dconf/db/local.d/00-visorvm <<'EOF'
            [org/gnome/desktop/session]
            idle-delay=uint32 0
            [org/gnome/desktop/screensaver]
            lock-enabled=false
            idle-activation-enabled=false
            [org/gnome/desktop/lockdown]
            disable-lock-screen=true
            [org/gnome/settings-daemon/plugins/power]
            sleep-inactive-ac-type='nothing'
            idle-dim=false
            EOF
            dconf update
            # Software Updater's pop-ups get in an agent's way; `sudo apt upgrade` still works.
            apt-get remove -y gnome-initial-setup update-notifier
            home="$(getent passwd '\(username)' | cut -d: -f6)"
            mkdir -p "$home/.config"
            echo yes > "$home/.config/gnome-initial-setup-done"
            chown -R '\(username):\(username)' "$home/.config"
            systemctl set-default graphical.target
            systemctl start --no-block display-manager.service

            """
        }
        script += """
        mkdir -p /var/lib/visorvm
        date -Is > /var/lib/visorvm/ready
        """
        return script
    }

    /// A YAML scalar: JSON's string syntax is valid YAML and needs no further escaping.
    private func yaml(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
        return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
    }
}
