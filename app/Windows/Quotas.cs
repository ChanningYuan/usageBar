using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace UsageBar;

internal record Limit(string Label, double Used, DateTimeOffset? Reset = null, string? Detail = null)
{
    public bool Expired(DateTimeOffset now) => Reset <= now;
    public double Percent(DateTimeOffset now) => Expired(now) ? 0 : Used;
    public string Countdown(DateTimeOffset now, bool exact = false)
    {
        if (Reset == null) return "";
        var d = Reset.Value - now;
        if (d <= TimeSpan.Zero) return "已重置";
        string remaining = d.Days > 0 ? $"{d.Days}d" + (exact && d.Hours > 0 ? $"{d.Hours}h" : "") :
            d.Hours > 0 ? $"{d.Hours}h" + (exact && d.Minutes > 0 ? $"{d.Minutes}m" : "") :
            $"{Math.Max(1,d.Minutes)}m";
        return remaining + (exact ? " 后重置" : " 重置");
    }
}

internal record Quota(List<Limit> Limits, DateTimeOffset Captured, string? Note = null, string? Plan = null)
{
    public static Quota Unavailable(string note) => new([],DateTimeOffset.Now,note);
    public bool Stale(DateTimeOffset now) => now - Captured > TimeSpan.FromMinutes(30);
}

internal static class Quotas
{
    public static readonly string[] Providers = ["Claude Code","Codex","Qoder CLI","Antigravity"];
    public static double? Number(this JsonElement obj, string field) =>
        obj.Get(field) is { ValueKind: JsonValueKind.Number } v && v.TryGetDouble(out double n)
        && double.IsFinite(n) && n >= 0 ? n : null;
    static DateTimeOffset? Reset(JsonElement v)
    {
        if (v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out long n) && n > 0)
        {
            if (n > 4102444800000) return null;
            return n > 4102444800 ? DateTimeOffset.FromUnixTimeMilliseconds(n) : DateTimeOffset.FromUnixTimeSeconds(n);
        }
        if (v.ValueKind == JsonValueKind.String &&
            DateTimeOffset.TryParse(v.GetString(),CultureInfo.InvariantCulture,DateTimeStyles.AssumeUniversal,out var dt))
            return dt;
        return null;
    }
    static IEnumerable<JsonElement> Items(JsonElement v) =>
        v.ValueKind == JsonValueKind.Array ? v.EnumerateArray() : Enumerable.Empty<JsonElement>();
    static IEnumerable<JsonProperty> Props(JsonElement v) =>
        v.ValueKind == JsonValueKind.Object ? v.EnumerateObject() : Enumerable.Empty<JsonProperty>();

    public static Quota Codex(JsonElement result, DateTimeOffset now)
    {
        var pools = Props(result.Get("rateLimitsByLimitId")).Select(p => (Id:p.Value.Str("limitId") ?? p.Name, Data:p.Value)).ToList();
        if (pools.Count == 0) pools.Add(("codex",result.Get("rateLimits")));
        var limits = new List<Limit>();
        string? plan = null;
        foreach (var (id,pool) in pools.OrderBy(p => p.Id != "codex").ThenBy(p => p.Id))
        {
            if (id == "codex") plan = pool.Str("planType");
            string name = (pool.Str("limitName") ?? id).Split('-').Last();
            foreach (string key in new[] {"primary","secondary"})
            {
                var part = pool.Get(key);
                if (part.Number("usedPercent") is not double pct || pct > 100) continue;
                var m = part.N("windowDurationMins");
                string label = m == 0 ? (key == "primary" ? "主额度" : "次额度") :
                    m%1440 == 0 ? $"{m/1440}d" : m%60 == 0 ? $"{m/60}h" : $"{m}m";
                limits.Add(new(id == "codex" ? label : name + " " + label,pct,Reset(part.Get("resetsAt"))));
            }
        }
        return new(limits,now,limits.Count == 0 ? "未返回额度，请检查 Codex 登录状态" : null,plan);
    }

    public static Quota Claude(JsonElement root, DateTimeOffset at)
    {
        var entries = new List<Limit>();
        var obj = root.Get("rate_limits").ValueKind == JsonValueKind.Object ? root.Get("rate_limits") : root;
        foreach (var field in Props(obj).OrderBy(p => p.Name switch { "five_hour" => 0,"seven_day" => 1,_ => 2 }))
        {
            var part = field.Value;
            string? label = field.Name switch
            {
                "five_hour" => "5h", "seven_day" => "7d", "spend_limit" => "预算",
                _ when field.Name.StartsWith("seven_day_") => Fields.Model(field.Name[10..]), _ => null
            };
            var pct = part.Number("used_percentage") ?? part.Number("utilization");
            if (label != null && pct is >= 0 and <= 100)
                entries.Add(new(label,pct.Value,Reset(part.Get("resets_at"))));
        }
        return new(entries,at,entries.Count == 0 ? "等待 Claude Code 返回订阅额度" : null);
    }

    public static Quota ClaudeText(string output, DateTimeOffset now)
    {
        var limits = new List<Limit>();
        foreach (Match m in Regex.Matches(output,@"Current (session|week \(([^)\r\n]+)\)):\s*(\d{1,3})%"))
        {
            string label = m.Groups[2].Value switch { "" => "5h", "all models" => "7d", var x => Fields.Model(x) };
            int pct = int.Parse(m.Groups[3].Value);
            if (pct <= 100) limits.Add(new(label,pct));
        }
        return new(limits,now,limits.Count == 0 ? "未收到额度，请改用状态栏" : null);
    }

    public static Quota Antigravity(JsonElement root, DateTimeOffset now)
    {
        var data = root.Get("command").Get("data");
        var limits = new List<Limit>();
        foreach (var group in Items((data.ValueKind == JsonValueKind.Object ? data : root).Get("groups")))
        {
            var name = Regex.Replace(group.Str("name") ?? "",@"\s+models?$","",RegexOptions.IgnoreCase).Replace(" and ","/");
            foreach (var b in Items(group.Get("buckets")).OrderBy(v => v.Str("window") == "weekly"))
            {
                if (b.Get("disabled").ValueKind == JsonValueKind.True) continue;
                var left = b.Number("remaining_fraction") ?? b.Number("remainingFraction");
                if (left is not (>= 0 and <= 1)) continue;
                string id = b.Str("id") ?? "", span = b.Str("window") ?? "";
                if (span == "weekly" || id.EndsWith("weekly")) span = "7d";
                else if (id.EndsWith("5h")) span = "5h";
                limits.Add(new((name+" "+span).Trim(),(1-left.Value)*100,
                    Reset(b.Get("reset_time")) ?? Reset(b.Get("resetTime"))));
            }
        }
        return new(limits,now,limits.Count == 0 ? "请检查 Antigravity 登录状态和版本" : null);
    }

    public static Quota? QoderLine(string line)
    {
        const string marker = "quota/usage response:";
        int start = line.IndexOf(marker,StringComparison.Ordinal);
        if (start <= 0 || !DateTimeOffset.TryParse(line.Split(' ',2)[0],CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeUniversal,out var when)) return null;
        int brace = line.IndexOf('{',start + marker.Length);
        if (brace < 0) return null;
        try
        {
            var reader = new Utf8JsonReader(System.Text.Encoding.UTF8.GetBytes(line[brace..]));
            using var json = JsonDocument.ParseValue(ref reader);
            var obj = json.RootElement;
            var limits = new List<Limit>();
            var plan = obj.Str("userType");
            void Add(string field,string name,string cap="total")
            {
                var item = obj.Get(field);
                if (item.Number(cap) is not double max || max <= 0 || item.Number("used") is not double used) return;
                limits.Add(new(name,Math.Min(100,used / max * 100),field == "userQuota" ? Reset(obj.Get("expiresAt")) : null,
                    $"{used:0.##}/{max:0.##}"));
            }
            Add("userQuota",plan == "teams" ? "套餐" : "月");
            Add("addOnQuota","加购");
            Add("orgResourcePackage","组织共享","cap");
            return new(limits,when,limits.Count == 0 ? "最近一次记录没有可用额度" : null,plan);
        }
        catch (JsonException) { return null; }
    }

    public static Quota ReadQoder(string home)
    {
        string dir = Path.Combine(home,".qoder/logs/runs");
        Quota? latest = null;
        if (Directory.Exists(dir))
        {
            foreach (var run in new DirectoryInfo(dir).EnumerateDirectories().OrderByDescending(d => d.Name))
            {
                string path = Path.Combine(run.FullName,"qodercli.log");
                if (!File.Exists(path) || run.Attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
                using var stream = File.Open(path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite | FileShare.Delete);
                using var reader = new StreamReader(stream);
                while (reader.ReadLine() is string line)
                {
                    var q = QoderLine(line);
                    if (q != null && (latest == null || q.Captured > latest.Captured)) latest = q;
                }
                if (latest != null) return latest;
            }
        }
        return Quota.Unavailable("等待 Qoder CLI 记录额度");
    }
}
