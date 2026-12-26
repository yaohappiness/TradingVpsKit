# TradingVpsKit v0.1.0 — Windows 交易服务器工具集

用于交易 VPS，也适用于其他 Windows 服务器。心跳只验证服务器到监测平台的通信，不监测 MT4、MT5 或 EA。

> **安全警告**：无参数安装等同于 `-All`，包含系统优化。执行任何包含优化的安装命令或直接执行 `Optimize-System.ps1` 时，默认尝试卸载 Defender、关闭包括安全补丁在内的自动更新，并调整服务、电源和视觉效果。先创建快照，确认备用控制台、替代防护及手动补丁计划可用。建议休市期间操作，重启后核验交易程序。优化面向 Windows Server；不同系统版本和组策略可能影响结果。尚未完成 Windows 实机验证。

## 选择安装内容

|Install.ps1 参数|执行内容|需要心跳 URL|
|---|---|---|
|无参数或 `-All`|心跳、自动登录、优化|是|
|`-AutoLogon`|自动登录|否|
|`-Heartbeat`|心跳|是|
|`-Optimize`|优化|否|
|`-AutoLogon -Heartbeat`|自动登录、心跳|是|
|`-AutoLogon -Optimize`|自动登录、优化|否|
|`-Heartbeat -Optimize`|心跳、优化|是|
|`-AutoLogon -Heartbeat -Optimize`|全部|是|

三个组件开关可自由组合，`-All` 不与组件开关混用。只指定 `-ConfigPath` 也会执行全部组件。不包含心跳时无需 config.json，不更改已有心跳任务。

## 系统优化与恢复
在管理员 Windows PowerShell 5.1 中按需选择命令，不要依次全部执行。完整部署前先按下文配置心跳地址。

```powershell
.\Optimize-System.ps1 -WhatIf       # 预览
.\Install.ps1 -Optimize             # 仅优化，不读取 config.json
.\Optimize-System.ps1               # 仅优化，无需心跳配置
.\Optimize-System.ps1 -SkipDefender -SkipWindowsUpdate  # 保留防护和更新设置
.\Optimize-System.ps1 -RevertPart PowerPlan,Pagefile   # 分项恢复
.\Optimize-System.ps1 -Revert       # 尝试完整恢复
```

默认保留页面文件和崩溃转储。视觉效果针对执行账户。请使用同一管理员账户恢复，勿并发执行。优化日志和 `optimization-state.json` 位于 `%ProgramData%\TradingVpsKit\Optimization`。卸载不撤销优化，不删除状态。请保留解压包以便恢复；脚本回滚不能替代快照。

面向 Windows Server 2019/2022/2025 桌面体验 x64、Windows 10/11 x64，使用 64 位 Windows PowerShell 5.1。无第三方 PowerShell 模块。不监控或重启交易软件。

## 目录
- 程序和安装时写入的配置：`%ProgramFiles%\TradingVpsKit`。运行时只读，配置变更后重启任务。
- 安装版日志：`%ProgramData%\TradingVpsKit\Logs\heartbeat.log`，卸载时保留。
- 解压版前台常驻测试：`%LOCALAPPDATA%\TradingVpsKit\Logs\heartbeat.log`。单次测试仅输出到控制台。
## 安装示例：心跳和自动登录，不优化系统
1. https://healthchecks.io/ 新建 Simple Check：Period 1 minute，Grace 2 minutes；关联 Telegram 和 Email。复制正常成功 Ping URL（非管理 API、非 /start 或 /fail）。URL 是秘密，避免共享、截图或提交版本库。
2. 在受信任的管理员目录解压，检查脚本；如 Windows 标记为互联网下载，请先核实文件来源和内容再从 ZIP 属性解除锁定并重新解压。遵守组织脚本策略。先审阅脚本，再用管理员身份启动 Windows PowerShell，进入解压后的 TradingVpsKit 目录。用记事本将 config.json 的 Url 替换为实际地址，保存 UTF-8。该文件为明文，保护好源目录并删除多余副本。
3. 依次执行：

```powershell
.\Heartbeat.ps1 -ValidateOnly
.\Heartbeat.ps1 -Once
.\Install.ps1 -AutoLogon -Heartbeat
```

Once 发送真实请求，success=True 表示 HTTP 2xx，仍应在平台确认对应 Check 收到。此示例会覆盖同名任务和安装配置，并立即启动。随后在线下载微软 https://download.sysinternals.com/files/AutoLogon.zip ，验证 Autologon64.exe 的签名和 Microsoft Corporation 发布者后打开；已缓存且签名有效时复用。确认目标交易用户（不是提升权限所用管理员），本地用户 Domain 为电脑名，输入 Windows 密码，点 Enable，确认成功后关闭。不会自动重启。若下载或验证失败，心跳任务可能已安装；修复网络/证书问题后可单独重试自动登录。

```powershell
.\Install.ps1 -Heartbeat    # 只装心跳，不改变已有自动登录
.\Install.ps1 -AutoLogon   # 仅打开自动登录工具
.\Install.ps1 -ConfigPath 'D:\private\my.json' -Heartbeat
```

密码只在微软界面输入；工具用 LSA Secret 存储，本机管理员仍可提取。自动登录会产生已登录的控制台会话，限制云控制台和物理访问，优先普通用户。组策略、登录公告等可能阻止登录。先确认有备用管理方式，再在维护时段重启验证。心跳不代表自动登录成功。

## 参数
优先级：Heartbeat.ps1 命令行 > 当前进程环境 > JSON > 内置默认。数字单位秒。配置只在启动时读取。自定义地址只允许 HTTPS，不跟随重定向。

|参数 / JSON 键|环境变量|默认及范围|
|---|---|---|
|Url|TRADINGVPSKIT_URL|必填|
|Method|TRADINGVPSKIT_METHOD|POST，可用 GET、HEAD|
|IntervalSeconds|TRADINGVPSKIT_INTERVAL_SECONDS|60，5–86400|
|TimeoutSeconds|TRADINGVPSKIT_TIMEOUT_SECONDS|10，1–300，每次请求|
|Retries|TRADINGVPSKIT_RETRIES|1，0–10，首次之外的重试次数|
|RetryDelaySeconds|TRADINGVPSKIT_RETRY_DELAY_SECONDS|3，1–300|
|Body|TRADINGVPSKIT_BODY|空，仅 POST，UTF-8，不要放敏感信息|
|ContentType|TRADINGVPSKIT_CONTENT_TYPE|text/plain; charset=utf-8|

```powershell
$env:TRADINGVPSKIT_INTERVAL_SECONDS='90'
.\Heartbeat.ps1 -Method POST -TimeoutSeconds 8 -Retries 2 -Once
Remove-Item Env:TRADINGVPSKIT_INTERVAL_SECONDS
.\Heartbeat.ps1 -ConfigPath 'D:\private\my.json' -IntervalSeconds 45
```

不加 -Once 常驻，Ctrl+C 停止前台运行。按轮次起点计时，超时不并发补发。间隔应符合平台限速；调整后同步修改平台 Period，Grace 应覆盖网络延迟与重试。状态码 0 表示未取得 HTTP 响应。-ValidateOnly 只检查配置。任务为 SYSTEM 开机触发常驻，非用户会话，不继承当前用户变量或手动测试参数。安装仅复制 JSON，不固化命令行和环境变量；推荐将长期参数都写进 JSON。若使用系统级环境变量，可能需重启系统生效，不建议用全机可读变量存 URL。SYSTEM 代理/网络环境可能与用户不同。

## 验收、修改与告警测试（管理员 PowerShell）
```powershell
$n='TradingVpsKit-Heartbeat'
$d="$env:ProgramFiles\TradingVpsKit"
Get-ScheduledTask -TaskName $n | Select-Object TaskName,State
Get-Content "$env:ProgramData\TradingVpsKit\Logs\heartbeat.log" -Tail 10
notepad "$d\config.json"
# 修改并保存后：
& "$d\Heartbeat.ps1" -ValidateOnly
Stop-ScheduledTask -TaskName $n
Start-ScheduledTask -TaskName $n
```

日志记录启动、首次结果、成功/失败切换及运行异常，约 1 MiB 轮换。平台 Last Ping 才是持续发送的确认。任务异常退出由计划程序每分钟重试，最多 999 次；网络请求失败则脚本继续运行。静默卡死不会被任务计划程序自动修复。测试时先确认有成功心跳，再 Stop-ScheduledTask，等约 3 分钟及通知投递时间，确认 DOWN，再 Start-ScheduledTask 确认 UP。测试期间不要运行其他使用同一 URL 的客户端。每台机器独立 URL。离线告警还可能表示 DNS、网络、计划任务或监控平台链路异常。

## 卸载（从解压目录运行）
先在 Healthchecks 暂停 Check。运行 `.\Uninstall.ps1`，在微软工具中点击 Disable，再输入 YES，删除任务和安装文件。若希望保留自动登录或从未启用，执行 `.\Uninstall.ps1 -KeepAutoLogon`。删除工具本身不会关闭 Windows 自动登录。源目录另行清理。

安装等待首次 HTTP 2xx 最多 35 秒。超时或失败时保留任务并停止后续组件，较长的超时和重试配置可能稍后才产生结果。
