using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace UsageBar;

// Integration checks use a disposable, isolated home. No user profile or credentials are scanned.
internal static class Checks
{
    public static int Run()
    {
        string root = Directory.CreateTempSubdirectory("usageBar-check-").FullName;
        try
        {
            using var log = new StreamWriter(File.Open("checks.txt",FileMode.CreateNew,FileAccess.Write)) { AutoFlush = true };
            try { Verify(root,log); return 0; }
            catch (Exception ex) { log.WriteLine(ex); return 1; }
        }
        finally { Directory.Delete(root,true); }
    }

    static void Verify(string home, TextWriter result)
    {
        result.WriteLine($"Windows {Environment.OSVersion.Version} / {RuntimeInformation.ProcessArchitecture}");
        int count = 0;
        void Assert(bool ok, string reason)
        {
            if (!ok) throw new Exception("FAILED: " + reason);
            result.WriteLine($"PASS {++count}: {reason}");
        }
        string FileAt(string relative)
        {
            var path = Path.Combine(home,relative);
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            return path;
        }
        string Write(string rel, params object[] records)
        {
            var path = FileAt(rel);
            var body = string.Join("\n",records.Select(x => JsonSerializer.Serialize(x))) + "\n";
            if (rel.EndsWith(".zstd") || rel.EndsWith(".zst"))
            {
                using var enc = new ZstdSharp.Compressor();
                File.WriteAllBytes(path,enc.Wrap(Encoding.UTF8.GetBytes(body)).ToArray());
            }
            else File.WriteAllText(path,body);
            return path;
        }
        string dir = Path.Combine(home,"state");
        Snapshot Refresh() => new Ledger(home,dir,true).Refresh();
        var empty = Refresh();
        Assert(empty.Rows.Count == 0 && empty.Found.Count == 0 && empty.Errors.Count == 0,"empty home");
        DateTimeOffset now = DateTimeOffset.Now.Date.AddHours(12);
        var today = DateOnly.FromDateTime(now.Date);
        long ms = now.ToUnixTimeMilliseconds();
        string iso = now.ToString("O");
        object Count(long n, long? step = null, long cached = 0) => new {
            type = "event_msg", timestamp = iso, payload = new { type = "token_count", info = new {
                total_token_usage = new {input_tokens=n, output_tokens=0,cached_input_tokens=cached},
                last_token_usage = step == null ? null : new {input_tokens=step,output_tokens=0} } } };
        var meta = new { type="session_meta", payload=new {id="main"} };
        var model = new { type="turn_context",payload=new {model="gpt-test"} };
        var codex = Write(".codex/sessions/2026/rollout-main.jsonl",meta,model,Count(100,0),Count(130,null,10),
            Count(130),Count(120),Count(160,20),Count(7,7),Count(17,15));
        Write(".codex/archived_sessions/rollout-fork.jsonl.zst",
            new {type="session_meta",payload=new {id="branch",forked_from_id="main"}},Count(100),Count(160),Count(175));
        Write(".codex/sessions/rollout-child.jsonl",
            new {type="session_meta",payload=new {id="child",forked_from_id="main",source=new {subagent="task"}}},Count(8));
        Write(".codex/sessions/rollout-import.jsonl",new {type="event_msg", timestamp=iso, payload=new {
            type="token_count",info=new {total_token_usage=new { input_tokens=0,output_tokens=0,total_tokens=8000 }} }});
        object Reply(string id, DateTimeOffset at) => new {
            type="assistant",timestamp=at, message=new {id, model="study",content="DO-NOT-STORE",
            usage=new {input_tokens=40,output_tokens=10,cache_creation_input_tokens=5,cache_read_input_tokens=20,request_id=id}}};
        var claude = Write(".claude/projects/demo/a.jsonl",Reply("a",now),Reply("a",now),Reply("b",now.AddDays(-6)),
            Reply("c",now.AddDays(-7)),Reply("d",now.AddDays(-30)));
        Write(".claude/projects/demo/subagents/child.jsonl",Reply("a",now));
        Write(".qoder/projects/demo/q.jsonl",Reply("dup",now));
        object Segment(string id) => new {type="model.response.completed",request_id=id,ts=iso,
            data=new {input_tokens=30,output_tokens=5,cache_read_input_tokens=22,model="qoder"}};
        Write(".qoder/logs/sessions/q/segments/one.jsonl", Segment("dup"),Segment("new"));
        Write(".qoder/logs/sessions/q/segments/two.jsonl", Segment("new"));
        Write(".qoder/logs/sessions/nonpersistent/segments/one.jsonl",Segment("skip"));
        var piUsage = new {input=20,output=10,cacheRead=5,cacheWrite=3,cacheWrite1h=2,reasoning=3};
        var pi = new {type="message",id="pi-msg",timestamp=iso,message=new {role="assistant",usage=piUsage,responseModel="pi-model"}};
        Write(".pi/agent/sessions/p.jsonl", new {type="session",timestamp=iso,parentSession="parent",id="new-pi"},
            new {type="usage",timestamp=now.AddDays(-1),usage=piUsage}, pi,pi,new {type="compaction",timestamp=iso,usage=piUsage});
        object Dsh(long n) => new {type="assistant/message",time=ms,data=new {
            turn=1,step=0,model="deepseek",usage=new {inputTokens=n,outputTokens=4,cacheReadTokens=5,cacheWriteTokens=1}}};
        Write(".dsh/sessions/chat/session.jsonl",Dsh(1000));
        Write(".dsh/sessions/chat/session.v2.jsonl.zstd",new {type="session",version=2},
            Dsh(900),new {type="session/end-seed",data=new {inherited=true}},Dsh(10),Dsh(20),
            new {type="llm/retry-started",data=new {turn=1,step=0}},Dsh(30));
        object Ag(long n) => new {type="PLANNER_RESPONSE",created_at=iso,step_index=0,model="gemini",
            input_tokens=n,cache_read_tokens=20,thinking_output_tokens=5,response_output_tokens=10};
        Write(".gemini/antigravity-cli/brain/chat/.system_generated/logs/transcript.jsonl",Ag(10),Ag(30));
        Write(".gemini/antigravity-ide/brain/db-chat/.system_generated/logs/transcript.jsonl",Ag(400));
        SqliteConnection Db(string rel)
        {
            var db = new SqliteConnection(new SqliteConnectionStringBuilder {DataSource=FileAt(rel),Pooling=false}.ToString());
            db.Open();
            return db;
        }
        void Execute(SqliteConnection db,string sql, object? data = null)
        {
            using var cmd = db.CreateCommand();
            cmd.CommandText = sql;
            if (data != null) cmd.Parameters.AddWithValue("$value", data);
            cmd.ExecuteNonQuery();
        }
        using (var ag = Db(".gemini/antigravity/conversations/db-chat.db"))
        {
            Execute(ag,"CREATE TABLE gen_metadata(idx INTEGER, data BLOB)");
            // chat.usage: 40 input, 10 output, 3 write, 7 read, 4 thinking (included in output).
            byte[] blob = [10,12,34,10,16,40,24,10,32,3,40,7,72,4];
            Execute(ag,"INSERT INTO gen_metadata VALUES (0,$value)",blob);
        }
        using var oc = Db(".local/share/opencode/opencode.db");
        Execute(oc,"PRAGMA journal_mode=WAL; CREATE TABLE message(session_id TEXT, time_created INTEGER, data TEXT)");
        string message = JsonSerializer.Serialize(new {role="assistant",modelID="opencode",tokens=new {
            input=15,output=20,reasoning=5,cache=new {read=10,write=5}}});
        void Insert() => Execute(oc,$"INSERT INTO message VALUES ('s',{ms},$value)",message);
        Insert();
        var first = Refresh();
        Assert(first.Errors.Count == 0,"read all files: " + string.Join(",",first.Errors));
        Assert(first.Found.SetEquals(Accounting.Providers),"detect all seven providers");
        List<Item> Get(string p,int days=1) => first.Rows.Period(today,days).Where(r=>r.Provider==p).ToList();
        Assert(Get("Codex").SumUsage().Total==90,"Codex snapshots, stale peak, restart, fork, child, compressed archive, import");
        Assert(Get("Codex").SumUsage().Cached==10,"Codex cache is a subset");
        Assert(Get("Claude Code").SumUsage()==new Amount(130,20,40),"Claude streaming repeats and subagents");
        Assert(Get("Claude Code",7).SumUsage().Total==225,"7 days inclusive");
        Assert(Get("Claude Code",30).SumUsage().Total==300,"30 days inclusive");
        Assert(Get("Claude Code",0).SumUsage().Total==375,"lifetime");
        Assert(Get("Qoder CLI").SumUsage()==new Amount(95,15,42),"Qoder across two formats, persistent sessions only");
        Assert(Get("Pi").SumUsage()==new Amount(56,20,10),"Pi fork, duplicate row and compaction");
        Assert(Get("DeepSeek Harness").SumUsage()==new Amount(62,8,10),"DSH newest generation, inherited prefix, retry and repeated step");
        Assert(Get("Antigravity").SumUsage().Total==125,"Antigravity step replacement and database priority");
        Assert(Get("OpenCode").SumUsage()==new Amount(30,25,10),"OpenCode reasoning and cache");
        foreach (var p in Accounting.Providers)
        {
            var rows = Get(p,0);
            Assert(rows.SumUsage().Total == rows.GroupBy(r=>r.Session).Sum(g=>g.SumUsage().Total)
                && rows.SumUsage().Total == rows.GroupBy(r=>r.Model).Sum(g=>g.SumUsage().Total),p+" detail sum");
        }
        using (var board = new Dashboard())
        using (var image = new Bitmap(board.Width,board.Height))
        {
            board.Set(first);
            board.Status = "模拟数据  ·  仅用于界面验证";
            board.DrawToBitmap(image,board.ClientRectangle);
            using var output = File.Open("preview.png",FileMode.CreateNew,FileAccess.Write);
            image.Save(output,ImageFormat.Png);
            Assert(image.GetPixel(32,90).ToArgb()!=Color.White.ToArgb(),"Windows dashboard render");
            board.ActivateAt(new(280,28));
            Assert(board.View.Days==7,"period control");
            board.DrawToBitmap(image,board.ClientRectangle);
            board.ActivateAt(new(145,165));
            Assert(board.View.Provider=="Claude Code","open leading provider");
            board.DrawToBitmap(image,board.ClientRectangle);
            board.ActivateAt(new(131,162));
            Assert(board.View.BySession,"session tab");
            board.DrawToBitmap(image,board.ClientRectangle);
            Assert(board.Back() && board.View.Provider==null && board.View.Days==7,"back retains period");
            bool clicked = false;
            board.RequestRefresh = () => clicked=true;
            board.ActivateAt(new(400,562));
            Assert(clicked,"manual refresh action");
        }
        Assert(Get("Pi").Any(r => r.Model == "工具与摘要" && r.Usage.Total == 38),"Pi auxiliary usage");
        Assert(Get("Pi").Any(r => r.Model == "pi-model" && r.Usage.Total == 38),"Pi response model");
        Assert(Get("Codex").Any(r => r.Model == "gpt-test"),"turn context attribution");
        Assert(Get("Codex").All(r => r.Usage.Cached <= r.Usage.Input),"cache clamped to input");
        Assert(first.Rows.Period(today.AddDays(-31),0).Count()==0,"future records excluded");
        Assert(first.Rows.All(r => r.Session.Length==32),"opaque session keys");
        Assert(Get("Antigravity").SumUsage()==new Amount(100,25,27),"Antigravity thinking and cache components");
        var second = Refresh();
        Assert(second.Parsed==0 && second.Rows.SumUsage()==first.Rows.SumUsage(),"warm refresh without reparsing");
        Insert();
        var more = Refresh();
        Assert(more.Parsed==1 && more.Rows.SumUsage().Total==first.Rows.SumUsage().Total+55,"WAL-only update");
        var archive = FileAt(".codex/archived_sessions/rollout-main.jsonl");
        File.Copy(codex,archive);
        Assert(Refresh().Rows.SumUsage()==more.Rows.SumUsage(),"duplicate archive");
        File.Delete(codex);
        Assert(Refresh().Rows.SumUsage()==more.Rows.SumUsage(),"moved archive");
        File.Delete(archive);
        Assert(Refresh().Rows.SumUsage()==more.Rows.SumUsage(),"history retained after deletion");
        var original = File.ReadAllBytes(claude);
        File.AppendAllText(claude,"{");
        using (File.Open(claude,FileMode.Open,FileAccess.ReadWrite,FileShare.None))
        {
            var locked = Refresh();
            Assert(locked.Errors.Contains("Claude Code") && locked.Rows.SumUsage()==more.Rows.SumUsage(),"locked source keeps last good total");
        }
        var bad = Refresh();
        Assert(bad.Errors.SetEquals(["Claude Code"]) && bad.Rows.SumUsage()==more.Rows.SumUsage(),"incomplete record flagged");
        File.WriteAllBytes(claude,original);
        var recovered = Refresh();
        Assert(recovered.Errors.Count == 0 && recovered.Rows.SumUsage()==more.Rows.SumUsage(),"recovery after interrupted write");
        Write(".dsh/sessions/old/session.jsonl",new {type="session",version=1,seedLength=1},
            new {type="assistant/message",seq=0,time=ms,data=new {turn=1,step=1,usage=new {inputTokens=999}}},
            new {type="assistant/chunk",seq=1,time=ms,data=new {turn=2,step=0,chunk=new {type="usage",usage=new {inputTokens=5}}}},
            new {type="assistant/attempt",seq=2,time=ms,data=new {turn=2,step=0,stream=new[] {
                new {type="chunk",chunk=new {type="usage",usage=new {inputTokens=20,outputTokens=4}}}}}},
            new {type="compaction/summary",seq=3,time=ms,data=new {usage=new {inputTokens=10}}});
        Assert(Refresh().Rows.SumUsage().Total == more.Rows.SumUsage().Total+34,"legacy DSH, stream, summary");
        Write(".codex/sessions/rollout-old.jsonl",new {type="event_msg",timestamp=iso,payload=new {
            type="token_count",info=new {total_token_usage=new {total_tokens=30}}}});
        Assert(Refresh().Rows.SumUsage().Total == more.Rows.SumUsage().Total+64,"legacy Codex totals");
        string ledger = Path.Combine(dir,"usage-v1.json");
        string text = File.ReadAllText(ledger);
        Assert(!text.Contains("DO-NOT-STORE") && !text.Contains("pi-msg") && !text.Contains(home),"no chat content or raw identifiers");
        File.WriteAllText(ledger,"{");
        bool refused = false;
        try { Refresh(); } catch (JsonException) { refused = true; }
        Assert(refused && File.ReadAllText(ledger)=="{","corrupt ledger left intact");
        result.WriteLine($"All {count} checks passed");
    }
}
