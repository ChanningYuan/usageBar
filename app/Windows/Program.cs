namespace UsageBar;

internal static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        if (args is ["--claude-statusline"])
        {
            try
            {
                using var input = Console.OpenStandardInput();
                using var output = new StreamWriter(Console.OpenStandardOutput(),new System.Text.UTF8Encoding(false));
                output.WriteLine(ClaudeStatus.Capture(ClaudeStatus.DirectoryName,input));
                return 0;
            }
            catch { return 1; }
        }
        ApplicationConfiguration.Initialize();
        if (args is ["--verify"]) return Checks.Run();
        using var mutex = new Mutex(true,@"Local\usageBar-Windows",out bool first);
        if (!first)
        {
            MessageBox.Show("usageBar 已在运行，点击任务栏时钟旁的图标即可打开。","usageBar");
            return 0;
        }
        using var window = new TrayWindow();
        Application.Run(window);
        return 0;
    }
}

internal sealed class TrayWindow : Form
{
    readonly Ledger ledger = new(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"usageBar"));
    readonly Dashboard board = new() { Dock = DockStyle.Fill };
    readonly System.Windows.Forms.Timer timer = new() { Interval = 60000 };
    readonly NotifyIcon tray;
    bool quit, busy;
    Preferences settings = new();
    readonly System.Windows.Forms.Timer clock = new() { Interval = 1000 };
    readonly HashSet<string> reading = [];
    DateTimeOffset nextQuota;

    public TrayWindow()
    {
        Text = "usageBar";
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        FormBorderStyle = FormBorderStyle.None;
        AutoScaleMode = AutoScaleMode.None;
        ShowInTaskbar = false;
        MaximizeBox = MinimizeBox = false;
        StartPosition = FormStartPosition.Manual;
        Controls.Add(board);
        try { settings=Preferences.Load(Preferences.FileName); }
        catch { MessageBox.Show("偏好设置读取失败。本次关闭额度查询，原文件未改动。","usageBar"); }
        board.Configure(settings);
        board.RequestRefresh = () => RefreshBook(true);
        board.RequestSettings = PreferencesDialog;
        board.LayoutChanged = PositionWindow;
        clock.Tick += (_,_)=> { if (Visible) board.Invalidate(); };
        var menu = new ContextMenuStrip();
        menu.Items.Add("打开 usageBar", null, (_,_) => Reveal());
        menu.Items.Add("刷新用量和额度", null, (_,_) => RefreshBook(true));
        menu.Items.Add("偏好设置与账号额度", null, (_,_) => { Reveal(); PreferencesDialog(); });
        menu.Items.Add("退出", null, (_,_) => { quit = true; Close(); });
        tray = new NotifyIcon { Text = Text, Visible = true, Icon = Icon, ContextMenuStrip = menu };
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) { if (Visible) Hide(); else Reveal(); } };
        timer.Tick += (_,_) => RefreshBook();
        Shown += (_,_) => { PositionWindow(); RefreshBook(); timer.Start(); clock.Start(); };
        KeyPreview = true;
        KeyDown += (_,e) => {
            if (e.KeyCode == Keys.Escape && !board.Back()) Hide();
            if (e.Control && e.KeyCode == Keys.R) RefreshBook(true);
        };
        FormClosing += (_,e) => {
            if (quit || e.CloseReason != CloseReason.UserClosing) return;
            e.Cancel = true;
            Hide();
        };
        FormClosed += (_,_) => { timer.Dispose(); clock.Dispose(); tray.Dispose(); menu.Dispose(); };
    }

    void PositionWindow()
    {
        var area = Screen.FromPoint(Cursor.Position).WorkingArea;
        double scale = Math.Min(DeviceDpi / 96d, Math.Min((area.Width - 40d) / Dashboard.W, (area.Height - 80d) / board.LogicalHeight));
        ClientSize = new Size((int)(Dashboard.W * scale),(int)(board.LogicalHeight * scale));
        Location = new Point(area.Right - Width - 12, area.Bottom - Height - 12);
    }

    void Reveal()
    {
        PositionWindow();
        Show();
        Activate();
    }

    void PreferencesDialog()
    {
        using var dialog = new Settings(settings);
        if (dialog.ShowDialog(this)!=DialogResult.OK) return;
        settings = dialog.Value;
        board.Configure(settings);
        RefreshBook(true);
    }

    void FetchQuotas(bool force)
    {
        if (!force && DateTimeOffset.Now < nextQuota) return;
        nextQuota = DateTimeOffset.Now.AddMinutes(10);
        foreach (var provider in Quotas.Providers.Where(settings.Enabled.Contains))
            Fetch(provider,settings);
    }

    async void Fetch(string provider, Preferences captured)
    {
        if (!reading.Add(provider)) return;
        var result = await Task.Run(()=>QuotaReader.Read(provider,captured.ClaudeCommand));
        reading.Remove(provider);
        if (IsDisposed) return;
        if (settings == captured) board.SetQuota(provider,result);
        else if (settings.Enabled.Contains(provider)) Fetch(provider,settings);
    }

    async void RefreshBook(bool force = false)
    {
        FetchQuotas(force);
        if (busy) return;
        busy = true;
        board.Status = "正在读取本地记录…";
        board.Invalidate();
        try
        {
            var snapshot = await Task.Run(ledger.Refresh);
            if (IsDisposed) return;
            board.Set(snapshot);
            long today = snapshot.Rows.Where(r=>!settings.Hidden.Contains(r.Provider)).Period(DateOnly.FromDateTime(DateTime.Today),1).SumUsage().Total;
            tray.Text = snapshot.Errors.Count > 0 ? "usageBar · 部分记录未能读取" :
                snapshot.Rows.Count == 0 ? "usageBar · 等待本地记录" : $"usageBar · 今日 {today:N0} token";
        }
        catch (Exception)
        {
            board.Status = "账本读取或保存失败，未更新数据";
            tray.Text = "usageBar · 账本更新失败";
        }
        finally { busy = false; if (!IsDisposed) board.Invalidate(); }
    }
}
