import Foundation

/// The answer file and first-sign-in script that install Windows without a
/// keyboard: they wipe the disk, skip the out-of-box screens, make a local
/// administrator, add the virtio drivers, and set up OpenSSH with VisorVM's key
/// so `visorvm exec` and agents can reach the VM.
public struct Unattend: Sendable {
    public var computerName: String
    public var username: String
    public var password: String
    public var authorizedKey: String
    public var timeZone: String
    public var locale: String

    /// Windows 11 Pro's generic install key. It selects the edition and doesn't activate Windows.
    static let proInstallKey = "VK7JG-NPHTM-C97JM-9MPGT-3V66T"

    public init(computerName: String, username: String, password: String, authorizedKey: String,
                timeZone: String = WindowsTimeZone.current, locale: String = "en-US") {
        self.computerName = computerName
        self.username = username
        self.password = password
        self.authorizedKey = authorizedKey
        self.timeZone = timeZone
        self.locale = locale
    }

    /// Writes `autounattend.xml` and the setup script to a small ISO. Windows Setup
    /// reads an answer file from the root of any removable drive.
    public func writeImage(to iso: URL) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "visorvm-unattend-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try answerFile.write(to: folder.appending(path: "autounattend.xml"), atomically: true, encoding: .utf8)
        try setupScript.write(to: folder.appending(path: "visorvm-setup.ps1"), atomically: true, encoding: .utf8)
        try (authorizedKey + "\n").write(to: folder.appending(path: "authorized_keys"), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: iso)
        try Shell.check("/usr/bin/hdiutil", [
            "makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "VISORVM",
            "-o", iso.path, folder.path,
        ])
    }

    var answerFile: String {
        let arch = #"processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State""#
        let user = xml(username), pass = xml(password)
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <unattend xmlns="urn:schemas-microsoft-com:unattend">
          <settings pass="windowsPE">
            <component name="Microsoft-Windows-International-Core-WinPE" \(arch)>
              <SetupUILanguage><UILanguage>\(locale)</UILanguage></SetupUILanguage>
              <InputLocale>\(locale)</InputLocale>
              <SystemLocale>\(locale)</SystemLocale>
              <UILanguage>\(locale)</UILanguage>
              <UserLocale>\(locale)</UserLocale>
            </component>
            <component name="Microsoft-Windows-Setup" \(arch)>
              <RunSynchronous>
                <RunSynchronousCommand wcm:action="add">
                  <Order>1</Order>
                  <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassSecureBootCheck /t REG_DWORD /d 1 /f</Path>
                </RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add">
                  <Order>2</Order>
                  <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassTPMCheck /t REG_DWORD /d 1 /f</Path>
                </RunSynchronousCommand>
              </RunSynchronous>
              <DiskConfiguration>
                <Disk wcm:action="add">
                  <DiskID>0</DiskID>
                  <WillWipeDisk>true</WillWipeDisk>
                  <CreatePartitions>
                    <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>260</Size></CreatePartition>
                    <CreatePartition wcm:action="add"><Order>2</Order><Type>MSR</Type><Size>16</Size></CreatePartition>
                    <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
                  </CreatePartitions>
                  <ModifyPartitions>
                    <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
                    <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter></ModifyPartition>
                  </ModifyPartitions>
                </Disk>
              </DiskConfiguration>
              <ImageInstall>
                <OSImage>
                  <InstallFrom><MetaData wcm:action="add"><Key>/IMAGE/INDEX</Key><Value>1</Value></MetaData></InstallFrom>
                  <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
                </OSImage>
              </ImageInstall>
              <UserData>
                <AcceptEula>true</AcceptEula>
                <ProductKey><Key>\(Self.proInstallKey)</Key><WillShowUI>OnError</WillShowUI></ProductKey>
              </UserData>
            </component>
          </settings>
          <settings pass="specialize">
            <component name="Microsoft-Windows-Shell-Setup" \(arch)>
              <ComputerName>\(xml(computerName))</ComputerName>
              <TimeZone>\(xml(timeZone))</TimeZone>
            </component>
            <component name="Microsoft-Windows-Deployment" \(arch)>
              <RunSynchronous>
                <RunSynchronousCommand wcm:action="add">
                  <Order>1</Order>
                  <Path>reg add HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\OOBE /v BypassNRO /t REG_DWORD /d 1 /f</Path>
                </RunSynchronousCommand>
              </RunSynchronous>
            </component>
          </settings>
          <settings pass="oobeSystem">
            <component name="Microsoft-Windows-International-Core" \(arch)>
              <InputLocale>\(locale)</InputLocale>
              <SystemLocale>\(locale)</SystemLocale>
              <UILanguage>\(locale)</UILanguage>
              <UserLocale>\(locale)</UserLocale>
            </component>
            <component name="Microsoft-Windows-Shell-Setup" \(arch)>
              <OOBE>
                <HideEULAPage>true</HideEULAPage>
                <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <HideLocalAccountScreen>true</HideLocalAccountScreen>
                <ProtectYourPC>3</ProtectYourPC>
              </OOBE>
              <UserAccounts>
                <LocalAccounts>
                  <LocalAccount wcm:action="add">
                    <Name>\(user)</Name>
                    <DisplayName>\(user)</DisplayName>
                    <Group>Administrators</Group>
                    <Password><Value>\(pass)</Value><PlainText>true</PlainText></Password>
                  </LocalAccount>
                </LocalAccounts>
              </UserAccounts>
              <AutoLogon>
                <Enabled>true</Enabled>
                <Username>\(user)</Username>
                <Password><Value>\(pass)</Value><PlainText>true</PlainText></Password>
                <LogonCount>9999999</LogonCount>
              </AutoLogon>
              <FirstLogonCommands>
                <SynchronousCommand wcm:action="add">
                  <Order>1</Order>
                  <CommandLine>cmd /c "for %d in (D E F G H I J K L) do @if exist %d:\\visorvm-setup.ps1 powershell -NoProfile -ExecutionPolicy Bypass -File %d:\\visorvm-setup.ps1"</CommandLine>
                  <Description>VisorVM setup</Description>
                </SynchronousCommand>
              </FirstLogonCommands>
            </component>
          </settings>
        </unattend>

        """
    }

    /// Runs once, at the first sign-in, as the new administrator.
    var setupScript: String {
        #"""
        # VisorVM first sign-in setup. The log is C:\VisorVM\setup.log.
        $ErrorActionPreference = 'Continue'
        New-Item -ItemType Directory -Force C:\VisorVM | Out-Null
        Start-Transcript -Path C:\VisorVM\setup.log -Append

        # Drivers for the virtio NIC and friends, from the virtio-win ISO.
        $virtio = Get-PSDrive -PSProvider FileSystem | Where-Object { Test-Path (Join-Path $_.Root 'virtio-win_license.txt') } | Select-Object -First 1
        if ($virtio) {
          Get-ChildItem $virtio.Root -Recurse -Filter *.inf -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\w11\\ARM64\\' } |
            ForEach-Object { pnputil /add-driver $_.FullName /install }
        } else {
          Write-Output 'virtio-win ISO not found; the network may not work.'
        }

        # Windows boots on the firmware's 800x600 framebuffer and gets the virtio GPU as a second
        # screen. Show only the GPU, which Windows calls the PC screen and which does any resolution.
        Add-Type -Namespace VisorVM -Name Display -MemberDefinition '[DllImport("user32.dll")] public static extern int SetDisplayConfig(uint paths, System.IntPtr pathArray, uint modes, System.IntPtr modeArray, uint flags);'
        for ($i = 0; $i -lt 30; $i++) {
          if (Get-PnpDevice -Class Display -Status OK -ErrorAction SilentlyContinue | Where-Object FriendlyName -like '*VirtIO GPU*') { break }
          Start-Sleep -Seconds 2
        }
        Start-Sleep -Seconds 3
        # SDC_APPLY | SDC_TOPOLOGY_INTERNAL
        [VisorVM.Display]::SetDisplayConfig(0, [IntPtr]::Zero, 0, [IntPtr]::Zero, 0x81)

        # A VM shouldn't sleep, lock or nag.
        powercfg /change standby-timeout-ac 0
        powercfg /change monitor-timeout-ac 0
        powercfg /hibernate off
        reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Personalization' /v NoLockScreen /t REG_DWORD /d 1 /f
        reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent' /v DisableWindowsConsumerFeatures /t REG_DWORD /d 1 /f
        reg add 'HKCU\Control Panel\Desktop' /v ScreenSaveActive /t REG_SZ /d 0 /f

        # Wait for the network, then install OpenSSH Server.
        for ($i = 0; $i -lt 60; $i++) {
          if (Test-Connection -ComputerName 1.1.1.1 -Count 1 -Quiet) { break }
          Start-Sleep -Seconds 5
        }
        $ssh = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
        if ($ssh.State -ne 'Installed') { Add-WindowsCapability -Online -Name $ssh.Name }
        if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
          # Windows Update didn't deliver it: use Microsoft's Win32-OpenSSH release instead.
          $release = Invoke-RestMethod 'https://api.github.com/repos/PowerShell/Win32-OpenSSH/releases/latest'
          $msi = $release.assets | Where-Object { $_.name -match 'ARM64.*\.msi$' } | Select-Object -First 1
          Invoke-WebRequest $msi.browser_download_url -OutFile C:\VisorVM\openssh.msi
          Start-Process msiexec.exe -Wait -ArgumentList '/i C:\VisorVM\openssh.msi /qn'
        }
        New-Item -ItemType Directory -Force C:\ProgramData\ssh | Out-Null
        Copy-Item (Join-Path $PSScriptRoot 'authorized_keys') C:\ProgramData\ssh\administrators_authorized_keys -Force
        icacls C:\ProgramData\ssh\administrators_authorized_keys /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F'
        New-Item -Path HKLM:\SOFTWARE\OpenSSH -Force | Out-Null
        New-ItemProperty -Path HKLM:\SOFTWARE\OpenSSH -Name DefaultShell -PropertyType String -Force `
          -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' | Out-Null
        Set-Service sshd -StartupType Automatic
        Start-Service sshd
        if (-not (Get-NetFirewallRule -Name VisorVM-SSH -ErrorAction SilentlyContinue)) {
          New-NetFirewallRule -Name VisorVM-SSH -DisplayName 'OpenSSH (VisorVM)' -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow -Profile Any | Out-Null
        }

        Set-Content C:\VisorVM\ready (Get-Date -Format o)
        Stop-Transcript
        """#
    }

    private func xml(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// The Mac's time zone, by Windows' name for it.
public enum WindowsTimeZone {
    public static var current: String { windowsID(for: TimeZone.current.identifier) ?? "UTC" }

    /// ICU, which macOS ships, knows the CLDR mapping from IANA to Windows zone names.
    static func windowsID(for iana: String) -> String? {
        typealias Function = @convention(c) (UnsafePointer<UInt16>, Int32, UnsafeMutablePointer<UInt16>, Int32, UnsafeMutablePointer<Int32>) -> Int32
        guard let icu = dlopen("/usr/lib/libicucore.A.dylib", RTLD_LAZY),
              let symbol = dlsym(icu, "ucal_getWindowsTimeZoneID") else { return nil }
        let function = unsafeBitCast(symbol, to: Function.self)
        let id = Array(iana.utf16)
        var output = [UInt16](repeating: 0, count: 128)
        var status: Int32 = 0
        let length = function(id, Int32(id.count), &output, Int32(output.count), &status)
        guard status <= 0, length > 0 else { return nil }
        return String(decoding: output.prefix(Int(length)), as: UTF16.self)
    }
}
