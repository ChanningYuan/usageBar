using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace UsageBar;

internal readonly record struct Amount(long Input, long Output, long Cached = 0, long Written = 0)
{
    [JsonIgnore] public long Total => Input + Output;
    public Amount Max(Amount b) => new(Math.Max(Input,b.Input), Math.Max(Output,b.Output), Math.Max(Cached,b.Cached));
    public Amount Minus(Amount b) => new(Math.Max(0,Input-b.Input), Math.Max(0,Output-b.Output), Math.Max(0,Cached-b.Cached));
    public static Amount operator +(Amount a, Amount b) =>
        new(a.Input + b.Input, a.Output + b.Output, a.Cached + b.Cached,a.Written + b.Written);
}

internal record Call(DateTimeOffset Time, string Model, Amount Usage,
    string? Request = null, Amount? Last = null, string? Session = null, string? Origin = null);
internal record Log(string Provider, string Kind, string Stamp, string Session, List<Call> Calls,
    string? Parent = null, int Invalid = 0);
internal record Item(string Provider, string Session, DateOnly Day, string Model, Amount Usage, string? Origin = null);

internal static class Fields
{
    public static string Hash(string s) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(s)))[..32];
    public static JsonElement Get(this JsonElement j, string key) =>
        j.ValueKind == JsonValueKind.Object && j.TryGetProperty(key, out var v) ? v : default;
    public static string? Str(this JsonElement j, string key) =>
        j.Get(key) is { ValueKind: JsonValueKind.String } v && !string.IsNullOrWhiteSpace(v.GetString()) ? v.GetString() : null;
    public static long N(this JsonElement j, string key) =>
        j.Get(key) is { ValueKind: JsonValueKind.Number } v && v.TryGetInt64(out var n) && n is >= 0 and < 1_000_000_000_000_000 ? n : 0;
    public static DateTimeOffset? Time(this JsonElement j, string key = "timestamp")
    {
        if (j.N(key) is > 0 and < 253402300800000L) return DateTimeOffset.FromUnixTimeMilliseconds(j.N(key));
        return DateTimeOffset.TryParse(j.Str(key), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal,
            out var time) ? time : null;
    }

    public static string Model(string? text) => string.IsNullOrWhiteSpace(text) ? "未知模型" :
        new string(text.Where(c => !char.IsControl(c)).Take(100).ToArray());
}

internal static class Accounting
{
    public static readonly string[] Providers = ["Claude Code", "Codex", "OpenCode", "Qoder CLI",
        "Antigravity", "Pi", "DeepSeek Harness"];

    // The main view and every breakdown are projections of the same persisted records.
    public static List<Item> Resolve(IEnumerable<Log> source)
    {
        var logs = source.ToList();
        var rows = new List<Item>();
        var qoder = logs.Where(l => l.Kind == "qoder").Select(l => l.Session).ToHashSet();
        var databases = logs.Where(l => l.Kind == "agy-db" && l.Calls.Count > 0).Select(l => l.Session).ToHashSet();
        var seen = new HashSet<string>();
        var peaks = logs.Where(l => l.Kind == "codex").GroupBy(l => l.Session)
            .ToDictionary(g => g.Key, g => g.SelectMany(l => l.Calls).Aggregate(default(Amount), (a,c) => a.Max(c.Usage)));
        foreach (var log in logs.OrderBy(l => l.Kind == "segments"))
        {
            if (log.Kind == "segments" && !qoder.Contains(log.Session)) continue;
            if (log.Kind == "agy-text" && databases.Contains(log.Session)) continue;
            IEnumerable<Call> calls = log.Kind == "codex"
                ? Deltas(log.Calls, peaks.GetValueOrDefault(log.Parent ?? "")) : log.Calls;
            foreach (var c in calls)
            {
                if (c.Request != null && !seen.Add(log.Provider + "|" + c.Request)) continue;
                if (c.Usage.Total <= 0) continue;
                rows.Add(new(log.Provider, c.Session ?? log.Session, DateOnly.FromDateTime(c.Time.LocalDateTime),
                    c.Model, c.Usage with { Cached = Math.Min(c.Usage.Input, c.Usage.Cached) },c.Origin));
            }
        }
        return rows;
    }

    // Same rules as CodexLineage.swift. OrderBy is stable for equal timestamps.
    static IEnumerable<Call> Deltas(List<Call> calls, Amount peak)
    {
        long high = peak.Total, previous = -1;
        foreach (var c in calls.OrderBy(x => x.Time))
        {
            var now = c.Usage;
            if (now.Total == 0) continue;
            if (c.Last is { Total: 0 })
            {
                peak = peak.Max(now);
                high = Math.Max(high, now.Total);
                previous = now.Total;
                continue;
            }
            if (now.Total < previous)
            {
                if (c.Last?.Total != now.Total) continue;
                peak = default;
                high = 0;
            }
            previous = now.Total;
            if (now.Total > high)
            {
                var delta = c.Last is Amount last && last.Total <= now.Total - high ? last : now.Minus(peak);
                yield return c with { Usage = delta };
                high = now.Total;
            }
            peak = peak.Max(now);
        }
    }

    public static IEnumerable<Item> Period(this IEnumerable<Item> rows, DateOnly end, int days) =>
        rows.Where(r => r.Day <= end && (days == 0 || r.Day > end.AddDays(-days)));
    public static Amount SumUsage(this IEnumerable<Item> rows) => rows.Aggregate(default(Amount), (a,r) => a + r.Usage);
}
