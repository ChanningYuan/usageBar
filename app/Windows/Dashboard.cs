using System.Diagnostics;
using System.Drawing.Drawing2D;
using System.Reflection;
using static UsageBar.Accounting;
using static UsageBar.Display;
using Align = System.Drawing.StringAlignment;

namespace UsageBar;

internal sealed class Dashboard : Control
{
    internal const int W=440;
    static readonly Color Ink=Hex("#222225"), Muted=Hex("#77777E"), Gray=Hex("#ECECEE"),
        Divider=Hex("#DDDDDF"), Green=Hex("#168A52"), Gold=Hex("#AB690C"), Red=Hex("#BF412F");
    static Color Hex(string s)=> ColorTranslator.FromHtml(s);
    static readonly Color[] Colors = new[] {"#DC7453","#0BA37F","#FA9E10","#0BA377","#3785FF","#7861D6","#5468FF"}.Select(Hex).ToArray();
    readonly List<Bitmap> images=[];
    readonly List<(RectangleF Area,Action Click)> targets=[];
    readonly Dictionary<string,Quota> quotas=[];
    readonly ToolTip tip=new() { InitialDelay=400 };
    readonly Dictionary<int,string> tips=[];
    Preferences prefs=new();
    Snapshot state=new([],[],[],0,0);
    string? selected;
    int days=1, scroll, maxScroll, hover=-1;
    bool chronological;
    DateTimeOffset refreshed;
    public string Status="";
    public Action? RequestRefresh, RequestSettings, LayoutChanged;
    public string? Selection => selected;
    public int Days => days;
    public bool Chronological => chronological;
    bool On(string p)=>prefs.Enabled.Contains(p);
    int RowHeight(string p)=>On(p) ? 70 : 47;
    public int LogicalHeight => selected==null ? 82 + Providers.Where(p=>!prefs.Hidden.Contains(p)).Sum(RowHeight) : 695;
    int Footer => LogicalHeight-36;
    Graphics g=null!;
    DateTimeOffset now;

    public Dashboard()
    {
        DoubleBuffered=true;
        BackColor=Color.White;
        ResizeRedraw=true;
        Size=new(W,LogicalHeight);
        foreach (string name in new[] {"claude","codex","opencode","qoder","antigravity","pi","dsh","github"})
        {
            using var stream=Assembly.GetExecutingAssembly().GetManifestResourceStream(name+".png")!;
            using var image=Image.FromStream(stream);
            images.Add(new Bitmap(image));
        }
    }
    protected override void Dispose(bool disposing)
    {
        if (disposing) { foreach (var image in images) image.Dispose(); tip.Dispose(); }
        base.Dispose(disposing);
    }
    public void Configure(Preferences p)
    {
        prefs=p;
        quotas.Clear();
        if (!p.Periods.Contains(days)) days=1;
        if (selected!=null && p.Hidden.Contains(selected)) selected=null;
        Change();
    }
    public void Set(Snapshot data)
    {
        state=data;
        refreshed=DateTimeOffset.Now;
        Status=data.Errors.Count>0 ? "部分记录读取失败" : data.Rows.Count==0 ? "等待本地用量记录" : "";
        Invalidate();
    }
    public void SetQuota(string provider,Quota value)
    {
        if (On(provider)) quotas[provider]=value;
        Invalidate();
    }
    void Change()
    {
        hover=-1; scroll=0; targets.Clear();
        if (LayoutChanged==null) Size=new(W,LogicalHeight);
        else LayoutChanged();
        Invalidate();
    }
    public bool Back()
    {
        if (selected==null) return false;
        selected=null; Change(); return true;
    }
    int Hit(Point pt)=>targets.FindIndex(t=>t.Area.Contains(pt.X*W/(float)Width,pt.Y*LogicalHeight/(float)Height));
    protected override void OnMouseMove(MouseEventArgs e)
    {
        int index=Hit(e.Location);
        if (index==hover) return;
        hover=index;
        tip.SetToolTip(this,tips.GetValueOrDefault(index,""));
        Cursor=index<0 ? Cursors.Default : Cursors.Hand;
        Invalidate();
    }
    protected override void OnMouseLeave(EventArgs e) { hover=-1; Invalidate(); }
    protected override void OnMouseWheel(MouseEventArgs e) { MoveBy(-Math.Sign(e.Delta)*72); }
    void MoveBy(int dy) { scroll=Math.Clamp(scroll+dy,0,maxScroll); Invalidate(); }
    protected override void OnMouseClick(MouseEventArgs e)
    {
        if (e.Button==MouseButtons.Left) ActivateAt(e.Location);
    }
    internal void ActivateAt(Point point)
    {
        int i=Hit(point);
        if (i>=0) targets[i].Click();
        Invalidate();
    }

    bool Target(int x,int y,int w,int h,Action callback)
    {
        targets.Add((new(x,y,w,h),callback));
        return hover==targets.Count-1;
    }
    void Box(Color c,float x,float y,float w,float h,float r=0)
    {
        if (w<=0 || h<=0) return;
        using var brush=new SolidBrush(c);
        float d=Math.Min(2*r,Math.Min(w,h));
        if (d<=1) { g.FillRectangle(brush,x,y,w,h); return; }
        using var path=new GraphicsPath();
        path.AddArc(x,y,d,d,180,90); path.AddArc(x+w-d,y,d,d,270,90);
        path.AddArc(x+w-d,y+h-d,d,d,0,90); path.AddArc(x,y+h-d,d,d,90,90);
        path.CloseFigure(); g.FillPath(brush,path);
    }
    void Label(string text,int x,int y,int w,float size,Color color,bool bold=false,Align align=Align.Near,string? face=null)
    {
        if (w<=0 || text.Length==0) return;
        using var font=new Font(face ?? (text.Any(c=>c>255) ? "Microsoft YaHei UI" : "Segoe UI"),size,
            bold ? FontStyle.Bold : FontStyle.Regular,GraphicsUnit.Pixel);
        using var brush=new SolidBrush(color);
        using var format=new StringFormat {Alignment=align,LineAlignment=Align.Center,Trimming=StringTrimming.EllipsisCharacter,
            FormatFlags=StringFormatFlags.NoWrap};
        g.DrawString(text,font,brush,new RectangleF(x,y-23,w,46),format);
    }
    void IconAt(int i,int x,int y)
    {
        if (i is 0 or 1 or 5 or 6)
        {
            Box(i==5? Ink:Colors[i],x,y,22,22,5);
            g.DrawImage(images[i],x+3,y+3,16,16);
        }
        else g.DrawImage(images[i],x,y,22,22);
    }
    void Tabs(int x,int y,int width)
    {
        Box(Hex("#E7E7E9"),x,y,width,22,5);
        for (int i=0;i<prefs.Periods.Length;i++)
        {
            int d=prefs.Periods[i], l=x+width*i/prefs.Periods.Length, r=x+width*(i+1)/prefs.Periods.Length;
            if ((selected==null || y>=39) && Target(l,y,r-l,22,()=> {days=d; scroll=0;})) Box(Divider,l,y,r-l,22,5);
            if (i>0 && d!=days && prefs.Periods[i-1]!=days) Box(Hex("#B5B5B8"),l,y+5,1,12);
            if (d==days) Box(selected==null ? Hex("#CECED0"):Color.White,l+1,y+1,r-l-2,20,5);
            Label(Preferences.Choices.First(c=>c.Days==d).Label,l,y+11,r-l,11,Ink,d==days,Align.Center);
        }
    }
    protected override void OnPaint(PaintEventArgs e)
    {
        g=e.Graphics;
        g.ScaleTransform(Width/(float)W,Height/(float)LogicalHeight);
        g.SmoothingMode=SmoothingMode.AntiAlias;
        g.TextRenderingHint=System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
        targets.Clear(); tips.Clear();
        now=DateTimeOffset.Now;
        var rows=state.Rows.SelectPeriod(DateOnly.FromDateTime(now.LocalDateTime),days,prefs.Sunday)
            .Where(r=>!prefs.Hidden.Contains(r.Provider) && (selected==null || r.Provider==selected)).ToList();
        if (selected==null) MainPanel(rows);
        else Detail(rows,selected);
        FooterBar(rows.SumUsage().Total);
        using var frame=new Pen(Divider);
        g.DrawRectangle(frame,0,0,W-1,LogicalHeight-1);
    }
    void MainPanel(List<Item> rows)
    {
        for (int b=0;b<4;b++) Box(Ink,14+4*b,22-new[]{7,11,9,6}[b],3,new[]{7,11,9,6}[b],1);
        Box(Ink,13,23,17,1.6f);
        Label("usageBar",33,17,97,13,Ink,true);
        Tabs(W-225,6,209);
        Box(Divider,0,34,W,1);
        var list=Providers.Where(p=>!prefs.Hidden.Contains(p))
            .Select(p=>(p,a:rows.Where(r=>r.Provider==p).SumUsage())).OrderByDescending(t=>t.a.Total).ToArray();
        long max=Math.Max(1,list.FirstOrDefault().a.Total);
        int y=41;
        foreach (var (p,a) in list)
        {
            int i=Array.IndexOf(Providers,p);
            if (Target(6,y,428,RowHeight(p),()=>{selected=p;chronological=false;Change();}))
                Box(Hex("#F2F3F5"),6,y,428,RowHeight(p),7);
            tips[targets.Count-1]=$"{p}   {a.Total:N0} token\n输入 {a.Input:N0}    输出 {a.Output:N0}    缓存命中 {a.Cached:N0}";
            IconAt(i,18,y+10);
            Label(p,48,y+17,179,13,Ink,true);
            string hint=state.Errors.Contains(p) ? "读取异常" : a.Total==0 ?
                (state.Found.Contains(p) ? "本期暂无用量" : "未找到记录") : a.Cached>0 ? Rate(a)+" 缓存命中" : "";
            Label(hint,221,y+17,125,10.5f,state.Errors.Contains(p)?Gold:Muted,false,Align.Far);
            Label(Short(a.Total),347,y+21,77,13,Ink,true,Align.Far,"Consolas");
            Box(Gray,50,y+29,296,4,2);
            if (a.Total>0)
            {
                float length=Math.Max(3,296f*a.Total/max);
                Box(Colors[i],50,y+29,length,4,2);
                if (a.Cached>0) Box(Color.FromArgb(92,Color.White),50,y+29,length*a.Cached/a.Total,4,2);
            }
            if (On(p)) Pills(p,y+42);
            y+=RowHeight(p);
        }
    }
    Color Severity(Limit limit,Quota q) => q.Stale(now) ? Muted : limit.Percent(now) switch { <60=>Green,<85=>Gold,_=>Red };
    void Pills(string p,int y)
    {
        if (!quotas.TryGetValue(p,out var q)) { Label("正在读取额度…",48,y+7,355,10,Muted); return; }
        if (q.Limits.Count==0) { Label(q.Note??"暂无额度",48,y+7,355,10,Muted); return; }
        int x=50, count=Math.Min(2,q.Limits.Count);
        int available=370-(q.Limits.Count>2 ? 32 : 0)-(q.Stale(now)?42:0);
        for (int i=0;i<count;i++)
        {
            var v=q.Limits[i];
            var color=Severity(v,q);
            string pct=$"{v.Percent(now):0}%";
            string reset=v.Countdown(now);
            int prefix=Math.Min(90,Math.Max(19,(int)v.Label.Sum(c=>c>255 ? 11:6)+5));
            int width=Math.Min(available/count-6,prefix+45+(reset.Length>0?64:0));
            int usable=Math.Min(prefix,width-(reset.Length>0?96:43));
            Box(Color.FromArgb(24,color),x,y,width,16,8);
            Label(v.Label,x+5,y+8,usable,10,Muted,true);
            Label(pct,x+5+usable,y+8,35,11,color,true);
            if (reset.Length>0) Label("("+reset+")",x+39+usable,y+8,width-usable-40,9.5f,Muted);
            x+=width+6;
        }
        if (q.Limits.Count>2) { Label("+"+(q.Limits.Count-2),x,y+8,29,10,Muted); x+=29; }
        if (q.Stale(now)) Label("旧记录",x,y+8,46,10,Muted);
    }

    void Detail(List<Item> rows,string p)
    {
        int i=Array.IndexOf(Providers,p);
        var brand=Colors[i];
        Box(Hex("#F1F1F2"),0,0,W,LogicalHeight);
        Target(0,0,110,39,()=>Back());
        Label("‹",9,17,24,26,brand,true);
        IconAt(i,32,8);
        Label(p,59,19,330,15,Ink,true);
        Box(Divider,0,38,W,1);
        var saved=g.Save();
        g.SetClip(new Rectangle(0,39,W,Footer-39));
        int y=49-scroll;
        var q=quotas.GetValueOrDefault(p);
        if (Quotas.Providers.Contains(p))
        {
            int h=36+Math.Max(1,q?.Limits.Count??0)*22;
            Box(Hex("#E6E6E8"),12,y,416,h,10);
            Label("账号额度",20,y+16,90,12,Muted,true);
            string meta=q==null ? "" : $"{q.Plan}   {(q.Stale(now)?"旧记录 · ":"")}{q.Captured.LocalDateTime:MM-dd HH:mm}";
            if (q!=null && q.Limits.Count>0) Label(meta,115,y+16,300,10,Muted,false,Align.Far);
            int ly=y+38;
            if (q==null || q.Limits.Count==0)
            {
                if (ly>51 && ly<Footer-12) Target(15,ly-11,401,22,()=>RequestSettings?.Invoke());
                Label(!On(p)?"点击开启账号额度":q?.Note??"正在读取额度…",20,ly,393,11,On(p)?Muted:brand);
            }
            else foreach (var v in q.Limits)
            {
                var color=Severity(v,q);
                Label(v.Label switch {"5h"=>"5 小时","7d"=>"7 天",_=>v.Label},20,ly,111,11,Muted);
                Box(Hex("#CECED1"),133,ly-3,122,6,3);
                Box(color,133,ly-3,(float)(122*v.Percent(now)/100),6,3);
                Label($"{v.Percent(now):0}%",257,ly,44,12,color,true,Align.Far);
                Label(v.Detail!=null && !v.Expired(now) ? v.Detail : v.Countdown(now,true),300,ly,117,10,Muted,false,Align.Far);
                ly+=22;
            }
            y+=h+10;
        }
        Tabs(12,y,416);
        y+=32;
        Box(Divider,0,y,W,1);
        var a=rows.SumUsage();
        Label(Short(a.Total),12,y+35,276,36,Ink,true,Align.Near,"Consolas");
        Label(Preferences.Choices.First(c=>c.Days==days).Label+"总量",13,y+65,80,12,Muted,true);
        Label(Price(Estimate(rows)),92,y+65,210,13,brand,true);
        using (var ring=new Pen(Divider,6)) g.DrawEllipse(ring,368,y+14,55,55);
        if (a.Input>0)
        {
            using var arc=new Pen(brand,6) {StartCap=LineCap.Round,EndCap=LineCap.Round};
            g.DrawArc(arc,368,y+14,55,55,-90,360f*a.Cached/a.Input);
        }
        Label(Rate(a),364,y+37,63,11,Ink,true,Align.Center);
        Label("缓存命中",364,y+51,63,9,Muted,false,Align.Center);
        y+=86;
        void Metric(int x,int pos,string symbol,string name,long count,int part)
        {
            Box(Color.White,x,pos,199,47,10);
            Box(Color.FromArgb(25,brand),x+9,pos+10,28,28,7);
            Label(symbol,x+9,pos+23,28,17,brand,true,Align.Center,"Segoe UI Symbol");
            Label(name,x+43,pos+13,145,10,Muted);
            Label(Short(count),x+43,pos+31,74,14,Ink,true,Align.Near,"Consolas");
            Label(Price(Estimate(rows,part)),x+115,pos+31,76,11,Muted);
        }
        Metric(14,y,"↓","净输入",Math.Max(0,a.Input-a.Cached-a.Written),1);
        Metric(225,y,"↑","输出",a.Output,2);
        Metric(14,y+56,"↯","缓存读",a.Cached,3);
        Metric(225,y+56,"▤","缓存写",a.Written,4);
        y+=111;
        var sections=p=="Claude Code" ? new[]{"来源","模型","会话"} : new[]{"模型","会话"};
        foreach (string section in sections)
        {
            bool sessions=section=="会话";
            var groups=rows.GroupBy(r=>sessions ? r.Session : section=="来源" ? r.Origin??"未知来源" : r.Model)
                .Select(gr=>(gr.Key,sum:gr.SumUsage(),at:gr.Max(r=>r.Day),cost:Estimate(gr)));
            var ordered=sessions && chronological ? groups.OrderByDescending(r=>r.at) : groups.OrderByDescending(r=>r.sum.Total);
            Box(Divider,14,y,412,1);
            Label("按"+section,13,y+18,59,12,Muted,true);
            Label($"{ordered.Count()} 个"+section,73,y+18,115,11,Muted);
            if (sessions)
            {
                for (int ix=0;ix<2;ix++)
                {
                    bool byTime=ix==1; int sx=347+ix*40;
                    if (y>=39 && y+30<Footer) Target(sx,y+7,40,22,()=>chronological=byTime);
                    if (byTime==chronological) Box(brand,sx,y+9,39,18,5);
                    Label(byTime?"时间":"用量",sx,y+18,39,11,byTime==chronological?Color.White:Muted,true,Align.Center);
                }
            }
            y+=32;
            foreach (var item in ordered)
            {
                int h=sessions?36:25;
                if (y+h>=39 && y<Footer)
                {
                    if (!sessions) Box(brand,17,y+10,7,7,3.5f);
                    Label(sessions?"会话 "+item.Key[..8]:item.Key,sessions?13:28,y+12,184,12,Ink,true);
                    if (sessions) Label($"{item.at:yyyy-MM-dd}",13,y+28,180,10,Muted);
                    Label(Short(item.sum.Total),208,y+12,80,12,Ink,true,Align.Far,"Consolas");
                    Box(Color.FromArgb(22,Green),300,y+4,49,17,5);
                    Label(Rate(item.sum),300,y+12,49,10,Green,true,Align.Center);
                    Label(Price(item.cost),349,y+12,76,11,Muted,false,Align.Far);
                }
                y+=h;
            }
            y+=5;
        }
        if (rows.Count==0) Label("本期暂无用量记录",15,y+15,409,13,Muted,false,Align.Center);
        maxScroll=Math.Max(0,y+scroll-Footer);
        g.Restore(saved);
        if (scroll>maxScroll) { scroll=maxScroll; Invalidate(); }
        if (maxScroll>0)
        {
            int h=Math.Max(24,605*605/(maxScroll+605));
            Box(Hex("#B0B0B4"),435,44+(605-h)*scroll/(float)maxScroll,3,h,2);
        }
    }
    void FooterBar(long total)
    {
        int y=Footer+18;
        Box(Divider,0,Footer,W,1);
        if (selected==null) Label("合计  "+(total==0?"0":Short(total)),11,y,146,12,Ink,true);
        var age=now-refreshed;
        string label=Status.Length>0 ? Status : age.TotalMinutes<1?"刚刚刷新":$"{(int)age.TotalMinutes} 分钟前 刷新";
        Label(label,125,y,185,11,Status.Contains("失败")?Gold:Muted,false,Align.Center);
        if (selected==null)
        {
            Target(347,y-14,29,28,()=>Process.Start(new ProcessStartInfo("https://github.com/ChanningYuan/usageBar"){UseShellExecute=true}));
            g.DrawImage(images[7],355,y-7,14,14);
        }
        Target(377,y-15,29,30,()=>RequestSettings?.Invoke());
        tips[targets.Count-1]="偏好设置 · 账号额度";
        Target(406,y-15,32,30,()=>RequestRefresh?.Invoke());
        tips[targets.Count-1]="刷新用量与额度 (Ctrl+R)";
        Label("⚙",377,y,29,17,Muted,false,Align.Center,"Segoe UI Symbol");
        Label("↻",406,y,32,19,Muted,false,Align.Center,"Segoe UI Symbol");
    }
}
