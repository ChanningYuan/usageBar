namespace UsageBar;

internal static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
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

    public TrayWindow()
    {
        Text = "usageBar";
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        FormBorderStyle = FormBorderStyle.FixedSingle;
        AutoScaleMode = AutoScaleMode.None;
        ShowInTaskbar = false;
        MaximizeBox = MinimizeBox = false;
        StartPosition = FormStartPosition.Manual;
        Controls.Add(board);
        board.RequestRefresh = RefreshBook;
        var menu = new ContextMenuStrip();
        menu.Items.Add("打开 usageBar", null, (_,_) => Reveal());
        menu.Items.Add("刷新用量", null, (_,_) => RefreshBook());
        menu.Items.Add("退出", null, (_,_) => { quit = true; Close(); });
        tray = new NotifyIcon { Text = Text, Visible = true, Icon = Icon, ContextMenuStrip = menu };
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) { if (Visible) Hide(); else Reveal(); } };
        timer.Tick += (_,_) => RefreshBook();
        Shown += (_,_) => { PositionWindow(); RefreshBook(); timer.Start(); };
        KeyPreview = true;
        KeyDown += (_,e) => { if (e.KeyCode == Keys.Escape && !board.Back()) Hide(); };
        FormClosing += (_,e) => {
            if (quit || e.CloseReason != CloseReason.UserClosing) return;
            e.Cancel = true;
            Hide();
        };
        FormClosed += (_,_) => { timer.Dispose(); tray.Dispose(); menu.Dispose(); };
    }

    void PositionWindow()
    {
        var area = Screen.FromPoint(Cursor.Position).WorkingArea;
        double scale = Math.Min(DeviceDpi / 96d, Math.Min((area.Width - 40d) / Dashboard.W, (area.Height - 80d) / Dashboard.H));
        ClientSize = new Size((int)(Dashboard.W * scale),(int)(Dashboard.H * scale));
        Location = new Point(area.Right - Width - 12, area.Bottom - Height - 12);
    }

    void Reveal()
    {
        PositionWindow();
        Show();
        Activate();
    }

    async void RefreshBook()
    {
        if (busy) return;
        busy = true;
        board.Status = "正在读取本地记录…";
        board.Invalidate();
        try
        {
            var snapshot = await Task.Run(ledger.Refresh);
            if (IsDisposed) return;
            board.Set(snapshot);
            long today = snapshot.Rows.Period(DateOnly.FromDateTime(DateTime.Today),1).SumUsage().Total;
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
