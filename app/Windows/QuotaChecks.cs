using System.Drawing.Imaging;
using System.Text;
using System.Text.Json;

namespace UsageBar;

internal static class QuotaChecks
{
    public static void Verify(string home, Action<bool,string> check)
    {
        var now=DateTimeOffset.Now;
        var date=new DateOnly(2026,3,1);
        var test=Enumerable.Range(0,10).Select(i=>new Item("Codex","day",date.AddDays(-i),"test",new Amount(1,0))).ToList();
        check(test.SelectPeriod(date,-1,false).Single().Day==date.AddDays(-1),"yesterday only");
        check(test.SelectPeriod(date,-7,false).Count()==7,"Monday calendar week");
        check(test.SelectPeriod(date,-7,true).Count()==1,"optional Sunday calendar week");
        check(test.SelectPeriod(date,-30,false).Count()==1,"month boundary");
        check(test.SelectPeriod(date.AddDays(-1),-7,false).Count()==6,"Saturday week excludes preceding Sunday");
        check(Display.Short(8400000)=="8.4M" && Display.Short(860000)=="860.0K","compact numbers");
        check(new Preferences().Periods.SequenceEqual(new[]{1,-1,-7,-30,0}),"Mac default periods");
        var pref=new Preferences {Enabled=Quotas.Providers.ToHashSet()};
        string file=Path.Combine(home,"pref.json");
        Preferences.Store(file,pref);
        check(Preferences.Load(file).Enabled.SetEquals(pref.Enabled),"quota preferences roundtrip");
        check(Transcripts.ClaudeOrigin("msg_demo","claude-sonnet").StartsWith("官方") &&
            Transcripts.ClaudeOrigin("msg_vrtx_test","claude-sonnet").StartsWith("中转") &&
            Transcripts.ClaudeOrigin("msg_test","other").StartsWith("中转"),"Claude origin classification");
        var reset=now.AddHours(2.5).ToUnixTimeSeconds();
        var end=now.AddDays(3.5).ToUnixTimeSeconds();
        var input=new {rate_limits=new {
            five_hour=new {used_percentage=36,resets_at=reset},
            seven_day=new {utilization=68,resets_at=end}},other="PRIVATE-FIELD"};
        string dir=Path.Combine(home,"claude-settings");
        Directory.CreateDirectory(dir);
        string cf=Path.Combine(dir,"settings.json");
        File.WriteAllText(cf,"""{"unrelated":1}""");
        check(ClaudeStatus.Configure(dir,@"C:\Tools A\usageBar.exe",true),"status command installed in synthetic profile");
        check(ClaudeStatus.Configure(dir,@"C:\Tools A\usageBar.exe",false) && File.ReadAllText(cf)=="""{"unrelated":1}""","reversible setup");
        string existing="""{"statusLine":{"type":"command","command":"existing"}}""";
        File.WriteAllText(cf,existing);
        check(!ClaudeStatus.Configure(dir,"other.exe",true) && File.ReadAllText(cf)==existing,"do not overwrite custom status line");
        using (var stream=new MemoryStream(JsonSerializer.SerializeToUtf8Bytes(input)))
            check(ClaudeStatus.Capture(dir,stream).Contains("36%"),"Claude status line projection");
        check(!File.ReadAllText(ClaudeStatus.Cache(dir)).Contains("PRIVATE-FIELD"),"status line private fields not persisted");
        var claude=ClaudeStatus.Read(dir);
        check(claude.Limits.Count==2 && claude.Limits[1].Used==68,"Claude two windows");
        check(claude.Limits[0].Percent(now.AddHours(4))==0,"already reset");
        check(Quotas.ClaudeText("Current session: 3% used\nCurrent week (all models): 48% used\nCurrent week (Opus): 12% used",now).Limits.Count==3,"Claude command windows");
        var result=new {rateLimitsByLimitId=new {
            dedicated=new {limitId="other",limitName="test-Spark",primary=new {usedPercent=99,windowDurationMins=300}},
            codex=new {limitId="codex",primary=new {usedPercent=22,windowDurationMins=300,resetsAt=reset},
                secondary=new {usedPercent=91,windowDurationMins=10080,resetsAt=end}}}};
        var codex=Quotas.Codex(JsonSerializer.SerializeToElement(result),now);
        check(codex.Limits.Count==3 && codex.Limits[0].Label=="5h" && codex.Limits[1].Label=="7d" &&
              codex.Limits[2].Label.Contains("Spark"),"Codex main and model pools");
        check(Quotas.Codex(JsonSerializer.SerializeToElement(new {rateLimits=result.rateLimitsByLimitId.codex}),now)
            .Limits.Count==2,"Codex legacy response");
        string frames="{\"id\":1,\"result\":{}}\n{\"method\":\"event\"}\n"+JsonSerializer.Serialize(new {id=2,result})+"\n";
        using var sent=new MemoryStream();
        using var send=new StreamWriter(sent,new UTF8Encoding(false));
        using var read=new StreamReader(new MemoryStream(Encoding.UTF8.GetBytes(frames)));
        var rpc=Task.Run(()=>QuotaReader.Rpc(send,read,CancellationToken.None)).GetAwaiter().GetResult();
        check(rpc.Limits.Count==3 && Encoding.UTF8.GetString(sent.ToArray()).Contains("account/rateLimits/read"),"Codex protocol ignores notifications");
        var agy=Quotas.Antigravity(JsonSerializer.SerializeToElement(new {command=new {data=new {groups=new[] {
            new {name="Gemini Models",buckets=new object[] {
                new {window="weekly",remaining_fraction=.68,reset_time=end},
                new {window="5h",remainingFraction=.8,resetTime=reset},
                new {disabled=true,remaining_fraction=.7},new {remaining_fraction=1.1},new {window="5h"}}}
        }}}}),now);
        check(agy.Limits.Count==2 && agy.Limits[0].Label=="Gemini 5h" && Math.Abs(agy.Limits[0].Used-20)<.01,"Antigravity remaining to used");
        check(agy.Limits[1].Reset?.ToUnixTimeSeconds()==end,"weekly reset");
        var runs=Path.Combine(home,".qoder/logs/runs/2026-sample");
        Directory.CreateDirectory(runs);
        string prefix=now.ToString("O")+" [qoderApi] GET quota/usage response: ";
        string latest=prefix+JsonSerializer.Serialize(new {userType="teams",expiresAt=now.AddDays(16.3).ToUnixTimeMilliseconds(),
            userQuota=new {total=5000,used=1450},addOnQuota=new {total=200,used=200},orgResourcePackage=new {cap=4000,used=2000}});
        File.WriteAllLines(Path.Combine(runs,"qodercli.log"),[now.AddDays(-1).ToString("O")+" quota/usage response: {}",latest,prefix+"{"]);
        var qoder=Quotas.ReadQoder(home);
        check(qoder.Limits.Count==3 && Math.Abs(qoder.Limits[0].Used-29)<.01 && qoder.Limits[1].Used==100 && qoder.Limits[2].Used==50,"Qoder latest valid, exhausted add-on and shared cap");
        check(qoder.Limits[0].Reset!=null && qoder.Limits[1].Reset==null,"Qoder reset attribution");
        check(Quotas.QoderLine(prefix+"""{"userQuota":{"total":0,"used":2}}""")?.Limits.Count==0,"invalid cap not zero percent");
        check(Quotas.QoderLine(prefix+"{")==null,"truncated Qoder line");
        check(qoder.Stale(now.AddHours(2)),"stale records marked");
        check(Quotas.Claude(JsonSerializer.SerializeToElement(new {}),now).Limits.Count==0,"missing data is not zero");
        var today=DateOnly.FromDateTime(now.LocalDateTime);
        var samples=new List<Item>();
        void Add(string provider,int index,string model,long net,long output,long cached,long written=0) =>
            samples.Add(new(provider,Fields.Hash("mock"+provider+index),today,model,new Amount(net+cached+written,output,cached,written),index==1 ? "官方直连 (Anthropic)" : "中转 / 代理"));
        Add("Claude Code",1,"claude-sonnet-4-6",710000,260000,5700000,690000);
        Add("Claude Code",2,"claude-opus-4-6",132000,68000,710000,130000);
        Add("Codex",3,"gpt-4.1",800000,220000,5180000);
        Add("DeepSeek Harness",4,"deepseek-flash",2580000,600000,1320000);
        Add("Antigravity",5,"gemini",900000,140000,2560000);
        Add("Pi",6,"pi",1770000,300000,1130000);
        Add("Qoder CLI",7,"qoder",1960000,400000,740000);
        Add("OpenCode",8,"opencode",310000,92000,458000);
        check(Display.Estimate(samples.Where(r=>r.Provider=="Codex"))>0 && Display.Estimate(samples)==null,"only price known models");
        var priced=samples.Where(r=>r.Provider=="Claude Code").ToList();
        check(Math.Abs(Enumerable.Range(1,4).Sum(i=>Display.Estimate(priced,i)??0) - (Display.Estimate(priced)??-1))<.000001,"detail price components");
        using var board=new Dashboard();
        board.Configure(pref);
        board.Set(new Snapshot(samples,Accounting.Providers.ToHashSet(),[],0,0));
        board.SetQuota("Claude Code",claude); board.SetQuota("Codex",codex);
        board.SetQuota("Qoder CLI",qoder); board.SetQuota("Antigravity",agy);
        board.Status="模拟数据";
        void Draw(string? path=null)
        {
            using var bitmap=new Bitmap(board.Width,board.Height);
            board.DrawToBitmap(bitmap,board.ClientRectangle);
            if (path!=null)
            {
                using var output=File.Open(path,FileMode.CreateNew,FileAccess.Write);
                bitmap.Save(output,ImageFormat.Png);
            }
            check(bitmap.GetPixel(307,14).A==255,"dashboard render "+(path??"controls"));
        }
        Draw("preview.png");
        board.ActivateAt(new(278,16));
        check(board.Days==-1,"yesterday control");
        board.ActivateAt(new(238,16));
        Draw();
        board.ActivateAt(new(120,62));
        check(board.Selection=="Claude Code","tool selection");
        Draw("detail.png");
        board.ActivateAt(new(405,560));
        check(board.Chronological,"sort sessions by time");
        board.ActivateAt(new(193,149));
        check(board.Days==-7,"detail week tab");
        check(board.Back() && board.Selection==null && board.Days==-7,"back retains calendar period");
        Draw();
        bool refreshed=false,settings=false;
        board.RequestRefresh=()=>refreshed=true;
        board.RequestSettings=()=>settings=true;
        board.ActivateAt(new(420,board.Height-17));
        board.ActivateAt(new(385,board.Height-17));
        check(refreshed && settings,"footer controls");
    }
}
