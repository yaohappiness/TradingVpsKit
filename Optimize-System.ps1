<#
.SYNOPSIS
    TradingVpsKit：优化交易用途的 Windows Server VPS。

.DESCRIPTION
    默认执行以下动作，每一步都可以用对应的 -Skip* 开关跳过：
      1. 卸载 Windows Defender 功能
      2. 禁用交易 VPS 用不到的系统服务
      3. 禁止 Server Manager 登录时自动启动
      4. 视觉效果调为"最佳性能"、电源方案调为隐藏的"最高性能"
         （Ultimate Performance；系统不支持时退回"高性能"）
      5. Windows Update：服务改为手动，并通过策略禁止自动下载、自动安装、
         登录状态下自动重启，质量更新不附带驱动；只能在周末 / 休市时手动更新
         （不想禁止自动更新可加 -AllowAutoUpdate）

    可选动作（默认不执行）：
      6. -DisablePagefile：禁用虚拟内存（页面文件）并关闭内核崩溃转储。
         除非物理内存非常充足，否则不建议开启，详见该参数说明。

    服务原始启动类型、页面文件 / 崩溃转储原始设置、原电源方案 GUID 会写入状态文件，
    便于用 -Revert 回滚。

.PARAMETER DisablePagefile
    禁用虚拟内存（页面文件），并关闭内核崩溃转储。默认不执行。

    不建议在内存不充足的机器上使用：没有页面文件时，提交上限 = 物理内存，
    一旦 MT5 / EA / 浏览器等的提交量把物理内存用满，进程会直接
    报"内存不足"或崩溃，而不是变慢——对交易机来说这比卡顿更危险。
    同时系统蓝屏时也写不出转储文件，无法排查原因。
    一般只有物理内存 >= 16 GB、且长期峰值提交量远低于物理内存时才值得考虑；
    更稳妥的做法是保留一个固定大小的页面文件。

.PARAMETER Revert
    回滚：恢复服务启动类型、恢复 Server Manager 自动启动、
    恢复视觉效果、切回原电源方案并删除脚本创建的"最高性能"方案、
    恢复 Windows Update 策略、恢复页面文件和崩溃转储设置（仅当曾用 -DisablePagefile 改过）、
    重新安装 Windows Defender 功能。
    默认回滚全部；配合 -RevertPart 可以只回滚指定部分。

.PARAMETER RevertPart
    只回滚指定部分，可多选（逗号分隔），支持 Tab 补全。指定本参数时自动进入 -Revert 模式。
      All            全部（默认）
      Defender       重新安装 Windows Defender
      Services       恢复第 2 步禁用的服务（不含 Windows Update 相关服务）
      ServerManager  恢复 Server Manager 登录自动启动
      SystemTuning   = VisualEffects + PowerPlan
      VisualEffects  恢复视觉效果
      PowerPlan      切回原电源方案，删除脚本创建的"最高性能"方案
      WindowsUpdate  恢复 wuauserv / UsoSvc / WaaSMedicSvc 启动类型，并把更新策略还原为原值
      Pagefile       恢复页面文件和崩溃转储（仅当曾用 -DisablePagefile 改过）

.PARAMETER AllowAutoUpdate
    保留 Windows 自动下载和安装更新（只把更新服务改为手动，不写更新策略）。
    默认会通过策略禁止自动下载、自动安装和自动重启，补丁只能手动安装。

.EXAMPLE
    .\Optimize-System.ps1 -WhatIf
    试运行：只打印将要做什么，不改任何东西。

.EXAMPLE
    .\Optimize-System.ps1
    直接执行默认步骤（不动页面文件）。

.EXAMPLE
    .\Optimize-System.ps1 -DisablePagefile -WhatIf
    内存非常充足时：先试运行看看禁用页面文件会做什么。

.EXAMPLE
    .\Optimize-System.ps1 -Revert
    回滚之前的全部改动。

.EXAMPLE
    .\Optimize-System.ps1 -RevertPart PowerPlan,Pagefile
    只回滚电源方案和页面文件，其他改动保持不变。

.NOTES
    必须以管理员身份运行。
    卸载 Defender 和改动页面文件都需要重启才能完全生效。
    脚本文件本身必须是 UTF-8 with BOM 编码，否则 PowerShell 5.1 会把中文注释读成乱码。
#>

#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [switch]$SkipDefender,
    [switch]$SkipServices,
    [switch]$SkipServerManager,
    [switch]$SkipSystemTuning,
    [switch]$SkipWindowsUpdate,

    [switch]$DisablePagefile,
    [switch]$AllowAutoUpdate,
    [switch]$Revert,
    [ValidateSet('All','Defender','Services','ServerManager','SystemTuning',
                 'VisualEffects','PowerPlan','WindowsUpdate','Pagefile')]
    [string[]]$RevertPart = @('All'),

    [string]$LogDirectory = "$env:ProgramData\TradingVpsKit\Optimization"
)

$ErrorActionPreference = 'Stop'
$script:Cmd = $PSCmdlet
$script:RebootNeeded = $false

# 显式指定 -RevertPart 即视为回滚模式
if ($PSBoundParameters.ContainsKey('RevertPart')) { $Revert = [switch]$true }

# 展开成最终要回滚的部分集合
$script:RevertSet = @{}
foreach ($p in $RevertPart) {
    switch ($p) {
        'All'          { 'Defender','Services','ServerManager','VisualEffects','PowerPlan','WindowsUpdate','Pagefile' |
                         ForEach-Object { $script:RevertSet[$_] = $true } }
        'SystemTuning' { $script:RevertSet['VisualEffects'] = $true; $script:RevertSet['PowerPlan'] = $true }
        default        { $script:RevertSet[$p] = $true }
    }
}
function Test-RevertPart { param([string]$Name) return $script:RevertSet.ContainsKey($Name) }

# ============================================================ 基础设施

if (!$Revert) {
    Write-Warning '交易服务器优化：默认尝试卸载 Defender、关闭 Windows 自动更新（包括安全补丁）并调整服务。请先创建快照，确认替代防护、手动补丁计划及备用控制台可用。'
}
# 默认目录只允许 SYSTEM 和管理员访问；自定义目录应由管理员预先保护。
if (!$WhatIfPreference) {
    if ($LogDirectory -eq "$env:ProgramData\TradingVpsKit\Optimization") {
        $security = New-Object System.Security.AccessControl.DirectorySecurity
        $security.SetAccessRuleProtection($true,$false)
        foreach ($id in 'S-1-5-18','S-1-5-32-544') {
            $sid = [Security.Principal.SecurityIdentifier]::new($id)
            $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
        }
        foreach ($folder in @("$env:ProgramData\TradingVpsKit",$LogDirectory)) {
            if (!(Test-Path -LiteralPath $folder)) {
                [IO.Directory]::CreateDirectory($folder,$security) | Out-Null
            }
            $item = Get-Item -LiteralPath $folder -Force
            if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw '不安全的数据目录。' }
            $owner = (Get-Acl -LiteralPath $folder).GetOwner([Security.Principal.SecurityIdentifier]).Value
            if ($owner -notin 'S-1-5-18','S-1-5-32-544',[Security.Principal.WindowsIdentity]::GetCurrent().User.Value) { throw '数据目录所有者异常。' }
            Set-Acl -LiteralPath $folder -AclObject $security
        }
    } elseif (!(Test-Path -LiteralPath $LogDirectory -PathType Container)) { throw '请先创建受保护的自定义目录。' }
}
$Stamp     = Get-Date -Format 'yyyyMMdd-HHmmss'
$LogFile   = Join-Path $LogDirectory "optimization-$Stamp.log"
$StateFile = Join-Path $LogDirectory 'optimization-state.json'

$startedLog = $false
if (!$WhatIfPreference) {
    try { Start-Transcript -Path $LogFile -Force | Out-Null; $startedLog = $true } catch { Write-Warning '无法启动优化日志。' }
}

function Write-Step { param([string]$m) Write-Host "`n== $m ==" -ForegroundColor Cyan }
function Write-Ok   { param([string]$m) Write-Host "   [ ok ] $m" -ForegroundColor Green }
function Write-Skp  { param([string]$m) Write-Host "   [skip] $m" -ForegroundColor DarkGray }
function Write-Wrn  { param([string]$m) Write-Host "   [warn] $m" -ForegroundColor Yellow }

# 扁平键值状态，供 -Revert 使用
$script:State = [ordered]@{}
if (Test-Path -LiteralPath $StateFile) {
    try {
        $json = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
        if ($json) {
            $json.PSObject.Properties | ForEach-Object { $script:State[$_.Name] = $_.Value }
        }
    } catch {
        throw "无法读取状态文件 '$StateFile'，-Revert 可能不完整。"
    }
}

function Save-State {
    if ($WhatIfPreference) { return }
    # 同目录写入后替换，避免写入中断破坏已有回滚记录。
    $tmp = "$StateFile.$([guid]::NewGuid()).tmp"
    $script:State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tmp -Encoding UTF8
    if ([IO.File]::Exists($StateFile)) {
        [IO.File]::Replace($tmp,$StateFile,"$StateFile.bak")
    } else {
        [IO.File]::Move($tmp,$StateFile)
    }
}

# 通用：设置服务启动类型。Set-Service 对部分受保护服务（如 WaaSMedicSvc）无效，
# 此时回退到直接写注册表 Start 值（0=Boot 1=System 2=Automatic 3=Manual 4=Disabled）。
function Set-ServiceStartup {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Automatic','Manual','Disabled')][string]$StartupType
    )
    try {
        Set-Service -Name $Name -StartupType $StartupType -ErrorAction Stop
        return $true
    } catch {
        Write-Verbose "Set-Service $Name 失败，尝试写注册表：$($_.Exception.Message)"
    }

    $map = @{ Automatic = 2; Manual = 3; Disabled = 4 }
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    if (-not (Test-Path -LiteralPath $key)) { return $false }
    try {
        Set-ItemProperty -LiteralPath $key -Name 'Start' -Value $map[$StartupType] -Type DWord -ErrorAction Stop
        Write-Verbose "$Name 启动类型已通过注册表设为 $StartupType（重启后生效）"
        return $true
    } catch {
        return $false
    }
}

# ============================================================ 预检

$os = Get-CimInstance -ClassName Win32_OperatingSystem
$ramGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)

Write-Host "主机     : $env:COMPUTERNAME"
Write-Host "系统     : $($os.Caption) (build $($os.BuildNumber), ProductType $($os.ProductType))"
Write-Host "物理内存 : $ramGB GB"
Write-Host "提交上限 : $([math]::Round($os.TotalVirtualMemorySize / 1MB, 2)) GB"
Write-Host "日志     : $LogFile"

if ($os.ProductType -eq 1) {
    Write-Wrn 'ProductType=1 说明这是客户端版 Windows（Win10/11），本脚本按 Windows Server 编写，'
    Write-Wrn '卸载 Defender 那一节在客户端版上不会生效。'
}

# ============================================================ 1. 卸载 Defender

function Invoke-DefenderRemoval {
    Write-Step 'Windows Defender'

    if (-not (Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue)) {
        Write-Skp '没有 ServerManager 模块，无法在此系统上卸载该功能。'
        return
    }

    $installed = @(Get-WindowsFeature -Name '*Defender*' |
                   Where-Object { $_.InstallState -eq 'Installed' } |
                   Select-Object -ExpandProperty Name)

    if ($installed.Count -eq 0) {
        Write-Skp 'Windows Defender 功能未安装（可能已移除）。'
        return
    }

    foreach ($name in $installed) {
        # 重新查询：卸载父功能时子功能通常会一起消失，避免重复操作
        $feature = Get-WindowsFeature -Name $name -ErrorAction SilentlyContinue
        if (-not $feature -or $feature.InstallState -ne 'Installed') {
            Write-Skp "$name 已不存在。"
            continue
        }

        if (-not $script:Cmd.ShouldProcess($name, '卸载 Windows 功能')) { continue }

        try {
            $res = Uninstall-WindowsFeature -Name $name -Restart:$false -ErrorAction Stop
            if ($res.Success) {
                Write-Ok "已卸载功能：$name"
                if (-not $script:State.Contains("feature:$name")) {
                    $script:State["feature:$name"] = 'Installed'
                    Save-State
                }
                if ($res.RestartNeeded -ne 'No') { $script:RebootNeeded = $true }
            } else {
                Write-Wrn "卸载 $name 报告失败。"
            }
        } catch {
            Write-Wrn "卸载 $name 失败：$($_.Exception.Message)"
        }
    }

    Write-Skp '实时扫描要等重启后才真正消失。'
}

function Invoke-DefenderRestore {
    Write-Step '重新安装 Windows Defender'

    if (-not (Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue)) {
        Write-Skp '没有 ServerManager 模块，无法在此系统上安装该功能。'
        return
    }

    # 优先按状态文件里记录的功能名恢复（如 Windows-Defender-Gui），没有记录则装主功能
    $names = @($script:State.Keys | Where-Object { $_ -like 'feature:*' } | ForEach-Object { $_.Substring(8) })
    if ($names.Count -eq 0) { $names = @('Windows-Defender') }

    foreach ($name in $names) {
        $f = Get-WindowsFeature -Name $name -ErrorAction SilentlyContinue
        if (-not $f) { Write-Skp "$name 在当前系统上不存在。"; continue }
        if ($f.InstallState -eq 'Installed') { Write-Skp "$name 已安装。"; continue }
        if (-not $script:Cmd.ShouldProcess($name, '安装 Windows 功能')) { continue }

        try {
            $r = Install-WindowsFeature -Name $name -Restart:$false -ErrorAction Stop
            if ($r.Success) {
                Write-Ok "已重新安装：$name"
                $script:RebootNeeded = $true
            } else {
                Write-Wrn "重新安装 $name 报告失败。"
            }
        } catch {
            Write-Wrn "重新安装 $name 失败：$($_.Exception.Message)"
        }
    }
}

# ============================================================ 2. 服务

# Reason 列只用于日志输出，方便日后核对为什么关它
$ServicePlan = @(
    @{ Name = 'Spooler';            Reason = '打印后台处理，没有打印机的交易 VPS 用不到' }
    @{ Name = 'DiagTrack';          Reason = '连接用户体验和遥测服务' }
    @{ Name = 'dmwappushservice';   Reason = '设备管理 WAP 推送（遥测）' }
    @{ Name = 'WerSvc';             Reason = 'Windows 错误报告' }
    @{ Name = 'WSearch';            Reason = 'Windows 搜索索引' }
    @{ Name = 'SysMain';            Reason = 'Superfetch 预读取，VPS 上没意义' }
    @{ Name = 'MapsBroker';         Reason = '地图下载管理' }
    @{ Name = 'lfsvc';              Reason = '地理位置服务' }
    @{ Name = 'PcaSvc';             Reason = '程序兼容性助手' }
    @{ Name = 'DoSvc';              Reason = '传递优化（后台下载器）' }
    @{ Name = 'WpnService';         Reason = '推送通知' }
    @{ Name = 'TabletInputService'; Reason = '触摸键盘 / 手写面板' }
    @{ Name = 'RemoteRegistry';     Reason = '远程注册表' }
)

function Invoke-ServiceTrim {
    Write-Step '禁用不需要的服务'

    foreach ($item in $ServicePlan) {
        $name = $item.Name
        $svc  = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $svc) {
            Write-Skp "$name 在当前系统上不存在。"
            continue
        }
        if ($svc.StartType -eq 'Disabled') {
            Write-Skp "$name 已处于禁用状态。"
            continue
        }

        if (-not $script:Cmd.ShouldProcess($name, "禁用服务（$($item.Reason)）")) { continue }

        # 首次改动前记录原始启动类型，供 -Revert 使用
        $key = "svc:$name"
        if (-not $script:State.Contains($key)) {
            $script:State[$key] = [string]$svc.StartType
            Save-State
        }

        Stop-Service -Name $name -Force -ErrorAction SilentlyContinue
        if (Set-ServiceStartup -Name $name -StartupType Disabled) {
            Write-Ok "$name -> 已禁用（$($item.Reason)）"
        } else {
            Write-Wrn "无法禁用 $name。"
        }
    }
}

function Invoke-ServiceRestore {
    # Only：只恢复这些服务；Exclude：跳过这些服务（两者都是服务名列表）
    param(
        [string]$Title = '恢复服务启动类型',
        [string[]]$Only,
        [string[]]$Exclude
    )
    Write-Step $Title

    $keys = @($script:State.Keys | Where-Object { $_ -like 'svc:*' } | Where-Object {
        $n = $_.Substring(4)
        ((-not $Only) -or ($n -in $Only)) -and ((-not $Exclude) -or ($n -notin $Exclude))
    })
    if ($keys.Count -eq 0) {
        Write-Skp '没有找到已保存的服务状态。'
        return
    }

    foreach ($key in $keys) {
        $name  = $key.Substring(4)
        $start = [string]$script:State[$key]
        if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { continue }
        if (-not $script:Cmd.ShouldProcess($name, "恢复启动类型为 $start")) { continue }

        if ($start -in @('Automatic','Manual','Disabled')) {
            if (Set-ServiceStartup -Name $name -StartupType $start) {
                Write-Ok "$name -> $start"
            } else {
                Write-Wrn "无法恢复 $name。"
            }
        }
    }
}

# ============================================================ 3. Server Manager

$ServerMgrPath = '\Microsoft\Windows\Server Manager\'

function Get-ServerManagerTask {
    $t = Get-ScheduledTask -TaskPath $ServerMgrPath -TaskName 'ServerManager' -ErrorAction SilentlyContinue
    if (-not $t) { $t = Get-ScheduledTask -TaskName 'ServerManager' -ErrorAction SilentlyContinue }
    return $t
}

function Invoke-ServerManagerTrim {
    Write-Step 'Server Manager 自动启动'
    $task = Get-ServerManagerTask
    if (-not $task) { Write-Skp '未找到 ServerManager 计划任务。'; return }
    if ($task.State -eq 'Disabled') { Write-Skp '已经是禁用状态。'; return }

    if (-not $script:Cmd.ShouldProcess($task.TaskName, '禁用计划任务')) { return }
    try {
        Disable-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName | Out-Null
        Write-Ok 'ServerManager 计划任务已禁用。'
    } catch {
        Write-Wrn "无法禁用计划任务：$($_.Exception.Message)"
    }
}

function Invoke-ServerManagerRestore {
    Write-Step '恢复 Server Manager 自动启动'
    $task = Get-ServerManagerTask
    if (-not $task) { Write-Skp '未找到 ServerManager 计划任务。'; return }
    if (-not $script:Cmd.ShouldProcess($task.TaskName, '启用计划任务')) { return }
    try {
        Enable-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName | Out-Null
        Write-Ok 'ServerManager 计划任务已启用。'
    } catch {
        Write-Wrn "无法启用计划任务：$($_.Exception.Message)"
    }
}

# ============================================================ 4. 视觉效果 / 电源

if (-not ('Win32.SysParams' -as [type])) {
    Add-Type -Namespace Win32 -Name SysParams -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, System.IntPtr pvParam, uint fWinIni);
'@
}

# 0x103F = SPI_SETUIEFFECTS，3 = SPIF_UPDATEINIFILE | SPIF_SENDCHANGE
function Set-UiEffects {
    param([bool]$Enabled)
    $flag = if ($Enabled) { [IntPtr]1 } else { [IntPtr]::Zero }
    [Win32.SysParams]::SystemParametersInfo(0x103F, 0, $flag, 3) | Out-Null
}

# ---- 电源方案
# "最高性能"（Ultimate Performance）是隐藏模板，必须先 /duplicatescheme 复制出一个
# 新 GUID 的方案才能激活。复制出的 GUID 记入状态文件：重跑时复用、-Revert 时删除。
$UltimatePerfTemplate = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
$HighPerfGuid         = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$BalancedGuid         = '381b4222-f694-41f0-9685-ff5bb260df2e'
$GuidPattern          = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'

# powercfg 失败时不抛异常，只写 stderr + 非零退出码；
# 而 PS 5.1 在 EAP=Stop 下把重定向的 stderr 当成终止错误，所以这里临时放宽并显式检查退出码。
function Invoke-PowerCfg {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out  = & powercfg.exe @Arguments 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    [pscustomobject]@{ ExitCode = $code; Output = (@($out) -join "`n") }
}

function Get-ActivePowerScheme {
    $r = Invoke-PowerCfg '/getactivescheme'
    $m = [regex]::Match($r.Output, $GuidPattern)
    if ($r.ExitCode -eq 0 -and $m.Success) { return $m.Value.ToLower() }
    return $null
}

function Test-PowerScheme {
    param([string]$Guid)
    if (-not $Guid) { return $false }
    $r = Invoke-PowerCfg '/list'
    return ($r.Output -match [regex]::Escape($Guid))
}

function Set-ActivePowerScheme {
    param([Parameter(Mandatory)][string]$Guid)
    $r = Invoke-PowerCfg '/setactive', $Guid
    return ($r.ExitCode -eq 0 -and (Get-ActivePowerScheme) -eq $Guid)
}

function Set-UltimatePowerScheme {
    $active = Get-ActivePowerScheme
    if (-not $active) { Write-Wrn '无法读取当前电源方案，跳过。'; return }

    # 复用之前创建过的方案，避免每次运行都复制出一个新的
    $target  = $null
    $created = [string]$script:State['power:createdGuid']
    if ($created -and (Test-PowerScheme $created)) { $target = $created }

    if ($target -and $active -eq $target) {
        Write-Skp '已经是最高性能方案。'
        return
    }

    # 首次改动前记录原方案，供 -Revert 使用
    if (-not $script:State.Contains('power:originalGuid')) {
        $script:State['power:originalGuid'] = $active
        Save-State
    }

    if (-not $target) {
        $r = Invoke-PowerCfg '/duplicatescheme', $UltimatePerfTemplate
        $m = [regex]::Match($r.Output, $GuidPattern)
        if ($r.ExitCode -eq 0 -and $m.Success -and $m.Value -ne $UltimatePerfTemplate) {
            $target = $m.Value.ToLower()
            $script:State['power:createdGuid'] = $target
            Save-State
            Write-Ok "已创建最高性能方案：$target"
        } else {
            Write-Wrn "无法创建最高性能方案（$($r.Output.Trim())），退回高性能。"
        }
    }

    $label = '最高性能'
    if (-not $target) {
        $target = $HighPerfGuid
        $label  = '高性能'
        if ($active -eq $target) { Write-Skp '已经是高性能方案。'; return }
    }

    if (Set-ActivePowerScheme $target) {
        Write-Ok "电源方案 -> $label（$target）。原方案：$($script:State['power:originalGuid'])"
    } else {
        Write-Wrn "激活电源方案 $target 失败。"
    }
}

function Restore-PowerScheme {
    $orig    = [string]$script:State['power:originalGuid']
    $created = [string]$script:State['power:createdGuid']
    if (-not $orig -and -not $created) {
        Write-Skp '没有已保存的电源方案记录。'
        return
    }

    $active = Get-ActivePowerScheme

    # 1) 切回原方案；原方案丢失时，只要当前还停在脚本创建的方案上，就退回"平衡"
    $restoreTo = $null
    if ($orig -and (Test-PowerScheme $orig)) {
        $restoreTo = $orig
    } elseif ($created -and $active -eq $created) {
        Write-Wrn "原方案 '$orig' 不存在，改为切回平衡。"
        $restoreTo = $BalancedGuid
    }

    if ($restoreTo -and $active -ne $restoreTo) {
        if ($script:Cmd.ShouldProcess('电源方案', "切回 $restoreTo")) {
            if (Set-ActivePowerScheme $restoreTo) {
                Write-Ok "电源方案已切回 $restoreTo。"
            } else {
                Write-Wrn "切回 $restoreTo 失败。"
            }
        }
    } elseif ($restoreTo) {
        Write-Skp "当前已是原方案 $restoreTo。"
    }

    # 2) 删除脚本创建的最高性能方案（活动方案不能删，所以放在切换之后）
    if (-not $created) { return }
    if (-not (Test-PowerScheme $created)) {
        $script:State.Remove('power:createdGuid')
        Save-State
        return
    }
    if ((Get-ActivePowerScheme) -eq $created) {
        if (-not $WhatIfPreference) { Write-Wrn "方案 $created 仍是活动方案，未删除。" }
        return
    }
    if ($script:Cmd.ShouldProcess($created, '删除脚本创建的最高性能方案')) {
        $r = Invoke-PowerCfg '/delete', $created
        if ($r.ExitCode -eq 0) {
            $script:State.Remove('power:createdGuid')
            Save-State
            Write-Ok "已删除最高性能方案 $created。"
        } else {
            Write-Wrn "删除方案 $created 失败：$($r.Output.Trim())"
        }
    }
}

function Invoke-SystemTuning {
    Write-Step '视觉效果 / 电源方案'

    if ($script:Cmd.ShouldProcess('VisualFXSetting', '设为 2（最佳性能）')) {
        try {
            $vfx = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects'
            if (-not (Test-Path -LiteralPath $vfx)) { New-Item -Path $vfx -Force | Out-Null }
            Set-ItemProperty -LiteralPath $vfx -Name 'VisualFXSetting' -Value 2 -Type DWord
            Set-UiEffects -Enabled $false
            Write-Ok '视觉效果已设为"调整为最佳性能"（仅当前用户）。'
        } catch {
            Write-Wrn "设置视觉效果失败：$($_.Exception.Message)"
        }
    }

    if ($script:Cmd.ShouldProcess('电源方案', '设为最高性能（Ultimate Performance）')) {
        try {
            Set-UltimatePowerScheme
        } catch {
            Write-Wrn "设置电源方案失败：$($_.Exception.Message)"
        }
    }
}

function Invoke-SystemTuningRestore {
    param([bool]$Visual = $true, [bool]$Power = $true)

    if ($Visual) {
        Write-Step '恢复视觉效果'
        if ($script:Cmd.ShouldProcess('VisualFXSetting', '恢复为 0（由 Windows 选择）')) {
            try {
                $vfx = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects'
                if (Test-Path -LiteralPath $vfx) {
                    Set-ItemProperty -LiteralPath $vfx -Name 'VisualFXSetting' -Value 0 -Type DWord
                }
                Set-UiEffects -Enabled $true
                Write-Ok '视觉效果已恢复。'
            } catch {
                Write-Wrn "恢复视觉效果失败：$($_.Exception.Message)"
            }
        }
    }

    if ($Power) {
        Write-Step '恢复电源方案'
        try {
            Restore-PowerScheme
        } catch {
            Write-Wrn "恢复电源方案失败：$($_.Exception.Message)"
        }
    }
}

# ============================================================ 5. Windows Update

$WuRootKey   = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
$WuPolicyKey = "$WuRootKey\AU"
$WuServices  = @('wuauserv', 'UsoSvc', 'WaaSMedicSvc')

# 组策略"配置自动更新"对应的注册表值。目标：不自动检测下载、不自动安装、不自动重启，
# 但"设置 -> Windows 更新 -> 检查更新"、sconfig 等手动操作仍然可用。
$WuPolicies = @(
    @{ Key = $WuPolicyKey; Name = 'NoAutoUpdate';                   Value = 1; Desc = '关闭自动更新（不自动下载、不自动安装）' }
    @{ Key = $WuPolicyKey; Name = 'AUOptions';                      Value = 2; Desc = '万一自动更新被重新打开：下载和安装前都先通知' }
    @{ Key = $WuPolicyKey; Name = 'NoAutoRebootWithLoggedOnUsers';  Value = 1; Desc = '有用户登录时不自动重启' }
    @{ Key = $WuRootKey;   Name = 'ExcludeWUDriversInQualityUpdate'; Value = 1; Desc = '质量更新不附带驱动程序' }
)
 
# 状态文件里的键名，例如 wupolicy:AU\NoAutoUpdate
function Get-WuPolicyStateKey {
    param([hashtable]$Policy)
    $rel = $Policy.Key.Substring($WuRootKey.Length).TrimStart('\')
    if ($rel) { return "wupolicy:$rel\$($Policy.Name)" }
    return "wupolicy:$($Policy.Name)"
}

$WuAbsent = '<absent>'   # 原来不存在该值，回滚时删除

function Invoke-WindowsUpdateTrim {
    Write-Step 'Windows Update'

    foreach ($name in $WuServices) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $svc) { Write-Skp "$name 不存在。"; continue }
        if ($svc.StartType -eq 'Manual') { Write-Skp "$name 已经是手动。"; continue }
        if (-not $script:Cmd.ShouldProcess($name, '启动类型改为手动')) { continue }

        $key = "svc:$name"
        if (-not $script:State.Contains($key)) {
            $script:State[$key] = [string]$svc.StartType
            Save-State
        }

        if (Set-ServiceStartup -Name $name -StartupType Manual) {
            Write-Ok "$name -> 手动"
        } else {
            Write-Wrn "无法将 $name 改为手动。"
        }
    }

    if ($AllowAutoUpdate) {
        Write-Skp '指定了 -AllowAutoUpdate：不写更新策略，Windows 仍会自动下载和安装补丁。'
        return
    }

    foreach ($p in $WuPolicies) {
        $cur = (Get-ItemProperty -LiteralPath $p.Key -Name $p.Name -ErrorAction SilentlyContinue).($p.Name)
        $sk  = Get-WuPolicyStateKey $p
        if ($null -ne $cur -and [int]$cur -eq $p.Value) {
            # 已经是目标值（可能来自域组策略或手动配置）：记下现值，-Revert 时原样保留，不误删
            if (-not $script:State.Contains($sk) -and -not $WhatIfPreference) {
                $script:State[$sk] = [int]$cur
                Save-State
            }
            Write-Skp "$($p.Name) 已经是 $($p.Value)。"
            continue
        }
        if (-not $script:Cmd.ShouldProcess("$($p.Key)\$($p.Name)", "设为 $($p.Value)（$($p.Desc)）")) { continue }

        # 首次改动前记录原值（不存在则记为 <absent>），供 -Revert 精确还原
        if (-not $script:State.Contains($sk)) {
            $script:State[$sk] = if ($null -ne $cur) { [int]$cur } else { $WuAbsent }
            Save-State
        }

        try {
            if (-not (Test-Path -LiteralPath $p.Key)) { New-Item -Path $p.Key -Force | Out-Null }
            Set-ItemProperty -LiteralPath $p.Key -Name $p.Name -Value $p.Value -Type DWord -ErrorAction Stop
            Write-Ok "$($p.Name) = $($p.Value)（$($p.Desc)）"
        } catch {
            Write-Wrn "写入 $($p.Name) 失败：$($_.Exception.Message)"
        }
    }

    Write-Wrn '自动下载 / 自动安装已禁用，系统不会再自己打补丁，请务必定期手动更新：'
    Write-Host '   建议在周末或休市时：先关闭 MT5 -> 打开"设置 -> Windows 更新 -> 检查更新"' -ForegroundColor DarkGray
    Write-Host '   （命令：start ms-settings:windowsupdate；Server Core / 2016 可用 sconfig 选项 6）' -ForegroundColor DarkGray
    Write-Host '   -> 安装完成后重启 -> 确认 MT5 能正常启动、登录、下单。' -ForegroundColor DarkGray
}

function Invoke-WindowsUpdateRestore {
    Invoke-ServiceRestore -Title '恢复 Windows Update 服务' -Only $WuServices

    Write-Step '恢复 Windows Update 策略'
    $any = $false
    foreach ($p in $WuPolicies) {
        $sk = Get-WuPolicyStateKey $p
        if ($script:State.Contains($sk)) {
            $orig = $script:State[$sk]
        } else {
            continue
        }
        $any = $true

        if ([string]$orig -eq $WuAbsent) {
            if (-not $script:Cmd.ShouldProcess("$($p.Key)\$($p.Name)", '删除（原来不存在）')) { continue }
            Remove-ItemProperty -LiteralPath $p.Key -Name $p.Name -ErrorAction SilentlyContinue
            Write-Ok "$($p.Name) 已删除。"
        } else {
            if (-not $script:Cmd.ShouldProcess("$($p.Key)\$($p.Name)", "恢复为 $orig")) { continue }
            try {
                Set-ItemProperty -LiteralPath $p.Key -Name $p.Name -Value ([int]$orig) -Type DWord -ErrorAction Stop
                Write-Ok "$($p.Name) 已恢复为 $orig。"
            } catch {
                Write-Wrn "恢复 $($p.Name) 失败：$($_.Exception.Message)"
                continue
            }
        }
        if (-not $WhatIfPreference) { $script:State.Remove($sk); Save-State }
    }

    if (-not $any) { Write-Skp '没有配置过更新策略。' }
}

# ============================================================ 6. 禁用虚拟内存（可选，默认不执行）

$CrashControlKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl'

# 低于这个物理内存就明确不建议禁用页面文件
$PagefileMinRamGB = 16

# 当前提交量 / 页面文件峰值，帮助判断"内存是否真的充足"
function Get-MemoryPressure {
    $o = Get-CimInstance -ClassName Win32_OperatingSystem
    $pf = @(Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction SilentlyContinue)
    [pscustomobject]@{
        RamGB         = [math]::Round($o.TotalVisibleMemorySize / 1MB, 2)
        CommittedGB   = [math]::Round(($o.TotalVirtualMemorySize - $o.FreeVirtualMemory) / 1MB, 2)
        PagefilePeakMB = ($pf | Measure-Object -Property PeakUsage -Sum).Sum
    }
}

function Show-PagefileAdvice {
    Write-Step '虚拟内存（页面文件）'
    $m = Get-MemoryPressure
    Write-Skp '默认保留页面文件，不做改动。'
    Write-Host ("   物理内存 {0} GB，当前已提交 {1} GB，本次开机页面文件峰值使用 {2} MB。" -f `
        $m.RamGB, $m.CommittedGB, [int]$m.PagefilePeakMB) -ForegroundColor DarkGray
    Write-Host '   不建议禁用页面文件：禁用后提交上限 = 物理内存，内存一旦用满，MT5 会直接报错或崩溃，' -ForegroundColor DarkGray
    Write-Host '   而不是变慢；蓝屏时也无法写出转储。只有内存非常充足时才考虑加 -DisablePagefile。' -ForegroundColor DarkGray
}

function Invoke-PagefileDisable {
    Write-Step '禁用虚拟内存（页面文件）'

    # ---- 风险提示
    $m = Get-MemoryPressure
    Write-Wrn ("物理内存 {0} GB，当前已提交 {1} GB，本次开机页面文件峰值使用 {2} MB。" -f `
        $m.RamGB, $m.CommittedGB, [int]$m.PagefilePeakMB)
    if ($m.RamGB -lt $PagefileMinRamGB) {
        Write-Wrn "物理内存低于 $PagefileMinRamGB GB，强烈不建议禁用页面文件！"
        Write-Wrn '内存用满时 MT5 / EA 会直接报"内存不足"或崩溃，可能导致无法下单或平仓。'
        Write-Wrn '更稳妥的做法：保留系统管理的页面文件，或设一个固定大小的页面文件。'
    }
    if ($m.CommittedGB -gt ($m.RamGB * 0.7)) {
        Write-Wrn '当前提交量已超过物理内存的 70%，禁用页面文件后很容易触顶。'
    }
    if ($m.PagefilePeakMB -gt 0) {
        Write-Wrn "页面文件本次开机已被实际用到 $([int]$m.PagefilePeakMB) MB，说明系统确实需要它。"
    }

    $cs    = Get-CimInstance -ClassName Win32_ComputerSystem
    $usage = @(Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction SilentlyContinue)
    # 注意：只有在"自动管理"关闭时 Win32_PageFileSetting 才会返回条目
    $settings = @(Get-CimInstance -ClassName Win32_PageFileSetting -ErrorAction SilentlyContinue)

    $alreadyOff = (-not $cs.AutomaticManagedPagefile) -and ($usage.Count -eq 0) -and ($settings.Count -eq 0)

    if ($alreadyOff) {
        Write-Skp '页面文件已经是禁用状态。'
    }
    elseif ($script:Cmd.ShouldProcess($env:COMPUTERNAME, '禁用页面文件')) {
        # 记录原始状态，供 -Revert 使用
        if (-not $script:State.Contains('pagefile:wasAutomatic')) {
            $script:State['pagefile:wasAutomatic'] = [bool]$cs.AutomaticManagedPagefile
            $prev = @()
            foreach ($s in $settings) {
                $prev += [pscustomobject]@{
                    Name         = $s.Name
                    InitialSize  = $s.InitialSize
                    MaximumSize  = $s.MaximumSize
                }
            }
            $script:State['pagefile:previous'] = ($prev | ConvertTo-Json -Compress -Depth 3)
            Save-State
        }

        $done = $false
        try {
            # 第一步：关闭"自动管理"
            $cs | Set-CimInstance -Property @{ AutomaticManagedPagefile = $false } -ErrorAction Stop

            # 第二步：删除所有页面文件设置
            $current = @(Get-CimInstance -ClassName Win32_PageFileSetting -ErrorAction SilentlyContinue)
            foreach ($pf in $current) {
                Remove-CimInstance -InputObject $pf -ErrorAction Stop
            }
            $left = @(Get-CimInstance -ClassName Win32_PageFileSetting -ErrorAction SilentlyContinue)
            $done = ($left.Count -eq 0)
        } catch {
            Write-Wrn "通过 CIM 禁用页面文件失败：$($_.Exception.Message)"
        }

        if (-not $done) {
            # 回退方案：直接清空注册表里的 PagingFiles 列表
            try {
                $mm = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
                Set-ItemProperty -LiteralPath $mm -Name 'PagingFiles' -Value @() -Type MultiString -ErrorAction Stop
                Set-ItemProperty -LiteralPath $mm -Name 'ExistingPageFiles' -Value @() -Type MultiString -ErrorAction SilentlyContinue
                $done = $true
                Write-Ok '已通过注册表清空 PagingFiles。'
            } catch {
                Write-Wrn "注册表回退也失败：$($_.Exception.Message)"
            }
        }

        if ($done) {
            Write-Ok '页面文件已禁用（重启后生效）。'
            $script:RebootNeeded = $true
            Write-Wrn "提示：禁用后提交上限就等于物理内存 $($m.RamGB) GB，无法再为突发占用提供缓冲。"
            Write-Wrn '如遇 MT5 报内存不足或异常退出，请立即用 -Revert 恢复页面文件。'
        } else {
            Write-Wrn '未能禁用页面文件，请手动操作：sysdm.cpl -> 高级 -> 性能设置 -> 高级 -> 虚拟内存。'
        }
    }

    # 没有页面文件就写不出内核转储，顺手关掉崩溃转储，避免开机时反复提示
    if ($script:Cmd.ShouldProcess($CrashControlKey, '设置 CrashDumpEnabled = 0')) {
        try {
            if (-not $script:State.Contains('crashdump:original')) {
                $cur = (Get-ItemProperty -LiteralPath $CrashControlKey -Name 'CrashDumpEnabled' -ErrorAction SilentlyContinue).CrashDumpEnabled
                $script:State['crashdump:original'] = if ($null -ne $cur) { [int]$cur } else { 7 }
                Save-State
            }
            Set-ItemProperty -LiteralPath $CrashControlKey -Name 'CrashDumpEnabled' -Value 0 -Type DWord -ErrorAction Stop
            Write-Ok '内核崩溃转储已关闭（无页面文件时本来也写不出来）。'
        } catch {
            Write-Wrn "关闭崩溃转储失败：$($_.Exception.Message)"
        }
    }
}

function Invoke-PagefileRestore {
    Write-Step '恢复虚拟内存'

    # 只回滚脚本真正改过的东西：默认流程不碰页面文件，没有记录就不动
    if (-not $script:State.Contains('pagefile:wasAutomatic') -and
        -not $script:State.Contains('crashdump:original')) {
        Write-Skp '没有用 -DisablePagefile 改过页面文件，无需恢复。'
        return
    }

    $cs = Get-CimInstance -ClassName Win32_ComputerSystem

    if (-not $script:State.Contains('pagefile:wasAutomatic')) {
        Write-Skp '没有页面文件的原始记录，跳过页面文件恢复。'
    }
    elseif ([bool]$script:State['pagefile:wasAutomatic']) {
        if ($script:Cmd.ShouldProcess($env:COMPUTERNAME, '恢复系统管理页面文件')) {
            try {
                $cs | Set-CimInstance -Property @{ AutomaticManagedPagefile = $true } -ErrorAction Stop
                Write-Ok '已恢复为系统自动管理页面文件。'
                $script:RebootNeeded = $true
            } catch {
                Write-Wrn "恢复失败：$($_.Exception.Message)"
            }
        }
    }
    else {
        if ($script:Cmd.ShouldProcess($env:COMPUTERNAME, '恢复原来的自定义页面文件设置')) {
            try {
                $cs | Set-CimInstance -Property @{ AutomaticManagedPagefile = $false } -ErrorAction Stop
                $prev = @()
                if ($script:State.Contains('pagefile:previous') -and $script:State['pagefile:previous']) {
                    $prev = @($script:State['pagefile:previous'] | ConvertFrom-Json)
                }
                if ($prev.Count -eq 0) {
                    # 没有可恢复的记录，退回到系统自动管理（最稳妥）
                    $cs | Set-CimInstance -Property @{ AutomaticManagedPagefile = $true } -ErrorAction Stop
                    Write-Ok '没有原始记录，已恢复为系统自动管理页面文件。'
                } else {
                    foreach ($p in $prev) {
                        New-CimInstance -ClassName Win32_PageFileSetting -Property @{
                            Name        = $p.Name
                            InitialSize = [uint32]$p.InitialSize
                            MaximumSize = [uint32]$p.MaximumSize
                        } -ErrorAction Stop | Out-Null
                    }
                    Write-Ok "已恢复自定义页面文件设置（$($prev.Count) 项）。"
                }
                $script:RebootNeeded = $true
            } catch {
                Write-Wrn "恢复失败：$($_.Exception.Message)"
            }
        }
    }

    # 恢复崩溃转储（0=无 1=完全 2=内核 3=小 7=自动）。
    # 有原始值就用原始值；没有记录时按 Windows 默认 7 处理。
    $dump = 7
    if ($script:State.Contains('crashdump:original')) { $dump = [int]$script:State['crashdump:original'] }
    if ($script:Cmd.ShouldProcess($CrashControlKey, "恢复 CrashDumpEnabled = $dump")) {
        try {
            Set-ItemProperty -LiteralPath $CrashControlKey -Name 'CrashDumpEnabled' -Value $dump -Type DWord -ErrorAction Stop
            Write-Ok "内核崩溃转储已恢复（CrashDumpEnabled = $dump）。"
        } catch {
            Write-Wrn "恢复崩溃转储失败：$($_.Exception.Message)"
        }
    }
}

# ============================================================ 主流程

try {
    if ($Revert) {
        $parts = @('Services','ServerManager','VisualEffects','PowerPlan','WindowsUpdate','Pagefile','Defender') |
                 Where-Object { Test-RevertPart $_ }
        Write-Host "`n*** 回滚模式：$($parts -join ', ') ***" -ForegroundColor Magenta

        # 第 2 步的服务；Windows Update 相关服务归 WindowsUpdate 部分管
        if (Test-RevertPart 'Services')      { Invoke-ServiceRestore -Exclude $WuServices }
        if (Test-RevertPart 'ServerManager') { Invoke-ServerManagerRestore }
        if ((Test-RevertPart 'VisualEffects') -or (Test-RevertPart 'PowerPlan')) {
            Invoke-SystemTuningRestore -Visual (Test-RevertPart 'VisualEffects') -Power (Test-RevertPart 'PowerPlan')
        }
        if (Test-RevertPart 'WindowsUpdate') { Invoke-WindowsUpdateRestore }
        if (Test-RevertPart 'Pagefile')      { Invoke-PagefileRestore }
        if (Test-RevertPart 'Defender')      { Invoke-DefenderRestore }
    }
    else {
        if (-not $SkipDefender)      { Invoke-DefenderRemoval }
        if (-not $SkipServices)      { Invoke-ServiceTrim }
        if (-not $SkipServerManager) { Invoke-ServerManagerTrim }
        if (-not $SkipSystemTuning)  { Invoke-SystemTuning }
        if (-not $SkipWindowsUpdate) { Invoke-WindowsUpdateTrim }
        if ($DisablePagefile) { Invoke-PagefileDisable } else { Show-PagefileAdvice }
    }

    # ---------------- 收尾：输出实际资源状况
    Write-Step '当前资源状况'
    $os2  = Get-CimInstance -ClassName Win32_OperatingSystem
    $pf2  = @(Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction SilentlyContinue)
    $cs2  = Get-CimInstance -ClassName Win32_ComputerSystem

    Write-Host ("   物理内存   : {0} GB" -f [math]::Round($os2.TotalVisibleMemorySize / 1MB, 2))
    Write-Host ("   可用内存   : {0} GB" -f [math]::Round($os2.FreePhysicalMemory / 1MB, 2))
    Write-Host ("   提交上限   : {0} GB" -f [math]::Round($os2.TotalVirtualMemorySize / 1MB, 2))
    Write-Host ("   自动管理页面文件 : {0}" -f $cs2.AutomaticManagedPagefile)
    if ($pf2.Count -gt 0) {
        foreach ($p in $pf2) {
            Write-Host ("   页面文件   : {0}  已分配 {1} MB" -f $p.Name, $p.AllocatedBaseSize)
        }
    } else {
        Write-Host ("   页面文件   : 无（已禁用）")
    }

    Write-Host ''
    if ($script:RebootNeeded) {
        Write-Host '需要重启才能完全生效：' -ForegroundColor Yellow
        Write-Host '    Restart-Computer' -ForegroundColor Yellow
        Write-Host '    （重启后请确认 MT5 能正常启动、能正常下新订单）' -ForegroundColor Yellow
    } else {
        Write-Host '无需重启。' -ForegroundColor Green
    }

    if (-not $Revert) {
        Write-Host ''
        Write-Host "状态文件：$StateFile" -ForegroundColor DarkGray
        Write-Host '如需撤销：.\Optimize-System.ps1 -Revert' -ForegroundColor DarkGray
        Write-Host '只撤销部分：.\Optimize-System.ps1 -RevertPart PowerPlan,Pagefile（可选值见 Get-Help .\Optimize-System.ps1 -Parameter RevertPart）' -ForegroundColor DarkGray
    }
}
catch {
    Write-Host ''
    Write-Host "执行出错：$($_.Exception.Message)" -ForegroundColor Red
    Write-Host "位置：$($_.InvocationInfo.PositionMessage)" -ForegroundColor Red
    exit 1
}
finally {
    if ($startedLog) { try { Stop-Transcript | Out-Null } catch { } }
}
