using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace UsageBar;

internal record Preferences
{
    public HashSet<string> Enabled { get; set; } = [];
    public bool ClaudeCommand { get; set; }
    public bool Sunday { get; set; }
    public HashSet<string> Hidden { get; set; } = [];
    public int[] Periods { get; set; } = [1,-1,-7,-30,0];
    public static readonly (int Days,string Label)[] Choices = [(1,"今日"),(-1,"昨日"),(-7,"本周"),(-30,"本月"),(0,"累计"),(7,"7天"),(30,"30天")];
    public static string Folder => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"usageBar");
    public static string FileName => Path.Combine(Folder,"settings.json");
    public static Preferences Load(string file)
    {
        if (!File.Exists(file)) return new();
        var p = JsonSerializer.Deserialize<Preferences>(File.ReadAllText(file)) ?? throw new InvalidDataException();
        if (p.Enabled == null || p.Hidden == null || p.Periods == null || p.Periods.Length is < 1 or > 5 ||
            !p.Periods.Contains(1) || p.Periods.Distinct().Count()!=p.Periods.Length ||
            p.Periods.Any(n => !Choices.Any(c => c.Days == n))) throw new InvalidDataException();
        return p;
    }
    public static void Store(string path, object data)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        string tmp = path + "." + Guid.NewGuid().ToString("N");
        try { File.WriteAllText(tmp,JsonSerializer.Serialize(data)); File.Move(tmp,path,true); }
        finally { File.Delete(tmp); }
    }
}

internal static class ClaudeStatus
{
    public static string DirectoryName => Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR") is string dir && Path.IsPathFullyQualified(dir)
        ? dir : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),".claude");
    public static string Cache(string dir) => Path.Combine(dir,"usagebar-quota.json");
    public static Quota Read(string dir)
    {
        string file = Cache(dir);
        if (!File.Exists(file)) return Quota.Unavailable("请在设置中接入 Claude 状态栏，等待首次回复");
        using var doc = JsonDocument.Parse(File.ReadAllText(file));
        return Quotas.Claude(doc.RootElement,File.GetLastWriteTimeUtc(file));
    }
    // Only copy subscription windows. The rest of the status input can contain private session details.
    public static string Capture(string dir,Stream input)
    {
        using var json = JsonDocument.Parse(input);
        var limits = json.RootElement.Get("rate_limits");
        var values = new Dictionary<string,object>();
        var quota = Quotas.Claude(limits,DateTimeOffset.Now);
        foreach (var item in quota.Limits)
        {
            var key = item.Label switch { "5h"=>"five_hour", "7d"=>"seven_day", "预算"=>"spend_limit", _=>"seven_day_"+item.Label };
            values[key] = new { used_percentage=item.Used, resets_at=item.Reset?.ToUnixTimeSeconds() };
        }
        Preferences.Store(Cache(dir),values);
        return string.Join("  ",quota.Limits.Select(l=>$"{l.Label} {l.Used:0}%"));
    }

    public static bool Configure(string dir, string exe, bool add)
    {
        string path = Path.Combine(dir,"settings.json");
        string raw = File.Exists(path) ? File.ReadAllText(path) : "{}";
        var config = JsonNode.Parse(raw)?.AsObject() ?? throw new InvalidDataException();
        if (exe.IndexOfAny(['"','$','\r','\n','%','\u0060','!'])>=0) throw new InvalidDataException();
        string cmd = "\"" + exe.Replace('\\','/') + "\" --claude-statusline";
        var current = config["statusLine"];
        // Never replace an existing third-party status line or run it ourselves.
        if (current != null && current["command"]?.GetValue<string>() != cmd) return false;
        if (add && current != null) return true;
        if (!add && current == null) return true;
        if (add) config["statusLine"] = new JsonObject { ["type"]="command", ["command"]=cmd };
        else config.Remove("statusLine");
        if (File.Exists(path) && File.ReadAllText(path) != raw) throw new IOException();
        Preferences.Store(path,config);
        return true;
    }
}

internal static class QuotaReader
{
    static IEnumerable<string> Dirs()
    {
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        yield return Path.Combine(home,".local","bin");
        yield return Path.Combine(home,".antigravity","bin");
        yield return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),"npm");
        foreach (var raw in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';'))
        {
            var dir = raw.Trim().Trim('"');
            if (Path.IsPathFullyQualified(dir) && !dir.StartsWith(@"\\") && !dir.Equals(Environment.CurrentDirectory,StringComparison.OrdinalIgnoreCase))
                yield return dir;
        }
    }
    internal static (string Exe,string? Script)? Locate(string tool)
    {
        foreach (string folder in Dirs())
        {
            string path = Path.Combine(folder,tool+".exe");
            if (File.Exists(path)) return (path,null);
            string? rel = tool switch { "codex"=>"@openai/codex/bin/codex.js", "claude"=>"@anthropic-ai/claude-code/cli.js", _=>null };
            if (rel == null) continue;
            string script = Path.Combine(folder,"node_modules",rel);
            if (File.Exists(script) && Dirs().Select(d=>Path.Combine(d,"node.exe")).FirstOrDefault(File.Exists) is string node)
                return (node,script);
        }
        return null;
    }

    static async Task<JsonElement> Receive(StreamReader input, int expected, CancellationToken token)
    {
        while (await input.ReadLineAsync(token) is string line)
        {
            if (line.Length > 1024*1024) throw new InvalidDataException();
            if (!line.TrimStart().StartsWith('{')) continue;
            using var doc = JsonDocument.Parse(line);
            var r = doc.RootElement;
            if (r.N("id") != expected) continue;
            if (r.Get("error").ValueKind == JsonValueKind.Object) throw new InvalidDataException();
            return r.Get("result").Clone();
        }
        throw new EndOfStreamException();
    }

    internal static async Task<Quota> Rpc(StreamWriter send, StreamReader read, CancellationToken token)
    {
        send.AutoFlush = true;
        await send.WriteLineAsync(JsonSerializer.Serialize(new {jsonrpc="2.0", id=1, method="initialize",
            @params=new {clientInfo=new {name="usageBar",title="usageBar",version="1"}}}));
        await Receive(read,1,token);
        await send.WriteLineAsync("""{"jsonrpc":"2.0","method":"initialized"}""");
        await send.WriteLineAsync("""{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read","params":{}}""");
        return Quotas.Codex(await Receive(read,2,token),DateTimeOffset.Now);
    }

    public static async Task<Quota> Read(string provider, bool claudeCommand)
    {
        try
        {
            if (provider == "Qoder CLI") return Quotas.ReadQoder(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
            if (provider == "Claude Code" && !claudeCommand) return ClaudeStatus.Read(ClaudeStatus.DirectoryName);
            var (name,args) = provider switch
            {
                "Codex" => ("codex",new[] {"-s","read-only","-a","on-request","app-server"}),
                "Antigravity" => ("agy",new[] {"usage","--json"}),
                "Claude Code" => ("claude",new[] {"-p","/usage","--no-session-persistence"}),
                _ => throw new ArgumentException()
            };
            if (Locate(name) is not { } tool) return Quota.Unavailable($"找不到 {name}，请确认已安装并可从终端启动");
            string work = Directory.CreateTempSubdirectory("usageBar-quota-").FullName;
            try
            {
                var info = new ProcessStartInfo(tool.Exe) {
                    WorkingDirectory=work, UseShellExecute=false, CreateNoWindow=true,
                    RedirectStandardInput=true, RedirectStandardOutput=true, RedirectStandardError=true,
                    StandardInputEncoding=new UTF8Encoding(false), StandardOutputEncoding=Encoding.UTF8
                };
                if (tool.Script != null) info.ArgumentList.Add(tool.Script);
                foreach (var a in args) info.ArgumentList.Add(a);
                info.Environment["AGY_CLI_DISABLE_AUTO_UPDATE"]="true";
                info.Environment["DISABLE_AUTOUPDATER"]="1";
                using var p = Process.Start(info) ?? throw new IOException();
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(20));
                var token = timeout.Token;
                using var registration = token.Register(()=> Stop(p));
                try
                {
                    _ = p.StandardError.BaseStream.CopyToAsync(Stream.Null,token);
                    if (name=="codex") return await Rpc(p.StandardInput,p.StandardOutput,token);
                    p.StandardInput.Close();
                    var output = await p.StandardOutput.ReadToEndAsync(token);
                    await p.WaitForExitAsync(token);
                    if (p.ExitCode!=0 || output.Length>1024*1024) throw new InvalidDataException();
                    if (name=="claude") return Quotas.ClaudeText(output,DateTimeOffset.Now);
                    int start = output.IndexOf('{');
                    if (start<0) throw new InvalidDataException();
                    using var json = JsonDocument.Parse(output[start..]);
                    return Quotas.Antigravity(json.RootElement,DateTimeOffset.Now);
                }
                finally { Stop(p); }
            }
            finally { try { Directory.Delete(work,true); } catch (IOException) {} }
        }
        catch (OperationCanceledException) { return Quota.Unavailable("查询超时，点击刷新重试"); }
        catch (Exception) { return Quota.Unavailable("未能读取额度，请检查登录状态与工具版本"); }
    }
    static void Stop(Process p)
    {
        try { if (!p.HasExited) p.Kill(true); }
        catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception or AggregateException) {}
    }
}
