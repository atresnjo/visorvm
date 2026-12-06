# Security

## Reporting a vulnerability

Please report security problems privately through
[GitHub's private vulnerability reporting](https://github.com/atresnjo/visorvm/security/advisories/new),
not in a public issue. Include what you found, how to reproduce it, and the
VisorVM version (`visorvm --version`).

## What VisorVM trusts

VisorVM is a local developer tool. These are by design, not vulnerabilities:

- **Agents have full control of a VM.** `visorvm mcp` lets any MCP client run
  commands as the VM's administrator, type, click and revert snapshots. Turn it
  off per VM with `visorvm set NAME --agent-control false`.
- **The MCP server runs as you on the Mac.** `copy_to_vm` and `copy_from_vm`
  read and write Mac paths, so treat it like any agent tool with file access.
- **Guest credentials are local.** Each VM's password is in
  `~/.visorvm/vms/NAME.visorvm/password` (mode 600), and VisorVM's SSH key is
  `~/.visorvm/id_ed25519`. SSH listens on 127.0.0.1 only.
- **`visorvm forward --lan` exposes a port to your network.** Forwards listen
  on 127.0.0.1 unless you pass `--lan`.
- **Downloads come from third parties.** Windows (Microsoft, via UUP dump),
  Ubuntu (checked against Ubuntu's SHA256SUMS), virtio-win (Fedora), UTM's
  guest tools and Win32-OpenSSH (GitHub).
