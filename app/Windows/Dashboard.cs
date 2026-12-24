using System.Drawing.Drawing2D;
using System.Reflection;
using static UsageBar.Accounting;

namespace UsageBar;

internal sealed class Dashboard : Control
{
    internal const int W = 462, H = 584;
    static readonly Color Ink = Color.FromArgb(28,36,48), Muted = Color.FromArgb(90,103,123),
        Tint = Color.FromArgb(238,242,247), Accent = Color.FromArgb(31,91,208), Warn = Color.FromArgb(171,73,18);
    static readonly Color[] Colors = new[] {"#D67250","#079876","#C68009","#10A377","#3488FF","#7861D6","#5468FF"}
        .Select(c => ColorTranslator.FromHtml(c)).ToArray();
    static readonly string[] Icons = ["claude","codex","opencode","qoder","antigravity","pi","dsh"];
    readonly List<Bitmap> images = [];
    readonly List<(RectangleF Area,Action Click)> targets = [];
    Snapshot state = new([],[],[],0,0);
    string? selected;
    bool sessions;
    int days = 1, page;
    public string Status = "准备读取…";
    public Action? RequestRefresh;
    internal (int Days, string? Provider, bool BySession) View => (days,selected,sessions);
    public Dashboard()
    {
        DoubleBuffered = true;
        BackColor = Color.White;
        Size = new Size(W,H);
        ResizeRedraw = true;
        foreach (var iconName in Icons)
        {
            using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream(iconName + ".png")!;
            using var image = Image.FromStream(stream);
            images.Add(new Bitmap(image));
        }
    }
    protected override void Dispose(bool disposing)
    {
        if (disposing) foreach (var image in images) image.Dispose();
        base.Dispose(disposing);
    }

    public void Set(Snapshot data)
    {
        state = data;
        Status = data.Errors.Count > 0 ? "部分记录读取失败，数字可能不全" :
            data.Rows.Count == 0 ? "等待工具生成本地用量记录" :
            $"{DateTime.Now:HH:mm:ss} 已刷新" + (data.Missing > 0 ? "  ·  含历史记录" : "");
        Invalidate();
    }
    public bool Back()
    {
        if (selected == null) return false;
        selected = null;
        page = 0;
        Invalidate();
        return true;
    }
    Action? Hit(Point pt) => targets.FirstOrDefault(x => x.Area.Contains(pt.X * W / (float)Width,pt.Y * H / (float)Height)).Click;
    protected override void OnMouseMove(MouseEventArgs e) => Cursor = Hit(e.Location) == null ? Cursors.Default : Cursors.Hand;
    protected override void OnMouseClick(MouseEventArgs e)
    {
        if (e.Button == MouseButtons.Left) ActivateAt(e.Location);
    }
    internal void ActivateAt(Point location)
    {
        Hit(location)?.Invoke();
        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        g.ScaleTransform(Width / (float)W,Height / (float)H);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
        targets.Clear();
        void Box(Color color, float x, float y, float w, float h, float radius = 0)
        {
            if (w <= 0) return;
            using var brush = new SolidBrush(color);
            if (radius <= 0 || w <= radius * 2) { g.FillRectangle(brush,x,y,w,h); return; }
            float d = radius * 2;
            using var path = new GraphicsPath();
            path.AddArc(x,y,d,d,180,90); path.AddArc(x+w-d,y,d,d,270,90);
            path.AddArc(x+w-d,y+h-d,d,d,0,90); path.AddArc(x,y+h-d,d,d,90,90);
            path.CloseFigure();
            g.FillPath(brush,path);
        }
        void Label(string text, int x, int y, int w, float size, Color color, bool bold = false,
            StringAlignment align = StringAlignment.Near)
        {
            using var font = new Font(text.Any(c => c > 255) ? "Microsoft YaHei UI" : "Segoe UI",
                size,bold ? FontStyle.Bold : FontStyle.Regular,GraphicsUnit.Pixel);
            using var brush = new SolidBrush(color);
            using var format = new StringFormat { Alignment = align, LineAlignment = StringAlignment.Center,
                Trimming = StringTrimming.EllipsisCharacter, FormatFlags = StringFormatFlags.NoWrap };
            g.DrawString(text,font,brush,new RectangleF(x,y-20,w,40),format);
        }
        void Button(string title, int x, int y, int w, Action press, bool active = false)
        {
            targets.Add((new(x,y-16,w,32),press));
            if (active) Box(Accent,x,y-15,w,30,7);
            Label(title,x,y,w,13,active ? Color.White : Accent,true,StringAlignment.Center);
        }
        string Ratio(Amount a) => a.Input == 0 ? "" : $"缓存命中 {100d * a.Cached / a.Input:F1}%";
        var rows = state.Rows.Period(DateOnly.FromDateTime(DateTime.Today),days)
            .Where(r => selected == null || r.Provider == selected).ToList();
        var sum = rows.SumUsage();
        if (selected == null) Label("usageBar",18,28,148,21,Ink,true);
        else Button("‹  全部工具",12,28,98,() => Back());
        int x = 184;
        foreach (var (period,title) in new[] { (1,"今日"), (7,"近 7 天"), (30,"近 30 天"), (0,"累计") })
        {
            int w = period == 30 ? 74 : 62;
            Button(title,x,28,w,() => { days = period; page = 0; },days == period);
            x += w + 1;
        }
        Box(Tint,18,56,W-36,78,12);
        Label(selected ?? "总用量",30,78,220,13,Muted,true);
        Label(rows.Count == 0 ? "—" : sum.Total.ToString("N0"),28,108,265,26,Ink,true);
        Label("token",296,78,133,13,Muted,false,StringAlignment.Far);
        Label(Ratio(sum),274,108,155,13,Muted,false,StringAlignment.Far);
        if (selected == null)
        {
            var tools = Providers.Select((p,i) => (p,i,a: rows.Where(r => r.Provider == p).SumUsage()))
                .OrderByDescending(v => v.a.Total).ToList();
            long max = Math.Max(1, tools[0].a.Total);
            int y = 145;
            foreach (var (p,i,a) in tools)
            {
                bool error = state.Errors.Contains(p);
                string hint = error ? "读取异常" : a.Total > 0 ? Ratio(a) :
                    state.Found.Contains(p) ? "本期暂无用量" : "未找到记录";
                targets.Add((new(12,y,438,55),() => { selected = p; page = 0; sessions = false; }));
                if (i is 0 or 1 or 5 or 6)
                {
                    Box(i == 5 ? Ink : Colors[i],20,y+10,32,32,8);
                    g.DrawImage(images[i],25,y+15,22,22);
                }
                else g.DrawImage(images[i],20,y+10,32,32);
                Label(p,60,y+18,160,14,Ink,true);
                Label(hint,214,y+18,112,11.5f,error ? Warn : Muted,false,StringAlignment.Far);
                Label(a.Total > 0 ? a.Total.ToString("N0") : "—",320,y+18,110,13,Ink,true,StringAlignment.Far);
                Label("›",434,y+18,23,17,Muted);
                Box(Tint,63,y+35,361,5,2);
                if (a.Total > 0) Box(Colors[i],63,y+35,Math.Max(3,361f*a.Total/max),5,2);
                y += 56;
            }
        }
        else
        {
            Button("按模型",18,162,80,() => { sessions = false; page = 0; },!sessions);
            Button("按会话",102,162,80,() => { sessions = true; page = 0; },sessions);
            Label($"输入 {sum.Input:N0}   输出 {sum.Output:N0}",184,162,260,12,Muted,false,StringAlignment.Far);
            var groups = rows.GroupBy(r => sessions ? r.Session : r.Model)
                .Select(gp => (gp.Key, amount: gp.SumUsage(), latest: gp.Max(r => r.Day)))
                .OrderByDescending(v => v.amount.Total).ToList();
            int pages = Math.Max(1,(groups.Count + 5) / 6);
            page = Math.Min(page,pages-1);
            int y = 195;
            foreach (var v in groups.Skip(page*6).Take(6))
            {
                Label(sessions ? $"会话 {v.Key[..8]}   ·   {v.latest:MM-dd}" : v.Key,19,y+8,276,15,Ink,true);
                Label(v.amount.Total.ToString("N0"),288,y+8,154,15,Ink,true,StringAlignment.Far);
                Label($"输入 {v.amount.Input:N0}    输出 {v.amount.Output:N0}    {Ratio(v.amount)}",19,y+30,425,12,Muted);
                Box(Tint,20,y+48,422,1);
                y += 52;
            }
            if (groups.Count == 0) Label(state.Errors.Contains(selected) ? "读取异常，请检查记录是否可用" :
                "本期没有用量记录，可切换到累计查看",10,297,442,14,Muted,false,StringAlignment.Center);
            if (page > 0) Button("上一页",20,522,84,() => page--);
            if (pages > 1) Label($"{page+1} / {pages}",176,522,110,13,Muted,false,StringAlignment.Center);
            if (page+1 < pages) Button("下一页",355,522,84,() => page++);
        }
        Box(Tint,0,542,W,1);
        Label(Status,18,562,347,12,state.Errors.Count > 0 || Status.Contains("失败") ? Warn : Muted);
        Button("刷新",375,562,70,() => RequestRefresh?.Invoke());
    }
}
