using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using Windows.Devices.Radios;

namespace NetfixApp;

public sealed record FixResult(bool Ok, string Message);

/// The one-click fixes for the `fix_ids` netfix.exe lists. Each runs only after the user clicks it; fixes that
/// interrupt something ask first (`Confirmation`), and fixes that need an administrator let Windows ask (UAC).
public static class FixRunner
{
    public static readonly string[] Ids =
        { "restart_wifi", "turn_wifi_on", "renew_address", "enable_network_service", "unmute_speakers", "quit_app", "resume_printer" };

    public static bool Knows(string id) => Ids.Contains(id);

    /// The question asked before a fix that interrupts something, or null when the click is enough.
    public static string? Confirmation(string id, Issue issue) => id switch
    {
        "restart_wifi" => "Netfix will turn Wi-Fi off and back on. You'll be offline for a few seconds.",
        "renew_address" => "Netfix will ask your router for a new address. You'll be offline for a few seconds, " +
                           "and Windows will ask for permission first.",
        "enable_network_service" => "Netfix will turn your network connections back on. Windows will ask for permission first.",
        "quit_app" => $"Save your work in {AppName(issue)} first. Netfix will close it.",
        _ => null,
    };

    public static async Task<FixResult> Run(string id, Issue issue)
    {
        try
        {
            return id switch
            {
                "restart_wifi" => await RestartWifi(),
                "turn_wifi_on" => await TurnWifiOn(),
                "renew_address" => await RenewAddress(),
                "enable_network_service" => await EnableConnections(),
                "unmute_speakers" => Speakers.TurnOn(),
                "quit_app" => await QuitApp(issue),
                "resume_printer" => await ResumePrinter(issue),
                _ => new FixResult(false, "Netfix can't do this one. Follow the steps below."),
            };
        }
        catch (Exception e)
        {
            return new FixResult(false, "That didn't work. Follow the steps below. (" + e.Message + ")");
        }
    }

    static FixResult Cancelled => new(false, "Nothing was changed, because Windows' permission question was cancelled.");

    // MARK: - Network

    /// The Wi-Fi adapter's name and the network it's joined to, from `netsh wlan show interfaces`.
    static async Task<(string? Adapter, string? Network, bool Connected)> WifiState()
    {
        var r = await Shell.Run("netsh.exe", "wlan show interfaces", 20);
        string? adapter = null, network = null;
        var connected = false;
        foreach (var raw in r.Output.Split('\n'))
        {
            var parts = raw.Split(':', 2);
            if (parts.Length < 2) continue;
            var key = parts[0].Trim();
            var value = parts[1].Trim();
            if (key == "Name" && adapter == null) adapter = value;
            else if (key == "Profile" && network == null) network = value;
            else if (key == "State" && value.StartsWith("connected", StringComparison.OrdinalIgnoreCase)) connected = true;
        }
        return (adapter, network, connected);
    }

    static async Task<FixResult> RestartWifi()
    {
        var (adapter, network, _) = await WifiState();
        if (adapter != null && network != null)
        {
            // Leaving and rejoining the network needs no administrator.
            await Shell.Run("netsh.exe", $"wlan disconnect interface=\"{adapter}\"", 20);
            await Task.Delay(3000);
            await Shell.Run("netsh.exe", $"wlan connect name=\"{network}\" interface=\"{adapter}\"", 20);
            for (var i = 0; i < 15; i++)
            {
                await Task.Delay(1000);
                if ((await WifiState()).Connected) return new FixResult(true, $"Wi-Fi restarted and joined {network} again.");
            }
            return new FixResult(false, $"Wi-Fi restarted but didn't join {network} again yet. Click the network icon " +
                                        "at the bottom right of your screen and pick your network.");
        }
        // Not joined to a network: switch the Wi-Fi adapter itself off and on.
        var code = await Shell.PowerShellAsAdmin(
            "Get-NetAdapter -Physical | Where-Object { $_.PhysicalMediaType -match '802\\.11|Wireless' } | " +
            "Restart-NetAdapter -Confirm:$false");
        if (code == null) return Cancelled;
        return code == 0 ? new FixResult(true, "Wi-Fi restarted.") : new FixResult(false, "Wi-Fi didn't restart. Follow the steps below.");
    }

    static async Task<FixResult> TurnWifiOn()
    {
        if (await Radio.RequestAccessAsync() != RadioAccessStatus.Allowed)
            return new FixResult(false, "Windows didn't let Netfix turn Wi-Fi on. Follow the steps below.");
        var radios = (await Radio.GetRadiosAsync()).Where(r => r.Kind == RadioKind.WiFi).ToList();
        if (radios.Count == 0) return new FixResult(false, "This PC has no Wi-Fi that Netfix can turn on. Follow the steps below.");
        foreach (var radio in radios.Where(r => r.State != RadioState.On))
        {
            if (await radio.SetStateAsync(RadioState.On) != RadioAccessStatus.Allowed)
                return new FixResult(false, "Windows didn't let Netfix turn Wi-Fi on. Follow the steps below.");
        }
        return new FixResult(true, "Wi-Fi is on. It joins your usual network by itself in a few seconds.");
    }

    /// The usual release/renew/flush: a new address from the router.
    static async Task<FixResult> RenewAddress()
    {
        var code = await Shell.PowerShellAsAdmin(
            "ipconfig /release | Out-Null\nipconfig /renew | Out-Null\nipconfig /flushdns | Out-Null\narp -d * 2>$null | Out-Null");
        if (code == null) return Cancelled;
        return code == 0 ? new FixResult(true, "This PC rejoined the network.")
                         : new FixResult(false, "The router didn't give this PC a new address. Follow the steps below.");
    }

    static async Task<FixResult> EnableConnections()
    {
        var code = await Shell.PowerShellAsAdmin(
            "Get-NetAdapter -Physical | Where-Object { $_.AdminStatus -eq 'Down' } | Enable-NetAdapter -Confirm:$false");
        if (code == null) return Cancelled;
        return code == 0 ? new FixResult(true, "Your connections are turned back on.")
                         : new FixResult(false, "Netfix couldn't turn them on. Follow the steps below.");
    }

    // MARK: - Apps and printers

    /// The app's name from "Chrome is using a lot of the processor".
    static string AppName(Issue issue)
    {
        var i = issue.Title.IndexOf(" is using", StringComparison.Ordinal);
        return i > 0 ? issue.Title[..i] : "the app";
    }

    static async Task<FixResult> QuitApp(Issue issue)
    {
        var name = AppName(issue);
        var m = Regex.Match(issue.Technical ?? "", @"pid (\d+)");
        var processes = new List<Process>();
        if (m.Success)
        {
            try { processes.Add(Process.GetProcessById(int.Parse(m.Groups[1].Value))); } catch { }
        }
        if (processes.Count == 0) processes.AddRange(Process.GetProcessesByName(name));
        if (processes.Count == 0) return new FixResult(true, $"{name} is already closed.");

        foreach (var p in processes)
        {
            try { if (p.MainWindowHandle != IntPtr.Zero) p.CloseMainWindow(); } catch { }
        }
        for (var i = 0; i < 10 && processes.Any(Running); i++) await Task.Delay(500);
        foreach (var p in processes.Where(Running))
        {
            try { p.Kill(entireProcessTree: true); } catch { }
        }
        await Task.Delay(500);
        return processes.Any(Running)
            ? new FixResult(false, $"{name} didn't close. Close it yourself, or restart the computer.")
            : new FixResult(true, $"{name} is closed. Open it again when you need it.");

        static bool Running(Process p)
        {
            try { return !p.HasExited; } catch { return false; }
        }
    }

    static async Task<FixResult> ResumePrinter(Issue issue)
    {
        var name = issue.Title.EndsWith(" is paused") ? issue.Title[..^" is paused".Length] : issue.Title;
        var script = $"$p = Get-CimInstance Win32_Printer | Where-Object {{ $_.Name -eq {Shell.Quote(name)} }}\n" +
                     "if (-not $p) { exit 2 }\n$r = Invoke-CimMethod -InputObject $p -MethodName Resume\n" +
                     "if ($r.ReturnValue -ne 0) { throw 'not resumed' }";
        var r = await Shell.PowerShell("$ErrorActionPreference = 'Stop'\ntry {\n" + script + "\nexit 0\n} catch { exit 1 }");
        if (r.ExitCode == 0) return new FixResult(true, $"{name} is printing again.");
        if (r.ExitCode == 2) return new FixResult(false, $"Netfix couldn't find {name}. Follow the steps below.");
        // Shared printers can need an administrator.
        var code = await Shell.PowerShellAsAdmin(script);
        if (code == null) return Cancelled;
        return code == 0 ? new FixResult(true, $"{name} is printing again.")
                         : new FixResult(false, $"{name} didn't resume. Follow the steps below.");
    }
}

/// The default speakers' mute and volume, through Windows' Core Audio.
public static class Speakers
{
    public static FixResult TurnOn()
    {
        var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
        try
        {
            Marshal.ThrowExceptionForHR(enumerator.GetDefaultAudioEndpoint(0 /* eRender */, 0 /* eConsole */, out var device));
            var iid = typeof(IAudioEndpointVolume).GUID;
            Marshal.ThrowExceptionForHR(device.Activate(ref iid, 23 /* CLSCTX_ALL */, IntPtr.Zero, out var o));
            var volume = (IAudioEndpointVolume)o;
            var context = Guid.Empty;
            Marshal.ThrowExceptionForHR(volume.SetMute(false, ref context));
            Marshal.ThrowExceptionForHR(volume.GetMasterVolumeLevelScalar(out var level));
            if (level < 0.25f) Marshal.ThrowExceptionForHR(volume.SetMasterVolumeLevelScalar(0.5f, ref context));
            Marshal.ReleaseComObject(volume);
            Marshal.ReleaseComObject(device);
            return new FixResult(true, "Sound is on.");
        }
        finally
        {
            Marshal.ReleaseComObject(enumerator);
        }
    }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    class MMDeviceEnumeratorComObject { }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
    }

    [ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioEndpointVolume
    {
        [PreserveSig] int RegisterControlChangeNotify(IntPtr notify);
        [PreserveSig] int UnregisterControlChangeNotify(IntPtr notify);
        [PreserveSig] int GetChannelCount(out uint count);
        [PreserveSig] int SetMasterVolumeLevel(float levelDB, ref Guid context);
        [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid context);
        [PreserveSig] int GetMasterVolumeLevel(out float levelDB);
        [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
        [PreserveSig] int SetChannelVolumeLevel(uint channel, float levelDB, ref Guid context);
        [PreserveSig] int SetChannelVolumeLevelScalar(uint channel, float level, ref Guid context);
        [PreserveSig] int GetChannelVolumeLevel(uint channel, out float levelDB);
        [PreserveSig] int GetChannelVolumeLevelScalar(uint channel, out float level);
        [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid context);
        [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
    }
}
