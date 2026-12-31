import Foundation
import NetfixCLIKit

/// The PowerShell that reads Windows. Every script only reads (Get-* cmdlets, CIM, the registry); none changes
/// anything. Each returns one object that `PowerShell.run` prints as JSON between markers, and `WindowsParse` reads.
/// Windows PowerShell 5.1 (built into Windows 10 and 11) is enough. Values are made strings or numbers here, because
/// PowerShell writes enums as numbers.
enum WindowsScripts {
    /// device + health basics.
    static let system = #"""
    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    $bios = Get-CimInstance Win32_BIOS
    $csp = Get-CimInstance Win32_ComputerSystemProduct
    $cpu = @(Get-CimInstance Win32_Processor)
    $drive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'"
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $temps = @(Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature | ForEach-Object { $_.CurrentTemperature })
    [ordered]@{
      caption = $os.Caption; version = $os.Version; build = $os.BuildNumber; displayVersion = $cv.DisplayVersion
      architecture = $env:PROCESSOR_ARCHITECTURE
      lastBoot = if ($os.LastBootUpTime) { $os.LastBootUpTime.ToUniversalTime().ToString('o') } else { $null }
      memoryTotalKB = $os.TotalVisibleMemorySize; memoryFreeKB = $os.FreePhysicalMemory
      manufacturer = $cs.Manufacturer; model = $cs.Model; productVersion = $csp.Version
      computerName = $env:COMPUTERNAME; hostname = [System.Net.Dns]::GetHostName(); user = $env:USERNAME
      serial = $bios.SerialNumber; uuid = $csp.UUID
      machineGuid = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography').MachineGuid
      cpuName = ($cpu | Select-Object -First 1).Name
      cpuLoad = ($cpu | Measure-Object -Property LoadPercentage -Average).Average
      diskSize = $drive.Size; diskFree = $drive.FreeSpace; drive = $env:SystemDrive
      batteries = @(Get-CimInstance Win32_Battery | ForEach-Object { [ordered]@{ percent = $_.EstimatedChargeRemaining; status = $_.BatteryStatus } })
      pageFileMB = (@(Get-CimInstance Win32_PageFileUsage) | Measure-Object -Property CurrentUsage -Sum).Sum
      thermalTenthsK = $temps
    }
    """#

    /// Every process's processor time twice, half a second apart, and its memory (this script's own PowerShell left out).
    static let processes = #"""
    $first = @{}
    Get-Process | ForEach-Object { $first[$_.Id] = $_.TotalProcessorTime.TotalSeconds }
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Milliseconds 500
    $list = @(Get-Process | Where-Object { $_.Id -ne $PID } | ForEach-Object {
      [ordered]@{ pid = $_.Id; name = $_.ProcessName; cpu0 = $first[$_.Id]; cpu1 = $_.TotalProcessorTime.TotalSeconds
                  mb = [math]::Round($_.WorkingSet64 / 1MB, 1) } })
    [ordered]@{ seconds = $clock.Elapsed.TotalSeconds; processes = $list }
    """#

    /// Adapters, addresses, routes, DNS, proxy, VPNs, address conflicts (event 4199, last 30 minutes), firewall.
    static let network = #"""
    $is = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $proxy = Get-ItemProperty $is
    $vpns = @(Get-VpnConnection) + @(Get-VpnConnection -AllUserConnection)
    [ordered]@{
      adapters = @(Get-NetAdapter | ForEach-Object { [ordered]@{ index = $_.ifIndex; name = $_.Name; description = $_.InterfaceDescription
        status = "$($_.Status)"; mac = $_.MacAddress; permanent = $_.PermanentAddress; speed = $_.ReceiveLinkSpeed
        media = "$($_.PhysicalMediaType)"; hardware = [bool]$_.HardwareInterface; virtual = [bool]$_.Virtual } })
      ipv4 = @(Get-NetIPAddress -AddressFamily IPv4 | ForEach-Object { [ordered]@{ index = $_.InterfaceIndex; ip = $_.IPAddress
        prefix = [int]$_.PrefixLength; origin = "$($_.PrefixOrigin)" } })
      ipv6 = @(Get-NetIPAddress -AddressFamily IPv6 | Where-Object { $_.IPAddress -notlike 'fe80*' -and $_.IPAddress -ne '::1' } |
        ForEach-Object { [ordered]@{ index = $_.InterfaceIndex; ip = $_.IPAddress } })
      routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' | ForEach-Object { [ordered]@{ index = $_.ifIndex; nextHop = $_.NextHop
        metric = [int]$_.RouteMetric } })
      interfaces = @(Get-NetIPInterface -AddressFamily IPv4 | ForEach-Object { [ordered]@{ index = $_.ifIndex; dhcp = "$($_.Dhcp)"
        metric = [int]$_.InterfaceMetric } })
      dns = @(Get-DnsClientServerAddress -AddressFamily IPv4 | ForEach-Object { [ordered]@{ index = $_.InterfaceIndex
        servers = @($_.ServerAddresses) } })
      proxy = [ordered]@{ enabled = [bool]$proxy.ProxyEnable; server = $proxy.ProxyServer; pac = $proxy.AutoConfigURL }
      vpns = @($vpns | Where-Object { $_ } | ForEach-Object { [ordered]@{ name = $_.Name; status = "$($_.ConnectionStatus)"
        tunnel = "$($_.TunnelType)"; autoTrigger = [bool]$_.IsAutoTriggerEnabled } })
      conflicts = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 4199; StartTime = (Get-Date).AddMinutes(-30) } -MaxEvents 20).Count
      firewall = @(Get-NetFirewallProfile | ForEach-Object { [ordered]@{ name = "$($_.Name)"; enabled = [bool]$_.Enabled } })
    }
    """#

    /// Printers and the network address of each one's port.
    static let printers = #"""
    $ports = @{}
    Get-PrinterPort | ForEach-Object { $ports[$_.Name] = $_ }
    [ordered]@{ printers = @(Get-Printer | ForEach-Object { $p = $ports[$_.PortName]
      [ordered]@{ name = $_.Name; status = "$($_.PrinterStatus)"; port = $_.PortName; host = $p.PrinterHostAddress
                  portNumber = $p.PortNumber } }) }
    """#

    /// Monitors (WMI), the graphics cards' current mode, and whether a DisplayLink dock is plugged in.
    static let displays = #"""
    $tech = @{}
    Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorConnectionParams | ForEach-Object { $tech[$_.InstanceName] = [int64]$_.VideoOutputTechnology }
    [ordered]@{
      monitors = @(Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorID | ForEach-Object { [ordered]@{
        instance = $_.InstanceName; name = @($_.UserFriendlyName); active = [bool]$_.Active; tech = $tech[$_.InstanceName] } })
      controllers = @(Get-CimInstance Win32_VideoController | Where-Object { $_.CurrentHorizontalResolution } | ForEach-Object {
        [ordered]@{ name = $_.Name; width = $_.CurrentHorizontalResolution; height = $_.CurrentVerticalResolution; hz = $_.CurrentRefreshRate } })
      displayLink = [bool](Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like 'USB\VID_17E9*' })
    }
    """#

    /// Bluetooth radios, the Bluetooth service, and paired devices with whether each is connected
    /// (DEVPKEY_Device_IsConnected). Battery levels aren't readable without the Windows app APIs.
    static let bluetooth = #"""
    $all = @(Get-PnpDevice -Class Bluetooth)
    [ordered]@{
      radios = @($all | Where-Object { $_.Present -and $_.InstanceId -notmatch '^(BTHENUM|BTHLE|BTHLEDEVICE|BTH)\\' } |
        ForEach-Object { [ordered]@{ name = $_.FriendlyName; status = "$($_.Status)" } })
      serviceRunning = ((Get-Service bthserv).Status -eq 'Running')
      devices = @($all | Where-Object { $_.InstanceId -match '^(BTHENUM|BTHLE)\\DEV_' } | ForEach-Object {
        $c = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName '{83DA6326-97A6-4088-9453-A1923F573B29} 15').Data
        [ordered]@{ name = $_.FriendlyName; id = $_.InstanceId; connected = $c } })
    }
    """#

    /// Speakers and microphones (audio endpoints), which are the defaults, and their volume and mute (Core Audio).
    static let audio = #"""
    $out = [ordered]@{ endpoints = @(Get-PnpDevice -Class AudioEndpoint -PresentOnly | ForEach-Object {
      [ordered]@{ id = $_.InstanceId; name = $_.FriendlyName; enabled = ("$($_.Status)" -eq 'OK') } }) }
    try {
    Add-Type -TypeDefinition @'
    using System; using System.Runtime.InteropServices;
    [Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioEndpointVolume {
      int f(); int g(); int h(); int i(); int SetMasterVolumeLevelScalar(float level, Guid ctx); int j();
      int GetMasterVolumeLevelScalar(out float level); int k(); int l(); int m(); int n();
      int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, Guid ctx); int GetMute(out bool mute); }
    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice { int Activate(ref Guid id, int ctx, IntPtr p, out IAudioEndpointVolume v);
      int OpenPropertyStore(int access, out IntPtr store); int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id); }
    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator { int f(); int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice d); }
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumerator { }
    public class NetfixAudio {
      public static object[] Read(int flow) {
        var e = (IMMDeviceEnumerator)new MMDeviceEnumerator(); IMMDevice d;
        if (e.GetDefaultAudioEndpoint(flow, 1, out d) != 0 || d == null) return null;
        string id; d.GetId(out id); var g = typeof(IAudioEndpointVolume).GUID; IAudioEndpointVolume v;
        if (d.Activate(ref g, 23, IntPtr.Zero, out v) != 0) return new object[] { id, null, null };
        float level; bool mute; v.GetMasterVolumeLevelScalar(out level); v.GetMute(out mute);
        return new object[] { id, level, mute };
      }
    }
    '@
      $o = [NetfixAudio]::Read(0); $i = [NetfixAudio]::Read(1)
      if ($o) { $out.defaultOutput = $o[0]; $out.outputVolume = $o[1]; $out.outputMuted = $o[2] }
      if ($i) { $out.defaultInput = $i[0]; $out.inputVolume = $i[1]; $out.inputMuted = $i[2] }
    } catch { $out.error = "$($_.Exception.Message)" }
    $out
    """#
}

/// Runs a script with Windows PowerShell and returns its result as parsed JSON. The script goes in as
/// `-EncodedCommand`, which execution policies don't block and needs no temporary file.
enum PowerShell {
    static func command(_ script: String) -> [String] {
        let wrapped = """
        $ErrorActionPreference = 'SilentlyContinue'; $ProgressPreference = 'SilentlyContinue'; $WarningPreference = 'SilentlyContinue'
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $netfixResult = & {
        \(script)
        }
        '\(WindowsParse.beginMarker)'
        ConvertTo-Json -InputObject $netfixResult -Depth 6 -Compress
        '\(WindowsParse.endMarker)'
        """
        return ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encode(wrapped)]
    }

    /// PowerShell's -EncodedCommand: Base64 of the script in UTF-16 little-endian.
    static func encode(_ script: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(script.utf16.count * 2)
        for unit in script.utf16 { bytes.append(UInt8(unit & 0xFF)); bytes.append(UInt8(unit >> 8)) }
        return Data(bytes).base64EncodedString()
    }

    /// nil when PowerShell is missing, timed out or printed no result.
    static func run(_ script: String, timeout: TimeInterval = 30) async -> Any? {
        let out = await Exec.run("powershell", command(script), timeout: timeout)
        return WindowsParse.json(out.text)
    }
}
