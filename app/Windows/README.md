# usageBar for Windows · 本地用量预览版

Windows 11 上，普通 Intel / AMD 电脑用 x64，Arm 电脑用 arm64。双击对应的 usageBar.exe，第一次打开会扫描当前 Windows 用户的记录。关闭面板后，从时钟旁的 usageBar 图标重新打开。右键图标可刷新或退出。未签名的测试包只用于预览。

面板默认显示今日、昨日、本周、本月和累计用量。本周默认从周一开始。在偏好设置中可以换成近 7 天、近 30 天，最多显示 5 个标签。点击工具查看账号额度、用量组成、按模型和会话汇总，滚轮可查看长列表。输入包含缓存读取和写入，输出包含工具单独报告的推理量。缓存命中率为缓存读取量除以总输入量。日期按 Windows 本地时间计算，近 7 天包含今天。没有记录时显示横线。

| 工具 | 默认记录目录（相对当前用户目录） | 统计处理 |
| --- | --- | --- |
| Claude Code | .claude/projects | 同文件重复消息只计一次，含子任务 |
| Codex | .codex/sessions 和 .codex/archived_sessions | 解压旧记录，按累计值算增量，处理分叉与计数重启 |
| OpenCode | .local/share/opencode/opencode.db | 只读数据库，包含未写回主库的已提交记录 |
| Qoder CLI | .qoder/projects 和 .qoder/logs/sessions | 同一请求跨文件去重，只计保存了会话的调用 |
| Antigravity | .gemini 下的 antigravity、antigravity-cli、antigravity-ide 和 antigravity-acp | 优先读 conversations 数据库，无用量时读取 brain 中的会话记录 |
| Pi | .pi/agent/sessions | 跳过复制的旧会话，工具调用与摘要单列 |
| DeepSeek Harness | .dsh/sessions | 选择最新一代会话，含压缩记录，合并同一步的重复写入 |

可读取应用启动时已存在的 CLAUDE_CONFIG_DIR、CODEX_HOME、XDG_DATA_HOME、PI_CODING_AGENT_DIR、PI_CODING_AGENT_SESSION_DIR、DSH_HOME 绝对路径设置。只统计当前电脑可读的文件。运行在远程机器、其他 Windows 账户或独立 Linux 子系统里的记录不会自动同步。工具本身未记录用量的请求无法补算。支持下列可选额度来源。用量统计无需开启联网额度。

## 账号额度

点击右下角齿轮勾选需要的来源并保存。每 10 分钟更新已开启的额度，也可手动刷新。百分比表示已用，过了重置时间会显示已重置，超过 30 分钟的本地记录标为旧记录。账号额度独立于日期筛选，不是所选周期的历史额度。

- Codex 调用本机已登录的 [Codex](https://developers.openai.com/codex/app-server) 查询主额度及独立模型额度。支持独立程序和标准 npm 安装路径。
- Claude Code 可在设置中接入[状态栏](https://code.claude.com/docs/en/statusline)。确认后只添加本程序的状态栏命令，已有自定义状态栏时不会覆盖。Claude 首次回复后才可能提供额度。移动或删除程序前请先在设置中移除此命令。也可以选择通过 Claude 命令查询，程序会启动已安装的 Claude 并请求 /usage。命令输出没有重置时间时只显示比例。
- Qoder CLI 使用最近一次本机日志里的套餐、加购、组织共享额度，显示记录采集时间，不代表实时余额。
- Antigravity 调用本机已登录的 [agy usage](https://antigravity.google/docs/cli/commands/usage/) 读取分组额度。需支持该命令的版本和账号。
- OpenCode、Pi、DeepSeek Harness 与 Mac 版相同，仅统计用量。等效花费使用项目内置价格快照，仅对有匹配价格的模型计算，不代表实际账单。

用量每分钟刷新一次。账本在 %LOCALAPPDATA%\usageBar\usage-v1.json，保留时间、用量、模型与匿名化标识，不保存对话正文。源文件被移走后仍显示历史数据。读取失败会提醒，并尽量保留上次读数。退出后删除程序即可移除应用，删除账本会失去已无法从源文件恢复的历史。

## 构建与白盒测试

在仓库根目录用 Windows 和 .NET 10 SDK 执行以下命令。更换为 win-arm64 可生成 Arm 版。测试在独立临时目录生成样本，不需要安装或登录这七款工具。请从空目录运行验证，程序会新建 checks.txt、preview.png 和 detail.png，不覆盖已有文件。

~~~powershell
dotnet publish app/Windows -c Release -r win-x64 -o app/Windows/bin/preview
$exe = (Resolve-Path app/Windows/bin/preview/usageBar.exe).Path
$testDir = New-Item -ItemType Directory -Path (Join-Path $env:TEMP ([guid]::NewGuid()))
Push-Location $testDir
try {
    $p = Start-Process $exe -ArgumentList '--verify' -Wait -PassThru
    Get-Content checks.txt
    if ($p.ExitCode) { throw 'usageBar checks failed' }
    Write-Output $testDir.FullName
} finally { Pop-Location }
~~~
