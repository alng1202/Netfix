using System.Text;
using System.Windows;

namespace NetfixApp;

public static class Program
{
    /// `NetfixApp.exe` opens the app. `NetfixApp.exe --self-test <folder>` (used by the Windows GitHub workflow) shows
    /// nothing: it draws every screen with sample results into PNGs, runs a real `netfix check`, reads its report,
    /// writes self-test.txt in that folder, and exits 0 when everything worked.
    [STAThread]
    public static int Main(string[] args)
    {
        if (args.Length >= 1 && args[0] == "--self-test") return SelfTest(args.Length >= 2 ? args[1] : Path.Combine(Path.GetTempPath(), "netfix-self-test"));

        Theme.Load();
        var app = new Application { ShutdownMode = ShutdownMode.OnMainWindowClose };
        var window = new MainWindow();
        app.MainWindow = window;
        window.Show();
        return app.Run();
    }

    static int SelfTest(string folder)
    {
        Directory.CreateDirectory(folder);
        var log = new StringBuilder();
        var ok = true;
        void Check(string what, Action test)
        {
            try { test(); log.AppendLine("pass  " + what); }
            catch (Exception e) { ok = false; log.AppendLine("FAIL  " + what + ": " + e); }
        }

        var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        foreach (var dark in new[] { false, true })
        {
            Theme.Load(dark);
            var mode = dark ? "dark" : "light";
            var window = new MainWindow();
            Check($"start screen ({mode})", () => window.SaveSnapshot(Path.Combine(folder, $"netfix-start-{mode}.png"), 880, 680));
            Check($"custom scans ({mode})", () => { window.ShowScreen(MainWindow.Screen.CustomScans); window.SaveSnapshot(Path.Combine(folder, $"netfix-custom-{mode}.png"), 880, 760); });
            Check($"scanning ({mode})", () => { window.ShowScreen(MainWindow.Screen.Scanning); window.SaveSnapshot(Path.Combine(folder, $"netfix-scanning-{mode}.png"), 880, 560); });
            Check($"sample results ({mode})", () =>
            {
                window.ShowSample(Sample.Report(), "all", new[] { Sample.FixedIssue() });
                window.SaveSnapshot(Path.Combine(folder, $"netfix-demo-{mode}.png"), 880, 2000);
                if (window.FixAllPlan().Count != 3) throw new Exception($"Fix all plan has {window.FixAllPlan().Count} fixes, expected 3");
            });
            Check($"all good ({mode})", () =>
            {
                window.ShowSample(Sample.AllGood(), "network");
                window.SaveSnapshot(Path.Combine(folder, $"netfix-allgood-{mode}.png"), 880, 1100);
            });
            window.Close();
        }

        Check("recheck turns a gone problem into Fixed", () =>
        {
            Theme.Load(false);
            var window = new MainWindow();
            window.ShowSample(Sample.Report(), "all");
            var fresh = Sample.Report();
            fresh.Issues.RemoveAll(i => i.Code == "connection.weak_signal");
            window.ApplyRecheck(fresh);
            if (window.Report!.Issues.Any(i => i.Code == "connection.weak_signal")) throw new Exception("still listed");
        });

        Check("every fix the Windows command line lists is known", () =>
        {
            foreach (var id in new[] { "restart_wifi", "turn_wifi_on", "renew_address", "enable_network_service", "unmute_speakers", "quit_app", "resume_printer" })
                if (!FixRunner.Knows(id)) throw new Exception(id);
        });

        Check("netfix.exe is next to the app", () =>
        {
            if (NetfixCli.ExePath() == null) throw new Exception("netfix.exe not found");
        });

        Check("a real check runs and its report is read", () =>
        {
            // Off the UI thread: nothing is pumping its messages here, so awaiting on it would never resume.
            var report = Task.Run(() => NetfixCli.Check("all")).GetAwaiter().GetResult();
            log.AppendLine($"      status {report.Status}: {report.Summary}");
            log.AppendLine($"      {report.Issues.Count} issues, {report.Healthy.Count} working, {report.Skipped.Count} skipped, {report.Layers.Count} layers");
            foreach (var i in report.Issues) log.AppendLine($"      issue {i.Code}: {i.Title} [{string.Join(", ", i.FixIds)}]");
            if (report.Layers.Count != 4) throw new Exception($"expected 4 network layers, got {report.Layers.Count}");
            Theme.Load(false);
            var window = new MainWindow();
            window.ShowSample(report, "all");
            window.SaveSnapshot(Path.Combine(folder, "netfix-checkup.png"), 880, 1600);
        });

        app.Shutdown();
        log.AppendLine(ok ? "self-test passed" : "self-test FAILED");
        File.WriteAllText(Path.Combine(folder, "self-test.txt"), log.ToString());
        return ok ? 0 : 1;
    }
}

/// Sample results for the self-test's pictures.
static class Sample
{
    static Issue I(string code, string severity, int? layer, string title, string explanation, string[] steps, string[] fixIds, string[] fixes, string? tech = null) =>
        new(code, severity, layer, code.Split('.')[0], title, explanation, steps.ToList(), fixIds.ToList(), fixes.ToList(), tech);

    public static CheckReport Report()
    {
        var r = new CheckReport { Status = "issues", Summary = "4 things to look at (2 problems, 2 warnings)", Hostname = "SAMPLE-PC" };
        r.Issues.Add(I("sound.speakers_off", "problem", null, "Your sound is turned off",
                       "This computer's sound is muted or all the way down, so you can't hear anyone.",
                       new[] { "Click the speaker icon at the bottom right of your screen.", "Drag the volume up, or click the speaker to unmute it." },
                       new[] { "unmute_speakers" }, new[] { "Turn sound on" }, "Speakers (Realtek Audio): muted=true, volume=40%"));
        r.Issues.Add(I("processor.cpu_chrome", "problem", null, "chrome is using a lot of the processor",
                       "chrome is keeping the processor busy (180% of one core), so everything else slows down.",
                       new[] { "Save your work in chrome, then close it and open it again.", "Still slow? Restart the computer." },
                       new[] { "quit_app" }, new[] { "Quit chrome" }, "pid 4242, 180% CPU over 0.5 s"));
        r.Issues.Add(I("connection.weak_signal", "warning", 1, "Your Wi-Fi signal is weak",
                       "The signal from your router is weak (-78 dBm), so the connection is slow and drops out.",
                       new[] { "Move closer to your router (the Wi-Fi box).", "Or use a network cable.", "Still not working? Ask someone you trust with computers for help." },
                       new[] { "restart_wifi" }, new[] { "Restart Wi-Fi" }));
        r.Issues.Add(I("storage.storage", "warning", null, "This computer is almost full",
                       "Only 4 GB is free. The computer needs free space to run smoothly.",
                       new[] { "Empty the Recycle Bin.", "Delete big files you don't need, like old downloads.", "Still not working? Ask someone you trust with computers for help." },
                       Array.Empty<string>(), Array.Empty<string>(), "3.2% free on the system drive"));
        r.Healthy.Add(new("connection", "Connected"));
        r.Healthy.Add(new("router", "Your router is responding"));
        r.Healthy.Add(new("memory", "41% free"));
        r.Skipped.Add(new("wifi signal", "Windows only shares Wi-Fi details with apps that have Location turned on (Settings → Privacy & security → Location)."));
        AddLayers(r, "warning");
        return r;
    }

    public static Issue FixedIssue() => I("printers.printer_paused_home", "warning", null, "Home printer is paused",
                                          "Print jobs wait until the printer is turned back on.", Array.Empty<string>(),
                                          new[] { "resume_printer" }, new[] { "Resume printer" });

    public static CheckReport AllGood()
    {
        var r = new CheckReport { Status = "ok", Summary = "Nothing wrong found" };
        r.Healthy.Add(new("connection", "Connected"));
        r.Healthy.Add(new("router", "Your router is responding"));
        AddLayers(r, "pass");
        return r;
    }

    static void AddLayers(CheckReport r, string layer1)
    {
        r.Layers.Add(new(1, "Physical", layer1, "Wi-Fi signal"));
        r.Layers.Add(new(2, "Data Link", "pass", "Router ARP"));
        r.Layers.Add(new(3, "Network", "pass", "Router ping"));
        r.Layers.Add(new(4, "Transport", "pass", "TCP with router"));
        r.Findings.Add(new(1, "Wi-Fi (Wi-Fi)", "pass", "Link is active"));
        r.Findings.Add(new(1, "Wi-Fi signal", layer1, layer1 == "pass" ? "Strong · -55 dBm" : "Weak · -78 dBm"));
        r.Findings.Add(new(2, "Router ARP", "pass", "192.168.1.1 is at aa:bb:cc:dd:ee:ff"));
        r.Findings.Add(new(3, "IP address", "pass", "192.168.1.23/24 on Wi-Fi"));
        r.Findings.Add(new(3, "Router ping", "pass", "192.168.1.1 answered in 3 ms"));
        r.Findings.Add(new(4, "TCP with router", "pass", "Connections to 192.168.1.1 work"));
    }
}
