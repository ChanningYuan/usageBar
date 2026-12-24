namespace UsageBar;

internal sealed class Settings : Form
{
    public Preferences Value { get; private set; }
    readonly CheckedListBox limits = new(), periods = new(), tools = new();
    readonly CheckBox sunday = new(), command = new();
    public Settings(Preferences p)
    {
        Value = p;
        Text = "usageBar  ·  偏好设置";
        AutoScaleMode = AutoScaleMode.Dpi;
        Font = new Font("Microsoft YaHei UI",9);
        ClientSize = new Size(500,560);
        FormBorderStyle = FormBorderStyle.FixedDialog;
        StartPosition = FormStartPosition.CenterParent;
        MaximizeBox = MinimizeBox = false;
        void Caption(string text,int x,int y,int width,int height=25) =>
            Controls.Add(new Label {Text=text,Bounds=new Rectangle(x,y,width,height)});
        void CheckList(CheckedListBox c,int x,int y,int w,int h)
        {
            c.Bounds=new(x,y,w,h);
            c.CheckOnClick=true;
            c.IntegralHeight=false;
            Controls.Add(c);
        }
        void ButtonAt(string title,int x,int y,int width,Action click)
        {
            var b = new Button {Text=title,Bounds=new Rectangle(x,y,width,32)};
            b.Click += (_,_)=>click();
            Controls.Add(b);
        }
        Caption("账号额度   ·   勾选并保存即授权以下读取",18,14,452);
        CheckList(limits,18,38,464,89);
        string[] desc = ["Claude Code    读取本机状态栏，或选择下方命令查询",
            "Codex    使用已登录的 Codex 联网查询",
            "Qoder CLI    读取最近一次本机额度记录",
            "Antigravity    调用已登录的 agy 联网查询"];
        for (int i=0;i<4;i++) limits.Items.Add(desc[i],p.Enabled.Contains(Quotas.Providers[i]));
        command.Text="Claude 改用命令查询（会启动 Claude 并联网）";
        command.Bounds=new(18,132,460,24);
        command.Checked=p.ClaudeCommand;
        Controls.Add(command);
        ButtonAt("接入 Claude 状态栏",18,161,166,()=>ChangeStatus(true));
        ButtonAt("移除本程序的状态栏",192,161,166,()=>ChangeStatus(false));
        Caption("状态栏模式只保存额度。已有其他状态栏时不会覆盖，可选择命令查询。\n联网查询每 10 分钟运行，也可手动刷新。未开启时不会调用这些工具。",18,202,470,48);
        Caption("时间标签（最多 5 个）",18,255,220);
        Caption("显示的工具",260,255,208);
        CheckList(periods,18,280,220,158);
        CheckList(tools,260,280,222,158);
        foreach (var (n,name) in Preferences.Choices) periods.Items.Add(name,p.Periods.Contains(n));
        foreach (var tool in Accounting.Providers) tools.Items.Add(tool,!p.Hidden.Contains(tool));
        periods.ItemCheck += (_,e)=> { if (e.Index==0) e.NewValue=CheckState.Checked; };
        sunday.Text="每周从周日开始（默认周一）";
        sunday.Checked=p.Sunday;
        sunday.Bounds=new(18,446,430,27);
        Controls.Add(sunday);
        Caption("合计只统计勾选的工具。取消勾选不会清除历史用量。",18,477,465);
        ButtonAt("取消",282,512,92,Close);
        ButtonAt("保存",390,512,92,Save);
    }

    void ChangeStatus(bool add)
    {
        string action = add ? "写入当前程序的位置。Claude 会调用它显示并保存额度。移走程序前请先移除接入。" :
            "移除由当前程序添加的状态栏命令。";
        if (MessageBox.Show(this,"将修改 Claude Code 用户设置，"+action+"\n此操作立即生效，需重新打开 Claude Code。","Claude 状态栏",
            MessageBoxButtons.OKCancel)!=DialogResult.OK) return;
        try
        {
            if (!ClaudeStatus.Configure(ClaudeStatus.DirectoryName,Application.ExecutablePath,add))
            {
                MessageBox.Show(this,"已有其他状态栏，保留原设置。可勾选命令查询。");
                return;
            }
            limits.SetItemChecked(0,add);
            command.Checked=false;
            MessageBox.Show(this,add ? "已接入，请保存并重新打开 Claude Code，等待首次回复。" : "已移除，请保存。");
        }
        catch (Exception) { MessageBox.Show(this,"无法修改 Claude 设置，请检查配置格式与写入权限。"); }
    }

    void Save()
    {
        if (periods.CheckedItems.Count > 5 || tools.CheckedItems.Count == 0)
        { MessageBox.Show(this,"最多保留 5 个时间标签，至少显示 1 个工具。"); return; }
        Value = new Preferences {
            Enabled = limits.CheckedIndices.Cast<int>().Select(i=>Quotas.Providers[i]).ToHashSet(),
            Hidden = Accounting.Providers.Except(tools.CheckedItems.Cast<string>()).ToHashSet(),
            Periods = periods.CheckedIndices.Cast<int>().Select(i=>Preferences.Choices[i].Days).ToArray(),
            Sunday=sunday.Checked, ClaudeCommand=command.Checked
        };
        try { Preferences.Store(Preferences.FileName,Value); DialogResult=DialogResult.OK; }
        catch (Exception) { MessageBox.Show(this,"未能保存设置，请检查目录权限。"); }
    }
}
