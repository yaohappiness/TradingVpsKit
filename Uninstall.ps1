#Requires -RunAsAdministrator
param([switch]$KeepAutoLogon)
$ErrorActionPreference = 'Stop'
$dir = Join-Path $env:ProgramFiles 'TradingVpsKit'

# 删除工具不会撤销自动登录，须在微软界面中单独禁用。
if (!$KeepAutoLogon) {
    & "$PSScriptRoot\Install.ps1" -AutoLogon -DisableDialog
    if ((Read-Host 'Did you click DISABLE in Autologon? Type YES to continue') -ne 'YES') { return }
}
$t = Get-ScheduledTask -TaskName 'TradingVpsKit-Heartbeat' -TaskPath '\' -ErrorAction SilentlyContinue
if ($t) {
    Stop-ScheduledTask -InputObject $t
    Unregister-ScheduledTask -InputObject $t -Confirm:$false
}

# 仅删除已知文件。
foreach ($n in 'Heartbeat.ps1','config.json','Autologon64.exe') {
    $f = Join-Path $dir $n
    if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
}
Write-Host 'Heartbeat removed. Pause the check in Healthchecks to avoid alerts.'

# 保留历史日志，便于卸载后排查故障。
Write-Host "Logs retained: $env:ProgramData\TradingVpsKit\Logs"
