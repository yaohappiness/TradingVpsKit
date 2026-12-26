[CmdletBinding()]
param(
    [string]$ConfigPath = "$PSScriptRoot\config.json",
    [string]$Url, [string]$Method, [int]$IntervalSeconds,
    [int]$TimeoutSeconds, [int]$Retries, [int]$RetryDelaySeconds,
    [string]$Body, [string]$ContentType,
    [switch]$Once, [switch]$ValidateOnly, [guid]$RunId = [guid]::Empty
)
$ErrorActionPreference = 'Stop'
# 安装版使用全机日志目录；解压后独立试运行使用当前用户目录，无需管理员权限。
$root = $env:LOCALAPPDATA
if ($RunId -ne [guid]::Empty -or $PSScriptRoot -eq (Join-Path $env:ProgramFiles 'TradingVpsKit')) {
    $root = $env:ProgramData
}
$logDir = Join-Path $root 'TradingVpsKit\Logs'
$log = Join-Path $logDir 'heartbeat.log'
# 在读取配置和发起请求之前记录启动，方便定位 SYSTEM 环境中的故障。
$continuous = !$Once -and !$ValidateOnly
function Write-StateLine([string]$Message) {
    if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -gt 1048576) {
        Move-Item -LiteralPath $log -Destination "$log.old" -Force
    }
    Add-Content -LiteralPath $log -Value "$(Get-Date -Format o) run=$RunId $Message" -Encoding UTF8
}
if ($continuous) {
    [IO.Directory]::CreateDirectory($logDir) | Out-Null
    Write-StateLine "starting pid=$PID"
}
$stage = 'config'
try {
    $cli = $PSBoundParameters
    $cfg = @{}
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        try { $cfg=Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json }
        catch { throw 'Invalid configuration JSON.' }
    } elseif ($cli.ContainsKey('ConfigPath')) { throw 'Configuration file not found.' }

    # 同名参数按命令行、环境变量、JSON、默认值的顺序取值。
    function Setting($key,$default) {
        if ($cli.ContainsKey($key)) { return $cli[$key] }
        $name = 'TRADINGVPSKIT_'+($key -creplace '([a-z])([A-Z])','$1_$2').ToUpperInvariant()
        $v = [Environment]::GetEnvironmentVariable($name)
        if ($null -ne $v) { return $v }
        if ($null -ne $cfg.$key) { return $cfg.$key }
        return $default
    }

    # 拒绝越界数值，避免零间隔造成密集请求。
    function Number($key,$default,$min,$max) {
        $v = Setting $key $default
        if ("$v" -notmatch '^\d{1,6}$' -or [int]$v -lt $min -or [int]$v -gt $max) { throw "Invalid $key ($min..$max)." }
        return [int]$v
    }

    $Url = [string](Setting 'Url' '')
    $Method = ([string](Setting 'Method' 'POST')).ToUpperInvariant()
    $IntervalSeconds = Number 'IntervalSeconds' 60 5 86400
    $TimeoutSeconds = Number 'TimeoutSeconds' 10 1 300
    $Retries = Number 'Retries' 1 0 10
    $RetryDelaySeconds = Number 'RetryDelaySeconds' 3 1 300
    $Body = [string](Setting 'Body' '')
    $ContentType = [string](Setting 'ContentType' 'text/plain; charset=utf-8')
    $uri = $null
    if (![Uri]::TryCreate($Url,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -ne 'https' -or !$uri.Host -or $uri.UserInfo -or $uri.Fragment -or $uri.AbsolutePath -eq '/' -or $Url -match 'REPLACE_ME') { throw 'Set a valid HTTPS ping URL.' }
    if ($Method -notin 'POST','GET','HEAD') { throw 'Use POST, GET or HEAD.' }
    if ($Body -and $Method -ne 'POST') { throw 'Body requires POST.' }
    $stage = 'http-init'
    Add-Type -AssemblyName System.Net.Http
    $media = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse($ContentType)
    if ($ValidateOnly) { Write-Output "Valid: $Method every $IntervalSeconds s";return }

    # 复用客户端，不跟随重定向，避免向其他地址转发心跳内容。
    [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)

    # 仅返回状态码。0 表示未获取响应，不把包含私密 URL 的异常写入日志。
    function PingOnce {
        $req = $null; $res=$null
        try {
            $req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method),$uri)
            if ($Method -eq 'POST') {
                $req.Content = [Net.Http.ByteArrayContent]::new([Text.Encoding]::UTF8.GetBytes($Body))
                $req.Content.Headers.ContentType = $media
            }
            $res = $client.SendAsync($req).GetAwaiter().GetResult()
            return [int]$res.StatusCode
        } catch {
            $cause = $_.Exception.GetBaseException()
            $script:failure = $cause.GetType().Name
            if ($cause -is [Net.WebException]) { $script:failure = $cause.Status.ToString() }
            if ($cause -is [Net.Sockets.SocketException]) { $script:failure = $cause.SocketErrorCode.ToString() }
            return 0
        }
        finally {
            if ($res) { $res.Dispose() }
            if ($req) { $req.Dispose() }
        }
    }

    $stage = 'request'
    $previous = $null
    try {
        while ($true) {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            for ($i=0;$i -le $Retries;$i++) {
                $code = PingOnce
                $ok = $code -ge 200 -and $code -lt 300
                if ($ok -or $i -eq $Retries) { break }
                Start-Sleep -Seconds $RetryDelaySeconds
            }
            $line = "success=$ok status=$code attempts=$($i+1)"
            if ($code -eq 0) { $line += " error=$script:failure" }
            if ($Once) {
                Write-Output "$(Get-Date -Format o) $line"
                if ($ok) { exit 0 }
                exit 1
            }

            # 仅记录首次结果和状态切换，超过 1 MiB 时保留一份旧日志。
            if ($null -eq $previous -or $previous -ne $ok) {
                Write-StateLine $line
                $previous = $ok
            }

            # 扣除本轮请求和重试耗时；超时后至少等待一秒，不补发积压请求。
            $stage = 'sleep'
            $remaining = [int](1000 * $IntervalSeconds - $clock.ElapsedMilliseconds)
            Start-Sleep -Milliseconds ([Math]::Max(1000, $remaining))
            $stage = 'request' 
        }
    } finally { $client.Dispose() }

} catch {
    if ($continuous) {
        Write-StateLine "fatal stage=$stage type=$($_.Exception.GetType().Name) line=$($_.InvocationInfo.ScriptLineNumber)"
    }
    throw
}
