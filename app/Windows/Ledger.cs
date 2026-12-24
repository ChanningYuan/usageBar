using System.Text.Json;
using System.Text.RegularExpressions;
using static UsageBar.Fields;

namespace UsageBar;

internal record Source(string Provider, string Kind, string Path, string Session, int Generation = 0)
{
    public bool Compressed => Path.EndsWith(".zstd") || Path.EndsWith(".zst");
    public string Key => Hash(Kind + "|" + (Kind is "codex" or "dsh" ? Session : Path.ToUpperInvariant()));
    public string Stamp()
    {
        static string Stat(string path)
        {
            var f = new FileInfo(path);
            return f.Exists ? $"{f.LastWriteTimeUtc.Ticks}/{f.Length}" : "-";
        }
        return Hash("v3|" + Path + "|" + Stat(Path) + (Kind is "agy-db" or "opencode" ? Stat(Path + "-wal") : ""));
    }
}

internal record Book(int Version, Dictionary<string,Log> Files);
internal record Snapshot(List<Item> Rows, HashSet<string> Found, HashSet<string> Errors, int Parsed, int Missing);

internal sealed class Ledger(string home, string directory, bool isolated = false)
{
    readonly HashSet<string> errors = [];
    readonly Dictionary<string, Source> sources = [];
    string Root(string variable, string fallback)
    {
        string? path = isolated ? null : Environment.GetEnvironmentVariable(variable);
        return !string.IsNullOrEmpty(path) && Path.IsPathFullyQualified(path) ? path : Path.Combine(home,fallback);
    }

    void Offer(Source s)
    {
        if (sources.TryGetValue(s.Key, out var old))
        {
            var rank = (s.Generation, File.GetLastWriteTimeUtc(s.Path), !s.Compressed, new FileInfo(s.Path).Length);
            if (rank.CompareTo((old.Generation, File.GetLastWriteTimeUtc(old.Path), !old.Compressed,
                new FileInfo(old.Path).Length)) <= 0) return;
        }
        sources[s.Key] = s;
    }

    void Walk(string provider, string folder, string pattern, Action<FileInfo> accept)
    {
        try
        {
            if (!Directory.Exists(folder)) return;
            var options = new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = false,
                AttributesToSkip = FileAttributes.ReparsePoint, MaxRecursionDepth = 40 };
            foreach (var f in new DirectoryInfo(folder).EnumerateFiles(pattern, options)) accept(f);
        }
        catch (Exception e) when (e is UnauthorizedAccessException or IOException) { errors.Add(provider); }
    }

    void Discover()
    {
        void Json(string provider, string kind, string folder) =>
            Walk(provider,folder,"*.jsonl",f => Offer(new(provider,kind,f.FullName,Path.GetFileNameWithoutExtension(f.Name))));
        Json("Claude Code","claude",Path.Combine(Root("CLAUDE_CONFIG_DIR",".claude"),"projects"));
        Json("Qoder CLI","qoder",Path.Combine(home,".qoder/projects"));
        Walk("Qoder CLI",Path.Combine(home,".qoder/logs/sessions"),"*.jsonl",f =>
        {
            if (f.Directory?.Name == "segments" && f.Directory.Parent is DirectoryInfo parent)
                Offer(new("Qoder CLI","segments",f.FullName,parent.Name));
        });
        string pi = Root("PI_CODING_AGENT_DIR",".pi/agent");
        string sessions = Path.Combine(pi,"sessions");
        string settings = Path.Combine(pi,"settings.json");
        if (File.Exists(settings))
        {
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(settings));
                if (doc.RootElement.Str("sessionDir") is string path)
                {
                    if (path.StartsWith("~/") || path.StartsWith(@"~\")) path = Path.Combine(home,path[2..]);
                    sessions = Path.GetFullPath(path,pi);
                }
            }
            catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException or ArgumentException)
            { errors.Add("Pi"); }
        }
        Json("Pi","pi",Root("PI_CODING_AGENT_SESSION_DIR",sessions));
        foreach (string dir in new[] { "sessions", "archived_sessions" })
            Walk("Codex", Path.Combine(Root("CODEX_HOME",".codex"),dir),"rollout-*.jsonl*", f =>
            {
                if (f.Name.EndsWith(".jsonl") || f.Name.EndsWith(".jsonl.zst"))
                    Offer(new("Codex","codex",f.FullName,f.Name.Split(".jsonl")[0]));
            });
        Walk("DeepSeek Harness",Path.Combine(Root("DSH_HOME",".dsh"),"sessions"),"session*.jsonl*",f =>
        {
            var m = Regex.Match(f.Name,@"^session(?:\.v([1-9]\d{0,7}))?\.jsonl(?:\.zstd)?$");
            if (m.Success) Offer(new("DeepSeek Harness","dsh",f.FullName,f.DirectoryName!,
                m.Groups[1].Success ? int.Parse(m.Groups[1].Value) : 0));
        });
        string db = Path.Combine(Root("XDG_DATA_HOME",".local/share"),"opencode/opencode.db");
        if (File.Exists(db)) Offer(new("OpenCode","opencode",db,"opencode"));
        foreach (var name in new[] {"antigravity-cli","antigravity","antigravity-acp","antigravity-ide"})
        {
            string folder = Path.Combine(home,".gemini",name);
            Walk("Antigravity",Path.Combine(folder,"conversations"),"*.db",f =>
                Offer(new("Antigravity","agy-db",f.FullName,Path.GetFileNameWithoutExtension(f.Name))));
            Walk("Antigravity",Path.Combine(folder,"brain"),"transcript.jsonl",f =>
            {
                if (f.Directory?.Parent?.Name == ".system_generated" && f.Directory.Parent.Parent is DirectoryInfo id)
                    Offer(new("Antigravity","agy-text",f.FullName,id.Name));
            });
        }
    }

    public Snapshot Refresh()
    {
        errors.Clear();
        sources.Clear();
        Directory.CreateDirectory(directory);
        string path = Path.Combine(directory,"usage-v1.json");
        var book = new Book(1,[]);
        if (File.Exists(path))
        {
            using var stream = File.OpenRead(path);
            book = JsonSerializer.Deserialize<Book>(stream) ?? throw new InvalidDataException();
            if (book.Version != 1 || book.Files == null || book.Files.Values.Any(l =>
                l?.Calls == null || !Accounting.Providers.Contains(l.Provider) || l.Session == null ||
                l.Calls.Any(c => c?.Model == null || c.Usage.Input < 0 || c.Usage.Output < 0)))
                throw new InvalidDataException();
        }
        Discover();
        int parsed = 0;
        foreach (var (key,s) in sources)
        {
            try
            {
                string stamp = s.Stamp();
                if (book.Files.TryGetValue(key,out var saved) && saved.Stamp == stamp)
                {
                    if (saved.Invalid != 0) errors.Add(s.Provider);
                    continue;
                }
                var log = s.Kind is "opencode" or "agy-db" ? Databases.Read(s,stamp) : new Transcripts(s,stamp).Read();
                if (s.Stamp() != stamp) { errors.Add(s.Provider); continue; }
                if (log.Invalid > 0 || (saved?.Calls.Count > 0 && log.Calls.Count == 0))
                {
                    errors.Add(s.Provider);
                    if (saved != null && saved.Calls.Count > log.Calls.Count) continue;
                }
                book.Files[key] = log;
                parsed++;
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                // A temporarily locked, truncated or unsupported file must not erase earlier totals.
                errors.Add(s.Provider);
            }
        }
        var rows = Accounting.Resolve(book.Files.Values);
        if (parsed > 0)
        {
            string tmp = path + "." + Guid.NewGuid().ToString("N");
            try
            {
                using (var output = new FileStream(tmp,FileMode.CreateNew,FileAccess.Write))
                {
                    JsonSerializer.Serialize(output,book);
                    output.Flush(true);
                }
                File.Move(tmp,path,true);
            }
            finally { File.Delete(tmp); }
        }
        return new(rows,sources.Values.Select(s => s.Provider).ToHashSet(),new(errors),parsed,
            book.Files.Keys.Count(k => !sources.ContainsKey(k)));
    }
}
