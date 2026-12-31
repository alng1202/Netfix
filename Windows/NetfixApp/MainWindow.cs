using System.Diagnostics;
using System.Net.NetworkInformation;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using static NetfixApp.Theme;

namespace NetfixApp;

/// The one window: Check My Device (start), Custom scans, the scan in progress, and the results with one-click fixes.
/// Results stay live: a few seconds after a fix works, when the connection comes or goes, and when Netfix becomes
/// active again (at most every 15 s), the scan quietly runs again and gone problems turn into green "Fixed" rows.
public sealed class MainWindow : Window
{
    public enum Screen { Start, CustomScans, Scanning, Results, Failed }

    public static readonly (string Scope, string Title, string Detail)[] CustomScans =
    {
        ("performance", "Performance", "Is something slowing this PC down? Apps hogging the processor or memory."),
        ("network", "Network", "Wi-Fi, network cable, router and your local network."),
        ("hardware", "Hardware", "Storage, temperature, restarts and printers."),
        ("sound", "Sound & Bluetooth", "Speakers, sound and Bluetooth."),
    };

    public Screen Current { get; private set; } = Screen.Start;
    public CheckReport? Report { get; private set; }
    string scope = "all";
    bool fromCustomScans;
    string failure = "";
    readonly List<Issue> resolved = new();
    readonly Dictionary<string, FixResult> fixResults = new();   // by issue code
    readonly HashSet<string> fixing = new();
    bool fixingAll, rechecking, reportBusy;
    string? reportMessage;
    DateTime lastCheck = DateTime.MinValue;
    int generation;
    Screen? lastRendered;

    readonly Grid root = new();
    readonly ScrollViewer scroller = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    readonly StackPanel body = new() { Margin = new Thickness(32, 8, 32, 32), MaxWidth = 760 };
    readonly DockPanel toolbar = new() { Margin = new Thickness(16, 12, 16, 4), LastChildFill = false };

    public MainWindow()
    {
        Title = "Netfix";
        Width = 880;
        Height = 720;
        MinWidth = 640;
        MinHeight = 520;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        try { Icon = BitmapFrame.Create(new Uri("pack://application:,,,/Netfix.png")); } catch { }
        FontFamily = new FontFamily("Segoe UI Variable Text, Segoe UI");
        Background = Theme.Background;
        root.Background = Theme.Background;
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        Grid.SetRow(toolbar, 0);
        scroller.Content = body;
        Grid.SetRow(scroller, 1);
        root.Children.Add(toolbar);
        root.Children.Add(scroller);
        Content = root;

        SourceInitialized += (_, _) => StyleTitleBar(this);
        Activated += (_, _) => { if (DateTime.Now - lastCheck > TimeSpan.FromSeconds(15)) _ = Recheck(); };
        NetworkChange.NetworkAvailabilityChanged += (_, _) => Dispatcher.InvokeAsync(() => { Render(); _ = Recheck(); });
        PreviewKeyDown += OnKey;
        Render();
    }

    void OnKey(object sender, KeyEventArgs e)
    {
        var mods = Keyboard.Modifiers;
        if (e.Key == Key.H && mods == (ModifierKeys.Control | ModifierKeys.Shift)) { GoHome(); e.Handled = true; }
        else if ((e.Key == Key.Left && mods == ModifierKeys.Alt) || (e.Key == Key.OemOpenBrackets && mods == ModifierKeys.Control)) { GoBack(); e.Handled = true; }
        else if (e.Key == Key.F5 && Current == Screen.Results) { _ = Scan(scope, fromCustomScans); e.Handled = true; }
    }

    // MARK: - Navigation and scans

    public void GoHome()
    {
        generation++;
        Report = null;
        resolved.Clear();
        fixResults.Clear();
        reportMessage = null;
        Current = Screen.Start;
        Render();
    }

    void GoBack()
    {
        if (Current == Screen.Results && fromCustomScans) ShowCustomScans();
        else if (Current is Screen.CustomScans or Screen.Results or Screen.Failed) GoHome();
    }

    void ShowCustomScans()
    {
        generation++;
        Report = null;
        Current = Screen.CustomScans;
        Render();
    }

    public async Task Scan(string scope, bool fromCustom)
    {
        if (Current == Screen.Scanning) return;
        var run = ++generation;
        this.scope = scope;
        fromCustomScans = fromCustom;
        resolved.Clear();
        fixResults.Clear();
        reportMessage = null;
        Current = Screen.Scanning;
        Render();
        try
        {
            var report = await NetfixCli.Check(scope);
            if (run != generation) return;
            Report = report;
            Current = Screen.Results;
        }
        catch (Exception e)
        {
            if (run != generation) return;
            failure = e.Message;
            Current = Screen.Failed;
        }
        lastCheck = DateTime.Now;
        Render();
    }

    /// Runs the same scan again without leaving the results, and turns problems that went away into "Fixed" rows.
    async Task Recheck()
    {
        if (Current != Screen.Results || Report == null || rechecking || fixing.Count > 0 || fixingAll) return;
        var run = generation;
        rechecking = true;
        lastCheck = DateTime.Now;
        Render();
        try
        {
            var fresh = await NetfixCli.Check(scope);
            if (run == generation && Report != null) ApplyRecheck(fresh);
        }
        catch { }
        finally
        {
            rechecking = false;
            lastCheck = DateTime.Now;
            if (run == generation) Render();
        }
    }

    public void ApplyRecheck(CheckReport fresh)
    {
        var now = fresh.Issues.Select(i => i.Code).ToHashSet();
        foreach (var old in Report?.Issues ?? new())
        {
            if (!now.Contains(old.Code) && resolved.All(r => r.Code != old.Code)) resolved.Add(old);
        }
        resolved.RemoveAll(r => now.Contains(r.Code));
        foreach (var code in fixResults.Keys.ToList())
        {
            if (!now.Contains(code)) fixResults.Remove(code);
            else if (fixResults[code].Ok) fixResults[code] = new FixResult(false, "It's still there after the fix. Follow the steps below.");
        }
        Report = fresh;
    }

    async Task RunFix(Issue issue, string id, string name)
    {
        if (FixRunner.Confirmation(id, issue) is { } question &&
            MessageBox.Show(this, question, name, MessageBoxButton.OKCancel, MessageBoxImage.Question) != MessageBoxResult.OK) return;
        var run = generation;
        fixing.Add(issue.Code);
        fixResults.Remove(issue.Code);
        Render();
        var result = await FixRunner.Run(id, issue);
        fixing.Remove(issue.Code);
        if (run != generation) return;
        fixResults[issue.Code] = result;
        Render();
        if (result.Ok)
        {
            await Task.Delay(TimeSpan.FromSeconds(3));
            if (run == generation) await Recheck();
        }
    }

    /// Each problem's first one-click fix, each fix once.
    public List<(Issue Issue, string Id, string Name)> FixAllPlan()
    {
        var plan = new List<(Issue Issue, string Id, string Name)>();
        foreach (var issue in Report?.Issues ?? new())
        {
            var fixes = issue.Fixes.ToList();
            if (fixes.Count == 0) continue;
            var (id, name) = fixes[0];
            if (plan.Any(p => p.Id == id) || (fixResults.TryGetValue(issue.Code, out var r) && r.Ok)) continue;
            plan.Add((issue, id, name));
        }
        return plan;
    }

    async Task FixAll()
    {
        var plan = FixAllPlan();
        var text = "Netfix will:\n" + string.Join("\n", plan.Select(p => "•  " + p.Name)) +
                   (plan.Any(p => p.Id == "quit_app") ? "\n\nSave your work first in any app Netfix closes." : "") +
                   (plan.Any(p => p.Id is "renew_address" or "restart_wifi") ? "\n\nYou may be offline for a few seconds." : "");
        if (MessageBox.Show(this, text, "Fix all", MessageBoxButton.OKCancel, MessageBoxImage.Question) != MessageBoxResult.OK) return;
        var run = generation;
        fixingAll = true;
        foreach (var (issue, id, _) in plan)
        {
            fixing.Add(issue.Code);
            Render();
            var result = await FixRunner.Run(id, issue);
            fixing.Remove(issue.Code);
            if (run != generation) { fixingAll = false; return; }
            fixResults[issue.Code] = result;
        }
        fixingAll = false;
        Render();
        await Task.Delay(TimeSpan.FromSeconds(3));
        if (run == generation) await Recheck();
    }

    async Task CreateReport()
    {
        reportBusy = true;
        reportMessage = null;
        Render();
        try
        {
            var path = await DiagnosticReport.Create();
            reportMessage = $"Saved on your Desktop as \"{System.IO.Path.GetFileName(path)}\". Include it when you ask for help.";
            Process.Start("explorer.exe", $"/select,\"{path}\"");
        }
        catch (Exception e)
        {
            reportMessage = "Netfix couldn't create the report. " + e.Message;
        }
        reportBusy = false;
        Render();
    }

    // MARK: - Drawing

    public void Render()
    {
        RenderToolbar();
        body.Children.Clear();
        switch (Current)
        {
            case Screen.Start: RenderStart(); break;
            case Screen.CustomScans: RenderCustomScans(); break;
            case Screen.Scanning: RenderScanning(); break;
            case Screen.Results: RenderResults(); break;
            case Screen.Failed: RenderFailed(); break;
        }
        if (lastRendered != Current) scroller.ScrollToTop();
        lastRendered = Current;
    }

    void RenderToolbar()
    {
        toolbar.Children.Clear();
        if (Current != Screen.Start)
        {
            var home = MakeButton("⌂  Home", GoHome);
            home.ToolTip = "Back to the start (Ctrl+Shift+H)";
            toolbar.Children.Add(home);
        }
        if (Current == Screen.Results && fromCustomScans)
        {
            var back = MakeButton("‹  Custom scans", ShowCustomScans);
            back.ToolTip = "Back to the scan list (Alt+Left)";
            toolbar.Children.Add(back);
        }
        var online = NetworkInterface.GetIsNetworkAvailable();
        var status = new TextBlock
        {
            Text = (online ? "●  Connected" : "●  Not connected"),
            Foreground = online ? Good : Bad,
            FontSize = 13,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 4, 8),
        };
        DockPanel.SetDock(status, Dock.Right);
        toolbar.Children.Add(status);
    }

    void RenderStart()
    {
        var center = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 24, 0, 0) };
        try
        {
            center.Children.Add(new Image
            {
                Source = new BitmapImage(new Uri("pack://application:,,,/Netfix.png")),
                Width = 112, Height = 112, Margin = new Thickness(0, 0, 0, 16),
            });
        }
        catch { }
        var title = Txt("Check My Device", 30, true, bottom: 8);
        title.HorizontalAlignment = HorizontalAlignment.Center;
        var sub = Txt("Netfix finds out why your internet or this PC isn't working properly, and fixes it.", 15, color: Subtle, bottom: 28);
        sub.TextAlignment = TextAlignment.Center;
        sub.MaxWidth = 460;
        var button = MakeButton("Check My Device", () => _ = Scan("all", false), primary: true, large: true);
        button.HorizontalAlignment = HorizontalAlignment.Center;
        button.Margin = new Thickness(0, 0, 0, 16);
        var custom = MakeLink("Custom scans  ›", ShowCustomScans, 15);
        custom.HorizontalAlignment = HorizontalAlignment.Center;
        var note = Txt("Checks this PC, your Wi-Fi or cable, your router, printers and sound. Takes about a minute.", 13, color: Subtle);
        note.TextAlignment = TextAlignment.Center;
        note.Margin = new Thickness(0, 28, 0, 0);
        foreach (var e in new UIElement[] { title, sub, button, custom, note }) center.Children.Add(e);
        body.Children.Add(center);
    }

    void RenderCustomScans()
    {
        body.Children.Add(Txt("Custom scans", 26, true, bottom: 4));
        body.Children.Add(Txt("Quicker scans of one thing.", 15, color: Subtle, bottom: 16));
        foreach (var (s, title, detail) in CustomScans)
        {
            var grid = new DockPanel();
            var go = MakeButton("Scan", () => _ = Scan(s, true), primary: true);
            go.Margin = new Thickness(12, 0, 0, 0);
            go.VerticalAlignment = VerticalAlignment.Center;
            DockPanel.SetDock(go, Dock.Right);
            grid.Children.Add(go);
            var text = new StackPanel();
            text.Children.Add(Txt(title, 16, true, bottom: 2));
            text.Children.Add(Txt(detail, 14, color: Subtle));
            grid.Children.Add(text);
            body.Children.Add(CardBox(grid));
        }
        RenderHelp();
    }

    void RenderScanning()
    {
        var center = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 80, 0, 0), Width = 380 };
        var what = scope switch
        {
            "performance" => "Checking the processor and memory…",
            "network" => "Checking your Wi-Fi, router and network…",
            "hardware" => "Checking storage, temperature and printers…",
            "sound" => "Checking sound and Bluetooth…",
            _ => "Checking this PC, your connection, printers and sound…",
        };
        var title = Txt(what, 18, true, bottom: 16);
        title.TextAlignment = TextAlignment.Center;
        center.Children.Add(title);
        // The only animation in the app, and only while a check runs.
        center.Children.Add(new ProgressBar
        {
            IsIndeterminate = SystemParameters.ClientAreaAnimation,   // off when Windows animations are turned off
            Height = 6, Foreground = Accent, Background = Secondary, BorderThickness = new Thickness(0),
        });
        var note = Txt("This takes up to a minute.", 13, color: Subtle);
        note.TextAlignment = TextAlignment.Center;
        note.Margin = new Thickness(0, 12, 0, 0);
        center.Children.Add(note);
        body.Children.Add(center);
    }

    void RenderFailed()
    {
        body.Children.Add(Txt("The check didn't finish", 24, true, bottom: 8));
        body.Children.Add(Txt(failure, 15, color: Subtle, bottom: 16));
        body.Children.Add(Row(MakeButton("Try again", () => _ = Scan(scope, fromCustomScans), primary: true)));
    }

    void RenderResults()
    {
        var report = Report!;
        var issues = report.Issues;
        var problems = issues.Count(i => i.IsProblem);
        string headline = issues.Count switch
        {
            0 when resolved.Count > 0 => "Everything is fixed",
            0 => "Everything looks good",
            1 => problems == 1 ? "Netfix found 1 problem" : "Netfix found 1 thing to look at",
            _ => problems > 0 ? $"Netfix found {issues.Count} problems" : $"Netfix found {issues.Count} things to look at",
        };
        body.Children.Add(Txt(headline, 26, true, issues.Count == 0 ? Good : Text, bottom: 4));
        var sub = issues.Count == 0
            ? (ScopeTitle() + " checked. Nothing needs fixing.")
            : "Click a fix and Netfix does it for you, or follow the steps.";
        body.Children.Add(Txt(sub, 15, color: Subtle, bottom: 8));
        if (rechecking) body.Children.Add(Txt("Checking again…", 13, color: Subtle, bottom: 4));

        var plan = FixAllPlan();
        if (plan.Count >= 2)
        {
            var all = MakeButton(fixingAll ? "Fixing…" : $"Fix all ({plan.Count})", () => _ = FixAll(), primary: true, enabled: !fixingAll && fixing.Count == 0);
            all.Margin = new Thickness(0, 4, 0, 12);
            body.Children.Add(all);
        }
        else
        {
            body.Children.Add(new Border { Height = 8 });
        }

        foreach (var issue in issues) body.Children.Add(IssueCard(issue));

        foreach (var gone in resolved)
        {
            var row = Txt("✓  Fixed: " + gone.Title, 15, true, Good);
            body.Children.Add(CardBox(row, background: GoodSoft));
        }

        if (report.Healthy.Count > 0)
        {
            body.Children.Add(Txt("Working", 17, true, bottom: 6).WithTop(12));
            var list = new StackPanel();
            foreach (var h in report.Healthy)
            {
                var line = new TextBlock { TextWrapping = TextWrapping.Wrap, FontSize = 14, Margin = new Thickness(0, 0, 0, 4) };
                line.Inlines.Add(new System.Windows.Documents.Run("✓  ") { Foreground = Good, FontWeight = FontWeights.SemiBold });
                line.Inlines.Add(new System.Windows.Documents.Run(TopicName(h.Topic) + ": ") { Foreground = Theme.Text, FontWeight = FontWeights.SemiBold });
                line.Inlines.Add(new System.Windows.Documents.Run(h.Detail) { Foreground = Theme.Text });
                list.Children.Add(line);
            }
            body.Children.Add(CardBox(list));
        }

        if (report.Skipped.Count > 0)
        {
            body.Children.Add(Txt("Not checked", 17, true, bottom: 6).WithTop(12));
            var list = new StackPanel();
            foreach (var s in report.Skipped)
            {
                list.Children.Add(Txt($"{Capitalized(s.Check)}: {s.Reason}", 14, color: Subtle, bottom: 4));
                if (s.Reason.Contains("Location"))
                    list.Children.Add(Row(MakeButton("Open Location settings", () => OpenUri("ms-settings:privacy-location"))));
            }
            body.Children.Add(CardBox(list));
        }

        if (report.Layers.Count > 0) body.Children.Add(Disclosure("Network details", NetworkDetails(report), top: 8));

        var again = MakeButton("Check again", () => _ = Scan(scope, fromCustomScans));
        again.ToolTip = "F5";
        again.Margin = new Thickness(0, 16, 8, 8);
        body.Children.Add(again);
        if (scope == "all" || issues.Count == 0) RenderHelp();
    }

    string ScopeTitle() => scope switch
    {
        "performance" => "The processor and memory were",
        "network" => "Your connection and network were",
        "hardware" => "Storage, temperature and printers were",
        "sound" => "Sound and Bluetooth were",
        _ => "This PC and its connection were",
    };

    UIElement IssueCard(Issue issue)
    {
        var panel = new StackPanel();
        panel.Children.Add(Txt(issue.Title, 17, true, bottom: 4));
        panel.Children.Add(Txt(issue.Explanation, 14, color: Subtle, bottom: 10));

        var fixes = issue.Fixes.ToList();
        var busy = fixing.Contains(issue.Code);
        fixResults.TryGetValue(issue.Code, out var result);
        if (fixes.Count > 0)
        {
            var row = new WrapPanel();
            var first = true;
            foreach (var (id, name) in fixes)
            {
                var label = busy && first ? "Fixing…" : name;
                row.Children.Add(MakeButton(label, () => _ = RunFix(issue, id, name), primary: first, enabled: !busy && !fixingAll));
                first = false;
            }
            panel.Children.Add(row);
        }
        if (result != null) panel.Children.Add(Txt((result.Ok ? "✓  " : "") + result.Message, 14, result.Ok, result.Ok ? Good : Bad, bottom: 4));

        if (issue.Steps.Count > 0)
        {
            if (fixes.Count == 0)
            {
                panel.Children.Add(Txt("What to do", 14, true, bottom: 4));
                panel.Children.Add(Steps(issue.Steps));
            }
            else
            {
                panel.Children.Add(Disclosure("Do it yourself", Steps(issue.Steps), open: result is { Ok: false }));
            }
        }
        if (issue.Technical != null)
        {
            var tech = Txt(issue.Technical, 12, color: Subtle);
            tech.FontFamily = new FontFamily("Cascadia Mono, Consolas");
            panel.Children.Add(Disclosure("Details", tech));
        }
        return CardBox(panel, issue.IsProblem ? Bad : Warn);
    }

    static UIElement NetworkDetails(CheckReport report)
    {
        var panel = new StackPanel { Margin = new Thickness(0, 4, 0, 0) };
        foreach (var layer in report.Layers.OrderBy(l => l.Layer))
        {
            var box = new StackPanel();
            var head = new TextBlock { TextWrapping = TextWrapping.Wrap, FontSize = 14, Margin = new Thickness(0, 0, 0, 4) };
            head.Inlines.Add(new System.Windows.Documents.Run($"Layer {layer.Layer} · {layer.Name}  ") { FontWeight = FontWeights.SemiBold, Foreground = Theme.Text });
            head.Inlines.Add(new System.Windows.Documents.Run(layer.Status) { Foreground = StatusColor(layer.Status) });
            box.Children.Add(head);
            foreach (var f in report.Findings.Where(f => f.Layer == layer.Layer))
            {
                var line = new TextBlock { TextWrapping = TextWrapping.Wrap, FontSize = 13, Margin = new Thickness(12, 0, 0, 2) };
                line.Inlines.Add(new System.Windows.Documents.Run("● ") { Foreground = StatusColor(f.Status) });
                line.Inlines.Add(new System.Windows.Documents.Run(f.Title + ": ") { Foreground = Theme.Text });
                line.Inlines.Add(new System.Windows.Documents.Run(f.Detail) { Foreground = Subtle });
                box.Children.Add(line);
            }
            panel.Children.Add(CardBox(box));
        }
        return panel;
    }

    void RenderHelp()
    {
        var panel = new StackPanel();
        panel.Children.Add(Txt("Still need help?", 16, true, bottom: 2));
        panel.Children.Add(Txt("Create a diagnostic report and include it when you ask someone you trust with computers for help.", 14, color: Subtle, bottom: 10));
        panel.Children.Add(Row(MakeButton(reportBusy ? "Creating the report…" : "Create a diagnostic report", () => _ = CreateReport(), enabled: !reportBusy)));
        if (reportMessage != null) panel.Children.Add(Txt(reportMessage, 13, color: Subtle));
        var card = CardBox(panel);
        card.Margin = new Thickness(0, 20, 0, 0);
        body.Children.Add(card);
    }

    static void OpenUri(string uri)
    {
        try { Process.Start(new ProcessStartInfo(uri) { UseShellExecute = true }); } catch { }
    }

    static string TopicName(string topic) => topic switch
    {
        "connection" => "Connection",
        "router" => "Router",
        "processor" => "Processor",
        "memory" => "Memory",
        "storage" => "Storage",
        "temperature" => "Temperature",
        "upkeep" => "Restarts",
        "printers" => "Printers",
        "sound" => "Sound",
        "bluetooth" => "Bluetooth",
        "websites" => "Website finder",
        _ => Capitalized(topic),
    };

    static string Capitalized(string s) => s.Length == 0 ? s : char.ToUpper(s[0]) + s[1..];

    /// The whole window as a picture, without showing it (for the self-test's screenshots).
    public void SaveSnapshot(string path, double width, double height)
    {
        root.Measure(new Size(width, height));
        root.Arrange(new Rect(0, 0, width, height));
        root.UpdateLayout();
        var bitmap = new RenderTargetBitmap((int)width, (int)height, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(root);
        var png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(bitmap));
        using var file = File.Create(path);
        png.Save(file);
    }

    /// For the self-test: show sample results without running a check.
    public void ShowSample(CheckReport sample, string sampleScope, IEnumerable<Issue>? fixedIssues = null)
    {
        scope = sampleScope;
        Report = sample;
        resolved.Clear();
        resolved.AddRange(fixedIssues ?? Enumerable.Empty<Issue>());
        Current = Screen.Results;
        Render();
    }

    public void ShowScreen(Screen screen)
    {
        Current = screen;
        Render();
    }
}

static class TextBlockExtensions
{
    public static TextBlock WithTop(this TextBlock t, double top)
    {
        t.Margin = new Thickness(t.Margin.Left, top, t.Margin.Right, t.Margin.Bottom);
        return t;
    }
}
