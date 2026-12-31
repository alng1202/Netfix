using System.Text.Json;

namespace NetfixApp;

/// A problem netfix.exe found, from the report's `issues` list (CLI/docs/CLI-Convention.md, schema netfix/2).
public sealed record Issue(string Code, string Severity, int? Layer, string Topic, string Title, string Explanation,
                           List<string> Steps, List<string> FixIds, List<string> FixNames, string? Technical)
{
    public bool IsProblem => Severity == "problem";
    /// The fixes the app can run, paired with their button names.
    public IEnumerable<(string Id, string Name)> Fixes =>
        FixIds.Select((id, i) => (id, i < FixNames.Count ? FixNames[i] : id)).Where(f => FixRunner.Knows(f.id));
}

public sealed record HealthyItem(string Topic, string Detail);
public sealed record SkippedItem(string Check, string Reason);
public sealed record LayerRow(int Layer, string Name, string Status, string Summary);
public sealed record LayerFinding(int Layer, string Title, string Status, string Detail);

/// What one `netfix check --print json` run found.
public sealed class CheckReport
{
    public string Status = "ok";
    public string Summary = "";
    public string Hostname = "";
    public List<Issue> Issues = new();
    public List<HealthyItem> Healthy = new();
    public List<SkippedItem> Skipped = new();
    public List<string> Errors = new();
    public List<LayerRow> Layers = new();
    public List<LayerFinding> Findings = new();

    public static CheckReport Parse(string json)
    {
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        if (Str(root, "schema") is not { } schema || !schema.StartsWith("netfix/"))
            throw new FormatException("netfix.exe didn't return a Netfix report.");
        var r = new CheckReport
        {
            Status = Str(root, "status") ?? "ok",
            Summary = Str(root, "summary") ?? "",
            Hostname = Str(root, "hostname") ?? "",
        };
        foreach (var e in Items(root, "issues"))
        {
            r.Issues.Add(new Issue(Str(e, "code") ?? "", Str(e, "severity") ?? "warning", Int(e, "layer"), Str(e, "topic") ?? "",
                                   Str(e, "title") ?? "", Str(e, "explanation") ?? "", List(e, "steps"), List(e, "fix_ids"),
                                   List(e, "fixes"), Str(e, "technical")));
        }
        foreach (var e in Items(root, "healthy")) r.Healthy.Add(new HealthyItem(Str(e, "topic") ?? "", Str(e, "detail") ?? ""));
        foreach (var e in Items(root, "skipped")) r.Skipped.Add(new SkippedItem(Str(e, "check") ?? "", Str(e, "reason") ?? ""));
        foreach (var e in Items(root, "errors")) r.Errors.Add(Str(e, "message") ?? e.ToString());
        if (root.TryGetProperty("sections", out var sections))
        {
            foreach (var e in Items(sections, "layers"))
                r.Layers.Add(new LayerRow(Int(e, "layer") ?? 0, Str(e, "name") ?? "", Str(e, "status") ?? "", Str(e, "summary") ?? ""));
            foreach (var e in Items(sections, "layer_findings"))
                r.Findings.Add(new LayerFinding(Int(e, "layer") ?? 0, Str(e, "title") ?? "", Str(e, "status") ?? "", Str(e, "detail") ?? ""));
        }
        // Problems first, then warnings; within each, bottom-up (lower layers first), as on the Mac.
        r.Issues = r.Issues.OrderBy(i => i.IsProblem ? 0 : 1).ThenBy(i => i.Layer ?? 0).ToList();
        return r;
    }

    /// A list (`[...]`) under `name`; an empty list is written as `{"count": 0}`, which gives nothing.
    static IEnumerable<JsonElement> Items(JsonElement e, string name) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Array
            ? v.EnumerateArray().ToList() : Enumerable.Empty<JsonElement>();

    /// Text, or null for `null` and `"n/a"`.
    static string? Str(JsonElement e, string name)
    {
        if (e.ValueKind != JsonValueKind.Object || !e.TryGetProperty(name, out var v)) return null;
        return v.ValueKind switch
        {
            JsonValueKind.String => v.GetString() is { } s && s != "n/a" ? s : null,
            JsonValueKind.Number => v.GetRawText(),
            JsonValueKind.True => "yes",
            JsonValueKind.False => "no",
            _ => null,
        };
    }

    static int? Int(JsonElement e, string name)
    {
        if (e.ValueKind != JsonValueKind.Object || !e.TryGetProperty(name, out var v)) return null;
        if (v.ValueKind == JsonValueKind.Number && v.TryGetInt32(out var i)) return i;
        if (v.ValueKind == JsonValueKind.String && int.TryParse(v.GetString(), out var j)) return j;
        return null;
    }

    static List<string> List(JsonElement e, string name)
    {
        if (e.ValueKind != JsonValueKind.Object || !e.TryGetProperty(name, out var v) || v.ValueKind != JsonValueKind.Array) return new();
        return v.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!).ToList();
    }
}
