# Update-ApiInventory.ps1
# Reads Application Gateway access logs from Log Analytics and writes
# a self-contained dashboard HTML. Read-only: nothing in Azure is changed.
#
#   powershell -File Update-ApiInventory.ps1            # real run
#   powershell -File Update-ApiInventory.ps1 -SelfTest  # offline check, no Azure
#   powershell -File Update-ApiInventory.ps1 -Setup     # store the credential
#Requires -Version 5.1

param(
    [switch]$SelfTest,
    [switch]$Setup,
    [string]$ConfigPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $Root 'config\config.json' }

# ponytail: one workspace, one query, 7-day window. Add per-gateway config
# and a time parameter when a second gateway or a longer window is needed.
$RouteQuery = @'
AGWAccessLogs
| where TimeGenerated > ago(7d)
| extend path = tostring(parse_url(requestUri).Path)
| summarize calls = count(),
            errors = countif(httpStatus >= 400),
            p95_ms = percentile(timeTaken, 95),
            last_seen = max(TimeGenerated)
        by listenerName, httpMethod, path, backendPoolName
| extend error_pct = round(100.0 * errors / calls, 2)
| project listener = listenerName, method = httpMethod, path,
          pool = backendPoolName, calls, errors, error_pct, p95_ms, last_seen
| order by calls desc
'@

$TrendQuery = @'
AGWAccessLogs
| where TimeGenerated > ago(7d)
| summarize calls = count() by day = bin(TimeGenerated, 1d)
| order by day asc
'@

$ClientQuery = @'
AGWAccessLogs
| where TimeGenerated > ago(7d)
| summarize calls = count() by clientIp
| top 8 by calls desc
'@

function Read-Config {
    if (-not (Test-Path $ConfigPath)) {
        throw "No config at $ConfigPath. Copy config\config.example.json and fill it in."
    }
    $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    # Extra keys (gatewayName, subscriptionId, resourceGroup, logTable) are
    # notes written by Set-ApiInventoryConfig.ps1. Only these four are required.
    foreach ($key in 'tenantId','clientId','workspaceId','credentialFile') {
        if (-not $cfg.$key) { throw "config is missing '$key'." }
    }
    return $cfg
}

function Unprotect-Credential([string]$Path) {
    if (-not (Test-Path $Path)) { throw "Credential file not found: $Path. Run with -Setup." }
    $protected = (Get-Content $Path -Raw).Trim()
    return ConvertTo-SecureString $protected
}

function Get-Token($cfg) {
    $secret = Unprotect-Credential $cfg.credentialFile
    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $cfg.clientId
        client_secret = (New-Object PSCredential '.', $secret).GetNetworkCredential().Password
        scope         = 'https://api.loganalytics.azure.com/.default'
    }
    $uri = "https://login.microsoftonline.com/$($cfg.tenantId)/oauth2/v2.0/token"
    $resp = Invoke-RestMethod -Method Post -Uri $uri -Body $body -ContentType 'application/x-www-form-urlencoded'
    if (-not $resp.access_token) { throw "Token response had no access_token." }
    return $resp.access_token
}

function Invoke-Kql($cfg, $token, $query) {
    $uri = "https://api.loganalytics.azure.com/v1/workspaces/$($cfg.workspaceId)/query"
    $resp = Invoke-RestMethod -Method Post -Uri $uri `
        -Headers @{ Authorization = "Bearer $token" } `
        -ContentType 'application/json' `
        -Body (@{ query = $query } | ConvertTo-Json)
    $table = $resp.tables[0]
    $cols = @($table.columns | ForEach-Object { $_.name })
    $rows = foreach ($r in $table.rows) {
        $o = [ordered]@{}
        for ($i = 0; $i -lt $cols.Count; $i++) { $o[$cols[$i]] = $r[$i] }
        [pscustomobject]$o
    }
    return @($rows)
}

function Get-DashboardData($routes, $trend, $clients) {
    return [pscustomobject]@{
        generated = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        sample    = $false
        routes    = @($routes | ForEach-Object {
            $_.last_seen = ([datetime]$_.last_seen).ToUniversalTime().ToString('yyyy-MM-dd'); $_ })
        trend     = @($trend | ForEach-Object {
            [pscustomobject]@{ day = ([datetime]$_.day).ToUniversalTime().ToString('yyyy-MM-dd'); calls = $_.calls } })
        clients   = @($clients)
    }
}

function Write-Log([string]$Message) {
    $dir = Join-Path $Root 'logs'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path (Join-Path $dir 'run.log') -Value $line -Encoding UTF8
    Write-Output $line
}

function Write-Dashboard($data, $outPath) {
    $templatePath = Join-Path $Root 'dashboard.template.html'
    $html = Get-Content $templatePath -Raw
    $json = $data | ConvertTo-Json -Depth 6 -Compress
    $html = $html.Replace('/*__DATA__*/', $json)
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($outPath, $html, $utf8)
}

function Invoke-Setup {
    $cfg = Read-Config
    $dir = Split-Path -Parent $cfg.credentialFile
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $secure = Read-Host "App registration client secret" -AsSecureString
    ConvertFrom-SecureString $secure | Set-Content $cfg.credentialFile -NoNewline
    Write-Output "Credential stored for this Windows account at $($cfg.credentialFile)."
}

function Invoke-SelfTest {
    $routes = @(
        [pscustomobject]@{listener='https-api'; method='GET'; path='/api/v1/customers'; pool='aks-customers'; calls=482310; errors=2411; error_pct=0.5; p95_ms=86; last_seen='2026-12-05T00:00:00Z'},
        [pscustomobject]@{listener='https-legacy'; method='GET'; path='/legacy/soap/billing'; pool='vmss-legacy'; calls=18440; errors=3688; error_pct=20.0; p95_ms=1200; last_seen='2026-12-03T00:00:00Z'}
    )
    $trend = @(
        [pscustomobject]@{day='2026-12-04T00:00:00Z'; calls=655800},
        [pscustomobject]@{day='2026-12-05T00:00:00Z'; calls=724400}
    )
    $clients = @([pscustomobject]@{clientIp='10.4.12.8'; calls=210440})

    $data = Get-DashboardData $routes $trend $clients
    if ($data.routes.Count -ne 2) { throw "expected 2 routes, got $($data.routes.Count)" }
    if ($data.trend.Count -ne 2) { throw "expected 2 trend points, got $($data.trend.Count)" }
    if ($data.clients.Count -ne 1) { throw "expected 1 client, got $($data.clients.Count)" }
    $worst = $data.routes | Sort-Object error_pct -Descending | Select-Object -First 1
    if ($worst.path -ne '/legacy/soap/billing') { throw "worst route not surfaced: $($worst.path)" }

    $out = if ($env:SELFTEST_OUT) { $env:SELFTEST_OUT } else { Join-Path $env:TEMP 'api-inventory-selftest.html' }
    Write-Dashboard $data $out
    $html = Get-Content $out -Raw
    if ($html -notmatch '"path":"/api/v1/customers"') { throw "dashboard HTML is missing the route data" }
    if ($html -match '/\*__DATA__\*/') { throw "data placeholder was not replaced" }
    if (-not $env:SELFTEST_OUT) { Remove-Item $out }
    Write-Output "self-test ok: 2 routes, worst error rate $($worst.error_pct)%"
}

if ($SelfTest) { Invoke-SelfTest; return }
if ($Setup)   { Invoke-Setup;   return }

$cfg = Read-Config
$token = Get-Token $cfg
$data = Get-DashboardData `
    (Invoke-Kql $cfg $token $RouteQuery) `
    (Invoke-Kql $cfg $token $TrendQuery) `
    (Invoke-Kql $cfg $token $ClientQuery)
$outDir = Join-Path $Root 'www'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }
$out = Join-Path $outDir 'index.html'
Write-Dashboard $data $out
Write-Log ("Wrote {0} routes to {1}" -f $data.routes.Count, $out)
