using System.ComponentModel;
using System.Diagnostics;
using System.Text;

namespace NetfixApp;

public sealed record RunResult(int ExitCode, string Output, string Error);

/// Runs programs without showing a console window.
public static class Shell
{
    public static async Task<RunResult> Run(string file, string arguments, int timeoutSeconds = 120)
    {
        var psi = new ProcessStartInfo(file, arguments)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
        };
        using var p = Process.Start(psi) ?? throw new InvalidOperationException($"Couldn't start {file}.");
        var output = p.StandardOutput.ReadToEndAsync();
        var error = p.StandardError.ReadToEndAsync();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(timeoutSeconds));
        try { await p.WaitForExitAsync(cts.Token); }
        catch (OperationCanceledException)
        {
            try { p.Kill(entireProcessTree: true); } catch { }
            throw new TimeoutException($"{Path.GetFileName(file)} took longer than {timeoutSeconds} seconds.");
        }
        return new RunResult(p.ExitCode, await output, await error);
    }

    static string Encode(string script) => Convert.ToBase64String(Encoding.Unicode.GetBytes(script));

    /// Windows PowerShell 5.1, which every Windows 10/11 PC has. The script should `exit 0` when it worked.
    public static Task<RunResult> PowerShell(string script, int timeoutSeconds = 60) =>
        Run("powershell.exe", $"-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand {Encode(script)}", timeoutSeconds);

    /// Runs a PowerShell script as administrator: Windows asks the user (UAC) first. Returns null when they said no.
    public static async Task<int?> PowerShellAsAdmin(string script, int timeoutSeconds = 120)
    {
        var wrapped = "$ErrorActionPreference = 'Stop'\ntry {\n" + script + "\nexit 0\n} catch { exit 1 }";
        var psi = new ProcessStartInfo("powershell.exe",
                                       $"-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand {Encode(wrapped)}")
        {
            UseShellExecute = true,
            Verb = "runas",
            WindowStyle = ProcessWindowStyle.Hidden,
        };
        Process? p;
        try { p = Process.Start(psi); }
        catch (Win32Exception e) when (e.NativeErrorCode == 1223) { return null; }   // ERROR_CANCELLED: the user said no
        if (p == null) return 1;
        using (p)
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(timeoutSeconds));
            try { await p.WaitForExitAsync(cts.Token); }
            catch (OperationCanceledException) { return 1; }
            return p.ExitCode;
        }
    }

    /// Text for inside a single-quoted PowerShell string.
    public static string Quote(string s) => "'" + s.Replace("'", "''") + "'";
}

/// netfix.exe, the Windows command line: every check the app shows comes from it.
public static class NetfixCli
{
    public static string? ExePath()
    {
        var here = Path.Combine(AppContext.BaseDirectory, "netfix.exe");
        if (File.Exists(here)) return here;
        foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries))
        {
            try
            {
                var p = Path.Combine(dir.Trim(), "netfix.exe");
                if (File.Exists(p)) return p;
            }
            catch { }
        }
        return null;
    }

    static string Exe() => ExePath() ?? throw new FileNotFoundException(
        "Netfix's checks (netfix.exe) are missing. Install Netfix again, or ask someone you trust with computers for help.");

    /// `netfix check --scope <scope>`: all, network, performance, hardware or sound.
    public static async Task<CheckReport> Check(string scope)
    {
        var r = await Shell.Run(Exe(), $"check --scope {scope} --print json --quiet", timeoutSeconds: 180);
        // 0 nothing wrong, 1 problems found, 3 some checks skipped: all give a report.
        if (r.ExitCode is not (0 or 1 or 3) && !r.Output.TrimStart().StartsWith("{"))
            throw new InvalidOperationException($"The check didn't finish (code {r.ExitCode}). {r.Error.Trim()}".Trim());
        return CheckReport.Parse(r.Output);
    }

    /// The report as text, for the diagnostic report file.
    public static async Task<string> Text(string arguments)
    {
        var r = await Shell.Run(Exe(), arguments + " --print txt --quiet", timeoutSeconds: 180);
        return r.Output.TrimEnd();
    }
}
