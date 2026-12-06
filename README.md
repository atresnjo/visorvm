# VisorVM

[![CI](https://github.com/atresnjo/visorvm/actions/workflows/ci.yml/badge.svg)](https://github.com/atresnjo/visorvm/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![macOS 26+ on Apple silicon](https://img.shields.io/badge/macOS-26%2B%20·%20Apple%20silicon-black)

Windows 11 and Ubuntu VMs on Apple silicon Macs that you and your coding agents can drive.
VisorVM installs them hands-off, then gives you commands, file copies, screenshots,
mouse and keyboard, memory snapshots and an MCP server. macOS VMs run in the app too.

![Windows 11 running in VisorVM](docs/windows.png)

A VM is a walled-off space: Windows, Linux and your agents can install, sign in and
break things there, the rest of your Mac stays as it was, and a snapshot puts it all back.

- [Highlights](#highlights)
- [Install](#install)
- [Quick start](#quick-start)
- [Testing a Windows build](#testing-a-windows-build)
- [Testing on Linux](#testing-on-linux)
- [Agents](#agents)
- [The app](#the-app)
- [Commands](#commands)
- [Files and downloads](#files-and-downloads)
- [How it works](#how-it-works)
- [Roadmap](#roadmap)
- [Contributing](#contributing)
- [License](#license)

## Highlights

- **Windows 11 on Arm, hands-off.** `visorvm create windows` builds a Windows 11 Arm64 ISO
  from Microsoft's Windows Update servers (via [UUP dump](https://uupdump.net), like UTM's
  CrystalFetch) and installs it with an answer file: no product key, no Microsoft account,
  no clicking through Setup. VisorVM creates a local administrator, installs Red Hat's virtio
  drivers and sets up OpenSSH. Bring your own ISO with `--iso`.
- **Ubuntu, hands-off.** `visorvm create linux` starts from Ubuntu's Arm64 cloud image,
  checked against Ubuntu's SHA256SUMS, and sets it up with cloud-init: a user with
  passwordless sudo and a GNOME desktop that signs in on its own. `--no-desktop` makes
  a smaller server VM.
- **Snapshots with memory.** Reverting a running VM resumes exactly where it was, in a
  few seconds. Stopped VMs snapshot their disk.
- **Commands and files.** `visorvm exec`, `cp` and `ssh` work without setup, and
  `visorvm launch` starts a program on the VM's desktop where you can see it.
- **Agents.** `visorvm mcp` gives coding agents screenshots, clicks, typing, commands,
  file copies and snapshots. Turn it off per VM.
- **Copy and paste with Windows.** Text copied on the Mac pastes in the VM and the other
  way round.
- **Full resolution.** VMs run on a virtio GPU at the size you pick, 1920×1080 by default.
- **Port forwarding**, applied to a running VM at once. Forwards listen on 127.0.0.1, or
  on your network with `--lan`.
- **macOS VMs, and Linux from your own ISO,** in the app on Apple's Virtualization
  framework, with shared folders, clipboard sharing, Rosetta for x86 Linux programs,
  and suspend/resume. These run inside the app, so the CLI and agents can't drive them.

## Install

You need a Mac with Apple silicon on macOS 26 or later, and Xcode 26 to build.

```sh
brew install qemu aria2                         # Linux VMs
brew install cabextract wimlib cdrtools hivex   # Windows VMs, also

git clone https://github.com/atresnjo/visorvm && cd visorvm
swift build -c release
sudo install .build/release/visorvm /usr/local/bin/    # or anywhere on your PATH
```

The app is optional:

```sh
scripts/build-app.sh                    # → build/VisorVM.app, with the CLI inside
cp -R build/VisorVM.app /Applications/
```

`scripts/build-app.sh` signs the app ad hoc with the virtualization entitlement.
Set `VISORVM_SIGN_IDENTITY` to sign it with your Developer ID instead.

If `swift build` says `no such module 'Testing'` or can't find the macOS 26 SDK, point
the command-line tools at Xcode: `sudo xcode-select -s /Applications/Xcode.app`.

## Quick start

```sh
visorvm create linux Ubuntu      # Ubuntu 26.04 with GNOME, about 6 minutes
visorvm exec Ubuntu -- uname -a

visorvm create windows Win11     # builds a Windows 11 ISO and installs it, 15–30 minutes
visorvm exec Win11 -- Get-ComputerInfo
```

`visorvm status NAME` shows a VM's user and password, which VisorVM generates for each VM.

## Testing a Windows build

```sh
visorvm create windows Win11 --cpus 8 --memory 16
visorvm snapshot Win11 take clean                       # come back here any time
visorvm cp ./publish/win-arm64 Win11:C:/Users/visorvm/Desktop/app
visorvm launch Win11 C:/Users/visorvm/Desktop/app/MyApp.exe
visorvm screenshot Win11 -o shot.png
visorvm snapshot Win11 revert clean
```

Commands run with PowerShell as the VM's administrator. Windows on Arm runs x64 programs
through Prism emulation, so `win-x64` builds work too.

Windows installs with Microsoft's generic Windows 11 Pro setup key, which installs Windows
but doesn't activate it. It runs unactivated, with a watermark and some personalization
settings locked. To activate it, use your own Windows license.

## Testing on Linux

![Ubuntu running in VisorVM](docs/linux.png)

```sh
visorvm create linux Ubuntu
visorvm snapshot Ubuntu take clean
visorvm cp ./dist/myapp Ubuntu:/home/visorvm/myapp
visorvm exec Ubuntu -- 'sudo apt-get install -y libgtk-4-1 && chmod +x ~/myapp'
visorvm launch Ubuntu /home/visorvm/myapp          # opens on the GNOME desktop
visorvm screenshot Ubuntu -o shot.png
visorvm snapshot Ubuntu revert clean
```

Commands run with bash as the `visorvm` user, who has passwordless sudo. Programs that
`launch` starts join the desktop's Wayland and Xwayland session, so Wayland and X11
programs both open on screen.

## Agents

```sh
claude mcp add visorvm -- visorvm mcp
codex mcp add visorvm -- visorvm mcp
```

Any MCP client that runs a stdio server works the same way.

| Tool | |
|---|---|
| `list_vms`, `start_vm`, `stop_vm` | Find and run VMs |
| `run_command`, `launch_app` | Run commands; start programs on the desktop |
| `copy_to_vm`, `copy_from_vm` | Copy files and folders |
| `screenshot`, `click`, `scroll`, `type_text`, `press_keys` | See and drive the screen |
| `snapshot` | List, take, revert and delete snapshots |

They work the same on Windows and Linux.

![A VM's settings, with agent control](docs/settings.png)

Each VM's settings have a switch for agent control, or use
`visorvm set Win11 --agent-control false`. An agent with these tools has full control
of the VM, including administrator commands. The MCP server runs on your Mac as you,
and `copy_to_vm` and `copy_from_vm` read and write Mac paths, so give it the same
trust as any agent tool with file access. See [SECURITY.md](SECURITY.md).

## The app

One window with a tab per VM, showing its screen, with start/stop, snapshots and
settings. VMs started from the CLI show up there too.

![The command palette](docs/palette.png)

| Shortcut | |
|---|---|
| ⌘K | Command palette: switch VMs, create one (type a name, press Return), or start, stop, snapshot and revert the current one |
| ⌘N | New VM |
| ⌘1–⌘9 | Switch tabs |
| ⇧⌘W | Close a tab; the VM keeps running |

Other ⌘ shortcuts go to the VM, as the Windows or Super key.

## Commands

| | |
|---|---|
| `visorvm create windows NAME [--iso FILE]`<br>`visorvm create linux NAME [--no-desktop]`<br>both with `[--cpus N] [--memory GB] [--disk GB] [--window] [--no-wait]` | Create and install |
| `visorvm list [--json]`, `status NAME` | What exists, and its settings |
| `visorvm start NAME [--window] [--wait]`, `stop NAME [--force]`, `wait NAME` | Run |
| `visorvm delete NAME [--yes]` | Delete a stopped VM and its disk |
| `visorvm ssh NAME`, `exec NAME -- CMD`, `cp SRC DST`, `launch NAME PROGRAM [--arg A]` | Use. VM paths are `NAME:C:/path` or `NAME:/home/visorvm/path` |
| `visorvm screenshot NAME [-o FILE]`, `key NAME COMBO`, `type NAME TEXT`, `click NAME X Y` | See and drive the screen |
| `visorvm snapshot NAME [take\|revert\|delete SNAP]` | Snapshots; with no action, list them |
| `visorvm forward NAME HOST:GUEST [--udp] [--lan] [--remove]` | Port forwarding, e.g. `visorvm forward Win11 8080:80` |
| `visorvm set NAME [--cpus N] [--memory GB] [--display WxH] [--audio BOOL] [--agent-control BOOL]` | Change a VM; hardware changes need it stopped |
| `visorvm guest-tools NAME` | Add clipboard sharing to a Windows VM made before VisorVM did it at install |
| `visorvm windows-iso [--version 25H2]` | Build a Windows 11 Arm64 ISO |
| `visorvm mcp` | Serve the agent tools over stdio |

`visorvm help COMMAND` shows every option.

## Files and downloads

Everything lives in `~/.visorvm`; set `VISORVM_HOME` to move it.

| | |
|---|---|
| `vms/NAME.visorvm/` | A VM: `config.json`, its disk, firmware variables, password and QEMU log |
| `cache/` | Downloads and built ISOs, reused by later VMs |
| `id_ed25519` | The SSH key VisorVM signs in to guests with |

Running VMs keep their control sockets in `/tmp/visorvm-UID/`.

VisorVM downloads only what a VM needs, the first time it needs it: Windows from
Microsoft's servers via UUP dump, Ubuntu's cloud image from ubuntu.com, Red Hat's
virtio-win drivers from fedorapeople.org, UTM's guest tools from getutm.app, and macOS
restore images from Apple. Delete `cache/` to free the space.

To uninstall, stop your VMs, then delete `~/.visorvm` (this deletes every VM),
the `visorvm` binary and `VisorVM.app`.

## How it works

```
                 VisorVM.app (SwiftUI)          visorvm (CLI, MCP server)
                        │                               │
          ┌─────────────┴──────────────┐                │
  Virtualization.framework        QEMU process ◄────────┘  QMP socket: start, stop,
  macOS guests, Linux ISOs        (Hypervisor.framework)   snapshots, screenshots, input
  VZVirtualMachineView            Windows 11, Ubuntu       VNC socket: the app's display
                                  NVMe · XHCI · virtio-gpu SSH (user-mode NAT): exec, cp
                                  virtio-net · HD Audio
```

- **Engine.** QEMU (`qemu-system-aarch64 -accel hvf`) runs as a separate process, so
  VisorVM stays MIT and QEMU stays GPL. Devices are ones Windows on Arm drives out of the
  box (NVMe, USB keyboard and tablet, ramfb), plus virtio-net and virtio-gpu with Red Hat's
  signed drivers. QEMU's NVMe supports snapshots with one namespace, and the firmware
  variables are qcow2, so `savevm` covers the whole machine. Linux runs on the same
  machine, plus a virtio RNG. Reverting a running VM starts a fresh QEMU in the snapshot
  (`-loadvm`), because QEMU 11.1 can crash or hang loading a snapshot into a guest that
  has been running.
- **Display.** Linux uses the virtio GPU from the firmware on. Windows boots on ramfb,
  then Red Hat's `viogpudo` driver takes over the virtio GPU, and the first sign-in makes
  it Windows' only screen. The app reads QEMU's VNC unix socket with a small RFB client
  (`VNCClient`) and sends keys as PC scancodes, so the guest's keyboard layout applies.
- **Clipboard.** QEMU's built-in SPICE agent channel (`qemu-vdagent`) sits on a virtio
  serial port and hands the clipboard to VNC clients that speak the extended clipboard,
  which `VNCClient` does; the app keeps it in step with the Mac's pasteboard. In Windows,
  the agent comes from [UTM's guest tools](https://github.com/utmapp/spice-nsis). VisorVM
  runs its x64 agent under emulation, because the Arm64 build rejects QEMU's (valid)
  empty clipboard-release message and quits.
- **ISO.** `windows-iso.sh` uses UUP dump's converter. On macOS that converter needs
  chntpw, which needs OpenSSL 1.0, so VisorVM makes the same registry edit with hivex
  (`hivex-setval.c`). Updates aren't integrated (that needs DISM); Windows Update brings
  the VM current.

## Roadmap

1. **Windows GPU acceleration.** Build QEMU and virglrenderer with UTM's
   [Triton](https://blog.getutm.app/2026/introducing-triton-directx-11-driver-for-qemu/)
   patches and DXMT.
2. **A Windows display that follows the window**, resizing the virtio GPU's screen
   as the window changes.
3. **TPM 2.0.** QEMU's Arm TPM (`tpm-tis-device`) has a 20 KiB register window that
   Hypervisor.framework's 16 KiB pages reject. It needs a page-aligned TPM device.
4. **Shared folders for QEMU VMs, and clipboard for Ubuntu.** WebDAV for Windows and
   9p for Linux; GNOME on Wayland doesn't let spice-vdagent share the clipboard.
5. **Agents for macOS VMs**, through a helper process that hosts the VM, like QEMU does.
6. **Containers**, a Docker-compatible socket backed by a small Linux VM.
7. **A native engine** on Hypervisor.framework, to drop QEMU.

## Contributing

Issues and pull requests are welcome. Build and test with:

```sh
swift build
swift test
scripts/build-app.sh debug
```

`Sources/VisorVMKit` holds the engines, guest setup and MCP server; `Sources/visorvm`
is the CLI and `Sources/VisorVMApp` the SwiftUI app. Report security problems privately,
as [SECURITY.md](SECURITY.md) describes.

## License

[MIT](LICENSE). QEMU (GPL-2.0), hivex (LGPL-2.1), virtio-win (BSD-3-Clause), UTM's guest
tools, UUP dump's converter, Ubuntu, Windows and macOS are separate programs that VisorVM
downloads or runs; they keep their own licenses. VisorVM isn't affiliated with Microsoft,
Canonical, Apple, Red Hat or UTM.
