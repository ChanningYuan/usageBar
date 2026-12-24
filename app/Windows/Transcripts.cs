using System.Text.Json;
using static UsageBar.Fields;

namespace UsageBar;

internal sealed class Transcripts(Source file, string stamp)
{
    readonly List<Call> calls = [];
    readonly HashSet<string> seen = [];
    readonly Dictionary<long, int> steps = [];
    string session = Hash(file.Session);
    string? parent, model;
    int invalid;
    bool meta;
    DateTimeOffset? fork;
    long version, created;
    long? seed;
    (long Turn, long Step)? slot;

    public Log Read()
    {
        using var input = File.Open(file.Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using Stream data = file.Compressed ? new ZstdSharp.DecompressionStream(input) : input;
        using var reader = new StreamReader(data);
        while (reader.ReadLine() is string line)
        {
            if (string.IsNullOrWhiteSpace(line)) continue;
            try
            {
                using var json = JsonDocument.Parse(line, new JsonDocumentOptions { MaxDepth = 256 });
                var r = json.RootElement;
                var t = r.Str("type");
                var m = r.Get("message");
                switch (file.Kind)
                {
                    case "codex": Codex(r,t); break;
                    case "claude" or "qoder" when t == "assistant":
                        var u = m.Get("usage");
                        if (u.ValueKind != JsonValueKind.Object || (m.Str("id") is string id && !seen.Add(id))) break;
                        var rid = file.Kind == "qoder" ? u.Str("request_id") : null;
                        Add(r.Time(), m.Str("model"), Standard(u, false), rid == null ? null : Hash(rid),
                            origin:file.Kind=="claude" ? ClaudeOrigin(m.Str("id")??"",m.Str("model")??"") : null);
                        break;
                    case "segments" when t == "model.response.completed" && r.Str("request_id") is string request:
                        var d = r.Get("data");
                        Add(r.Time("ts"), d.Str("model"), Standard(d, true), Hash(request));
                        break;
                    case "pi": Pi(r,t,m); break;
                    case "dsh": Dsh(r,t); break;
                    case "agy-text" when t == "PLANNER_RESPONSE": Agy(r); break;
                }
            }
            catch (JsonException) { invalid++; }
        }
        return new(file.Provider, file.Kind, stamp, session, calls, parent, invalid);
    }

    // Same source classification as ClaudeSource.swift. Only store the category.
    internal static string ClaudeOrigin(string id, string model) =>
        model.StartsWith("claude-",StringComparison.OrdinalIgnoreCase) && id.StartsWith("msg_")
        && !id.StartsWith("msg_vrtx_") && !id.StartsWith("msg_bdrk_") ? "官方直连 (Anthropic)" : "中转 / 代理";

    void Add(DateTimeOffset? time, string? name, Amount a, string? request = null, Amount? last = null,string? origin=null)
    {
        if (a.Total <= 0) return;
        if (time == null) { invalid++; return; }
        calls.Add(new(time.Value, Model(name), a, request, last,Origin:origin));
    }

    static Amount Standard(JsonElement u, bool includesRead)
    {
        long read = u.N("cache_read_input_tokens"), input = u.N("input_tokens");
        return new((includesRead ? Math.Max(input,read) : input + read) + u.N("cache_creation_input_tokens"),
            u.N("output_tokens"), read,u.N("cache_creation_input_tokens"));
    }

    static Amount Vector(JsonElement v) =>
        v.Get("input_tokens").ValueKind == JsonValueKind.Undefined && v.Get("output_tokens").ValueKind == JsonValueKind.Undefined
        ? new(v.N("total_tokens"),0) : new(v.N("input_tokens"),v.N("output_tokens"),v.N("cached_input_tokens"));

    void Codex(JsonElement r, string? type)
    {
        var p = r.Get("payload");
        if (type == "session_meta" && !meta)
        {
            meta = true;
            if (p.Str("id") is string id) session = Hash(id);
            if (p.Str("forked_from_id") is string from && p.Get("source").Get("subagent").ValueKind == JsonValueKind.Undefined)
                parent = Hash(from);
        }
        if (type == "turn_context") model = p.Str("model") ?? model;
        if (type != "event_msg" || p.Str("type") != "token_count") return;
        var info = p.Get("info");
        var last = info.Get("last_token_usage");
        Add(r.Time(), p.Str("model") ?? model, Vector(info.Get("total_token_usage")),
            last: last.ValueKind == JsonValueKind.Object ? Vector(last) : null);
    }

    void Pi(JsonElement r, string? type, JsonElement m)
    {
        if (type == "session")
        {
            if (r.Str("id") is string sid) session = Hash(sid);
            if (r.Str("parentSession") != null) fork = r.Time();
            return;
        }
        bool aux;
        if (type == "message" && m.Str("role") is "assistant" or "toolResult") aux = m.Str("role") == "toolResult";
        else if (type is "usage" or "compaction" or "branch_summary") { m = r; aux = type != "usage"; }
        else return;
        var time = r.Time() ?? m.Time();
        if (fork.HasValue && (time < fork || (time == fork && m.Time() < fork))) return;
        if (r.Str("id") is string id && !seen.Add(id)) return;
        var u = m.Get("usage");
        long read = u.N("cacheRead");
        Add(time, aux ? "工具与摘要" : m.Str("responseModel") ?? m.Str("model"),
            new(u.N("input") + read + u.N("cacheWrite"), u.N("output"), read,u.N("cacheWrite")));
    }

    void Dsh(JsonElement r, string? type)
    {
        var d = r.Get("data");
        if (type == "session")
        {
            version = r.N("version");
            created = r.Str("parentSession") == null ? 0 : r.N("createdAt");
            if (r.Get("seedLength").ValueKind == JsonValueKind.Number) seed = r.N("seedLength");
            return;
        }
        if (type == "session/end-seed" && version >= 2 && d.Get("inherited").ValueKind == JsonValueKind.True)
        {
            calls.Clear();
            slot = null;
        }
        if (type == "request/header") model = d.Get("header").Get("config").Str("model") ?? model;
        var key = (d.N("turn"), d.N("step"));
        if (type == "llm/retry-started" && slot == key) slot = null;
        if (type is not ("assistant/message" or "assistant/attempt" or "assistant/chunk" or "compaction/summary")) return;
        if (version < 2 && (seed.HasValue ? r.Get("seq").ValueKind == JsonValueKind.Number && r.N("seq") < seed : r.N("time") < created)) return;
        bool summary = type == "compaction/summary";
        if (!summary && (d.Get("turn").ValueKind != JsonValueKind.Number || d.Get("step").ValueKind != JsonValueKind.Number)) return;
        var u = type == "assistant/chunk" ? d.Get("chunk").Get("usage") : d.Get("usage");
        if (u.ValueKind != JsonValueKind.Object && d.Get("stream") is { ValueKind: JsonValueKind.Array } stream)
            foreach (var part in stream.EnumerateArray())
                if (part.Get("chunk").Str("type") == "usage") u = part.Get("chunk").Get("usage");
        var src = d.Get("message").Get("source");
        var name = src.Get("replayState").Get("response").Str("responseModel") ?? src.Str("model") ?? d.Str("model") ?? model;
        long read = u.N("cacheReadTokens");
        var a = new Amount(u.N("inputTokens") + u.N("cacheWriteTokens") + read, u.N("outputTokens"), read,u.N("cacheWriteTokens"));
        if (a.Total == 0) return;
        int before = calls.Count;
        Add(r.Time("time"),name,a);
        if (calls.Count == before) return;
        if (!summary && slot == key) calls.RemoveAt(before - 1);
        slot = summary ? null : key;
    }

    void Agy(JsonElement r)
    {
        long read = r.N("cache_read_tokens"), think = r.N("thinking_output_tokens");
        long write = r.Get("cache_write_tokens").ValueKind == JsonValueKind.Number ? r.N("cache_write_tokens") : r.N("cache_creation_tokens");
        long output = r.N("response_output_tokens") > 0 ? think + r.N("response_output_tokens") : Math.Max(think,r.N("output_tokens"));
        var a = new Amount(r.N("input_tokens") + read + write, output, read,write);
        if (a.Total == 0) return;
        string? req = null;
        if (r.Get("step_index").ValueKind == JsonValueKind.Number)
        {
            var step = r.N("step_index");
            req = session + "/" + step;
            if (steps.TryGetValue(step, out int pos))
            {
                calls[pos] = new(r.Time("created_at") ?? calls[pos].Time, Model(r.Str("model")), a, req);
                return;
            }
            steps[step] = calls.Count;
        }
        Add(r.Time("created_at") ?? File.GetLastWriteTimeUtc(file.Path), r.Str("model"), a, req);
    }
}
