#Requires -RunAsAdministrator
#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Optimize,
    [switch]$All,
    [switch]$Heartbeat,
    [switch]$AutoLogon,
    [switch]$DisableDialog,
    [string]$ConfigPath="$PSScriptRoot\config.json"
)
$ErrorActionPreference = 'Stop'
if (![Environment]::Is64BitProcess) { throw 'Use 64-bit Windows PowerShell.' }
# 未指定组件时执行全部，包括系统优化。显式选择时只执行所选组件。
if ($DisableDialog -and (!$AutoLogon -or $All -or $Heartbeat -or $Optimize)) {
    throw '-DisableDialog 只能与 -AutoLogon 单独使用。'
}
if ($All -and ($AutoLogon -or $Heartbeat -or $Optimize)) {
    throw '请使用 -All 或单独选择组件。'
}
$fullInstall = $All -or !($AutoLogon -or $Heartbeat -or $Optimize)
$installHeartbeat = $fullInstall -or $Heartbeat
$installAutoLogon = $fullInstall -or $AutoLogon
$runOptimization = $fullInstall -or $Optimize
if ($runOptimization) {
    Write-Warning '本次包含系统优化：默认尝试卸载 Defender 并关闭自动更新（含安全补丁）。请确认已创建快照并安排替代防护及手动更新。'
}
# 单独优化不依赖心跳配置或安装目录。
if (!$installHeartbeat -and !$installAutoLogon) {
    & "$PSScriptRoot\Optimize-System.ps1"
    return
}

# SYSTEM 将执行此目录中的脚本；只允许管理员和 SYSTEM 管理程序及包含心跳地址的配置。
$dir = Join-Path $env:ProgramFiles 'TradingVpsKit'
if (!(Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
if ((Get-Item -LiteralPath $dir).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected install directory.' }
$acl = Get-Acl -LiteralPath $dir
$acl.SetAccessRuleProtection($true,$false)
foreach ($entry in @($acl.Access)) { $acl.RemoveAccessRuleSpecific($entry) }
foreach ($id in 'S-1-5-18','S-1-5-32-544') {
    $sid = [Security.Principal.SecurityIdentifier]::new($id)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
}
Set-Acl -LiteralPath $dir -AclObject $acl

# 先验证配置，再替换任务，避免配置错误导致旧任务被停止。
if ($installHeartbeat) {
    $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $src = "$PSScriptRoot\Heartbeat.ps1"
    & $exe -NoProfile -NonInteractive -File $src -ConfigPath $ConfigPath -ValidateOnly
    if ($LASTEXITCODE -ne 0) { throw 'Configuration validation failed.' }

    # 运行日志与程序分离。拒绝普通用户预先建立的目录或目录联接。
    $data = Join-Path $env:ProgramData 'TradingVpsKit'
    $logs = Join-Path $data 'Logs'
    foreach ($folder in @($data,$logs)) {
        if (!(Test-Path -LiteralPath $folder)) {
            [IO.Directory]::CreateDirectory($folder,$acl) | Out-Null
        }
        $item = Get-Item -LiteralPath $folder -Force
        if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe log directory.' }
        $owner = (Get-Acl -LiteralPath $folder).GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($owner -notin 'S-1-5-18','S-1-5-32-544',[Security.Principal.WindowsIdentity]::GetCurrent().User.Value) { throw 'Unexpected directory owner.' }
        Set-Acl -LiteralPath $folder -AclObject $acl
    }

    # 开机即运行，不依赖用户登录。发送周期由 Heartbeat.ps1 控制，不由任务计划重复触发。
    $name = 'TradingVpsKit-Heartbeat'
    $dest = "$dir\Heartbeat.ps1"
    $runId = [guid]::NewGuid().ToString()
    $argsText = '-NoProfile -NonInteractive -File "' + $dest + '" -ConfigPath "' + $dir + '\config.json" -RunId ' + $runId
    $action = New-ScheduledTaskAction -Execute $exe -Argument $argsText -WorkingDirectory $dir
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $old = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
    if ($old) { Stop-ScheduledTask -InputObject $old }
    if ((Resolve-Path -LiteralPath $src).Path -ne $dest) { Copy-Item -LiteralPath $src -Destination $dest -Force }
    if ((Resolve-Path -LiteralPath $ConfigPath).Path -ne "$dir\config.json") { Copy-Item -LiteralPath $ConfigPath -Destination "$dir\config.json" -Force }
    Register-ScheduledTask -TaskName $name -TaskPath '\' -User 'SYSTEM' -Action $action -Trigger $trigger -Settings $settings `
        -Description 'TradingVpsKit: HTTPS heartbeat, independent of interactive logon.' -Force | Out-Null
    Start-ScheduledTask -TaskName $name -TaskPath '\'
    # 只认可本次注册的任务写出的结果，不将任务调度成功当作发送成功。
    $logFile = Join-Path $logs 'heartbeat.log'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 500
        $entries = @(Get-Content -LiteralPath $logFile -Tail 12 -ErrorAction SilentlyContinue | Where-Object { $_ -like "*run=$runId *" })
        $result = $entries | Where-Object { $_ -match 'success=|fatal stage=' } | Select-Object -Last 1
        if ($result) { break }
    } while ($timer.Elapsed.TotalSeconds -lt 35)
    if ($result -match 'success=True') {
        Start-Sleep -Seconds 2
        $running = Get-ScheduledTask -TaskName $name -TaskPath '\'
        if ($running.State -ne 'Running') { throw "收到首次响应，但任务未保持运行。请检查 $logFile" }
        Write-Host "首次心跳已收到 HTTP 2xx 响应。$logFile"
    } elseif ($result) {
        throw "心跳未通过，任务已保留。$result"
    } else {
        $task = Get-ScheduledTask -TaskName $name -TaskPath '\'
        $info = $task | Get-ScheduledTaskInfo
        throw ('35 秒内未确认首次心跳。State={0} LastTaskResult=0x{1:X8} LogEntries={2}。任务已保留，请检查 {3}' -f $task.State,$info.LastTaskResult,$entries.Count,$logFile)
    }
}

# 仅运行签名有效的微软工具，密码在官方窗口输入，不经过本脚本。
if ($installAutoLogon) {
    $tool = "$dir\Autologon64.exe"
    function TrustedTool($file) {
        if (!(Test-Path -LiteralPath $file)) { return $false }
        $sig = Get-AuthenticodeSignature -LiteralPath $file
        return ($sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match '(^|,\s*)O=Microsoft Corporation(,|$)')
    }
    if (!(TrustedTool $tool)) {
        [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
        $tmp = Join-Path $dir ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $tmp | Out-Null
        try {
            try {
                Invoke-WebRequest -UseBasicParsing -Uri 'https://download.sysinternals.com/files/AutoLogon.zip' -OutFile "$tmp\tool.zip" -TimeoutSec 90
            } catch {
                throw "无法下载 Microsoft Autologon。请检查网络/DNS/代理，或从 Microsoft Sysinternals 官方页面手动下载 AutoLogon.zip：https://learn.microsoft.com/sysinternals/downloads/autologon。原始错误：$($_.Exception.Message)"
            }
            Expand-Archive -LiteralPath "$tmp\tool.zip" -DestinationPath "$tmp\files"
            $file = "$tmp\files\Autologon64.exe"
            if (!(TrustedTool $file)) { throw 'Microsoft Autologon verification failed. Not running.' }
            Copy-Item -LiteralPath $file -Destination $tool -Force
        } finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
    }
    if ($DisableDialog) { Write-Host 'Click DISABLE in Microsoft Autologon, then close the dialog.' } else { Write-Host 'Verify user and domain, enter the password, click Enable, then close the dialog.' }
    Write-Host 'For a local account, the computer name is:' $env:COMPUTERNAME
    Start-Process -FilePath $tool -Wait
    Write-Host 'Verify the result in Autologon. No automatic reboot.'
}

# 在所选安装组件执行完毕后调用独立优化脚本。
if ($runOptimization) {
    & "$PSScriptRoot\Optimize-System.ps1"
}
