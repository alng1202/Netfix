using System.Text;

namespace NetfixApp;

/// "Create a diagnostic report": one text file on the Desktop for the user to include with a support request.
/// The device first, then what the full check found, then the network details. Everything is read on this PC.
public static class DiagnosticReport
{
    public static async Task<string> Create()
    {
        var check = await NetfixCli.Check("all");
        var device = await NetfixCli.Text("device-info");
        var checkText = await NetfixCli.Text("check");
        var network = await NetfixCli.Text("network-info");

        var text = new StringBuilder();
        text.AppendLine($"Netfix diagnostic report · {DateTime.Now:yyyy-MM-dd HH:mm} · {Environment.MachineName}");
        text.AppendLine($"Summary: {(check.Issues.Count == 0 ? "nothing wrong found" : string.Join("; ", check.Issues.Select(i => i.Title)))}");
        text.AppendLine();
        text.AppendLine("==== This PC ====");
        text.AppendLine(device);
        text.AppendLine();
        text.AppendLine("==== Full check ====");
        text.AppendLine(checkText);
        text.AppendLine();
        text.AppendLine("==== Network ====");
        text.AppendLine(network);

        var desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
        var path = Path.Combine(desktop, $"Netfix report {DateTime.Now:yyyy-MM-dd HHmm}.txt");
        await File.WriteAllTextAsync(path, text.ToString(), new UTF8Encoding(false));
        return path;
    }
}
