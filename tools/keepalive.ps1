# 久序 Supabase 保活脚本（本地备份方案）
#
# 作用：请求一次 Supabase REST 接口，产生真实数据库活动，避免免费项目
#       7 天无活动被自动暂停。默认直接读 lib/config.dart，App 连哪个项目
#       就 ping 哪个，不用重复填地址。
#
# 用法：
#   pwsh -File tools\keepalive.ps1
#   pwsh -File tools\keepalive.ps1 -Url https://xxx.supabase.co -Key sb_publishable_xxx
#   powershell -File tools\keepalive.ps1        # Windows PowerShell 5.1 也能跑
#
# 退出码：0 = 正常（HTTP 200）；1 = 失败（暂停 / 域名解析失败 / key 无效等）

param(
    [string]$Url,
    [string]$Key,
    [string]$Table = 'keepalive',
    [int]$TimeoutSec = 30
)

$ErrorActionPreference = 'Continue'
$repoRoot = Split-Path -Parent $PSScriptRoot
$logDir = Join-Path $repoRoot '.keepalive'
$logFile = Join-Path $logDir 'local.log'

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        Add-Content -LiteralPath $logFile -Value $line -Encoding utf8
    } catch { }
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        default { Write-Host $line }
    }
}

# 没传参数就从 lib/config.dart 解析，保证只维护一处
if (-not $Url -or -not $Key) {
    $cfgPath = Join-Path $repoRoot 'lib\config.dart'
    if (Test-Path -LiteralPath $cfgPath) {
        $cfgText = Get-Content -LiteralPath $cfgPath -Raw
        if (-not $Url) {
            $m = [regex]::Match($cfgText, 'https://[a-z0-9]+\.supabase\.co')
            if ($m.Success) { $Url = $m.Value }
        }
        if (-not $Key) {
            $m = [regex]::Match($cfgText, 'sb_publishable_[A-Za-z0-9_-]+')
            if ($m.Success) { $Key = $m.Value }
        }
    }
}

if (-not $Url -or -not $Key) {
    Write-Log "没拿到项目地址或 key：检查 lib\config.dart，或用 -Url / -Key 传入" 'ERROR'
    exit 1
}

$Url = $Url.TrimEnd('/')
$projectHost = ([uri]$Url).Host

Write-Log "项目: $Url"

# 先查 DNS：免费项目被暂停后域名会停止解析（NXDOMAIN），先给明确提示
$dnsOk = $true
try {
    $null = Resolve-DnsName -Name $projectHost -Type A -ErrorAction Stop
} catch {
    $dnsOk = $false
}
if (-not $dnsOk) {
    Write-Log "域名 $projectHost 解析失败（NXDOMAIN）：项目很可能已被暂停，去 Supabase Dashboard → 选中项目 → Resume project" 'ERROR'
    exit 1
}

function Invoke-KeepalivePing {
    param([string]$TableName)

    $tmp = Join-Path $env:TEMP ("jiuxu-keepalive-" + [guid]::NewGuid().ToString('n') + ".json")
    $errFile = Join-Path $env:TEMP ("jiuxu-keepalive-" + [guid]::NewGuid().ToString('n') + ".err")
    $target = "$Url/rest/v1/$TableName" + "?select=id&limit=1"

    $code = & curl.exe -sS --max-time $TimeoutSec -o $tmp -w '%{http_code}' $target `
        -H "apikey: $Key" -H "Authorization: Bearer $Key" 2>$errFile
    if ($LASTEXITCODE -ne 0) { $code = '000' }
    if ("$code" -notmatch '^\d{3}') { $code = '000' }

    $body = ''
    $rawBody = Get-Content -LiteralPath $tmp -Raw -ErrorAction SilentlyContinue
    if ($null -ne $rawBody) { $body = "$rawBody" }
    $err = ''
    $rawErr = Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue
    if ($null -ne $rawErr) { $err = "$rawErr".Trim() }

    Remove-Item -LiteralPath $tmp, $errFile -ErrorAction SilentlyContinue

    [pscustomobject]@{ Code = "$code"; Body = $body; ErrorText = $err }
}

$result = Invoke-KeepalivePing -TableName $Table
Write-Log "GET /rest/v1/$Table -> HTTP $($result.Code)"

# 没跑新版 schema 时 keepalive 表不存在，退回 notes 表（同样能产生数据库活动）
if ($result.Code -eq '404') {
    Write-Log "keepalive 表不存在（还没执行新版 supabase_schema.sql），改 ping notes 表" 'WARN'
    $result = Invoke-KeepalivePing -TableName 'notes'
    Write-Log "GET /rest/v1/notes -> HTTP $($result.Code)"
}

switch ($result.Code) {
    '200' {
        Write-Log "保活成功：数据库活动已产生，项目不会被暂停" 'INFO'
        Write-Log ("返回: " + ($result.Body -replace '\s+', ' ').Trim())
        exit 0
    }
    '000' {
        if ($result.ErrorText) { Write-Log "curl: $($result.ErrorText)" 'ERROR' }
        Write-Log "请求没拿到 HTTP 状态：DNS / 网络不通，或项目已被暂停、删除" 'ERROR'
        exit 1
    }
    '540' {
        Write-Log "项目处于暂停状态（HTTP 540），去 Dashboard → Resume project" 'ERROR'
        exit 1
    }
    '503' {
        Write-Log "项目不可用（HTTP 503）；若显示 paused，去 Dashboard → Resume project" 'ERROR'
        exit 1
    }
    { $_ -in '401', '403' } {
        Write-Log "key 无效或无权限（HTTP $($result.Code)）：检查 lib\config.dart 的 anonKey 是不是该项目的 publishable / anon key" 'ERROR'
        exit 1
    }
    default {
        Write-Log "保活失败，HTTP $($result.Code)：$($result.Body)" 'ERROR'
        exit 1
    }
}
