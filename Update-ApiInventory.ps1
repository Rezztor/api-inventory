# Update-ApiInventory.ps1
# Builds an API inventory from Application Gateway access logs:
#   1. KQL turns raw requests into normalised routes (/orders/123 -> /orders/{id})
#      and drops noise: failed calls, OPTIONS/HEAD, static files, one-day spikes.
#   2. data\inventory.json keeps every route across runs, so each route is
#      New, Changed, Active or Unused, and is dropped after 90 days unseen.
#   3. The gateway's own path rules, or config\known-apis.txt if present,
#      mark routes that nobody declared as Shadow.
#   4. Each route gets risk flags and a score from 1 to 10.
# Writes a self-contained www\index.html. Read-only: nothing in Azure changes.
#
#   powershell -File Update-ApiInventory.ps1              # real run
#   powershell -File Update-ApiInventory.ps1 -SelfTest    # offline check, no Azure
#   powershell -File Update-ApiInventory.ps1 -Setup       # store the credential
#   powershell -File Update-ApiInventory.ps1 -ShowQueries # print the KQL as JSON
#Requires -Version 5.1

param(
    [switch]$SelfTest,
    [switch]$Setup,
    [switch]$ShowQueries,
    [string]$ConfigPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $Root 'config\config.json' }
$StatePath = Join-Path $Root 'data\inventory.json'
$KnownPath = Join-Path $Root 'config\known-apis.txt'

# A path segment that is an identifier rather than part of the route: a number,
# GUID, date, long hex, long token or e-mail address. The same regex runs in KQL
# (RE2) and in the self-test (.NET), so it uses only syntax both accept.
$SegmentRx = '/(?:[0-9]+|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|[0-9]{4}-[0-9]{2}-[0-9]{2}|[0-9a-fA-F]{16,}|[A-Za-z0-9_=-]{32,}|[^/]+@[^/]+)/'
$StaticRx  = '(?i)\.(?:js|css|map|png|jpe?g|gif|svg|ico|webp|woff2?|ttf|eot|html?|txt)$'

# AGWAccessLogs columns are PascalCase and KQL is case-sensitive. TimeTaken is
# in seconds. A route is discovered only from 2xx/304 answers on at least
# minDays separate days, so scanners and redirect listeners (404, 301) and
# one-day spikes do not create routes. The replace runs twice because a single
# pass skips every other ID in a run like /1/2/3.
# ponytail: ipv4_is_private is null for IPv6, so IPv6 callers never count as
# external. Add an IPv6 private-range check when the gateway has IPv6 listeners.
$RouteQueryTemplate = @'
AGWAccessLogs
| where TimeGenerated > ago(__DAYS__d)
| where HttpMethod !in ("OPTIONS", "HEAD", "")
| extend p = strcat(tostring(split(RequestUri, "?")[0]), "/")
| extend p = replace_regex(p, @"__SEG__", "/{id}/")
| extend p = replace_regex(p, @"__SEG__", "/{id}/")
| extend path = trim_end(@"/+", p)
| extend path = iff(isempty(path), "/", path)
| where not(path matches regex @"__STATIC__")
| extend is_ok = HttpStatus between (200 .. 299) or HttpStatus == 304
| summarize calls = count(),
            ok_calls = countif(is_ok),
            ok_days = dcountif(startofday(TimeGenerated), is_ok),
            denied = countif(HttpStatus in (401, 403)),
            errors = countif(HttpStatus >= 400),
            server_errors = countif(HttpStatus >= 500),
            external = countif(ipv4_is_private(ClientIp) == false),
            p95_ms = round(1000 * percentile(TimeTaken, 95)),
            first_seen = min(TimeGenerated),
            last_ok = maxif(TimeGenerated, is_ok),
            listener = strcat_array(array_sort_asc(make_set(ListenerName, 3)), ", "),
            rule = strcat_array(array_sort_asc(make_set(RuleName, 3)), ", "),
            pool = strcat_array(array_sort_asc(make_set(BackendPoolName, 3)), ", "),
            waf = take_anyif(WafMode, isnotempty(WafMode))
        by host = tolower(Host), method = HttpMethod, path
| where ok_calls >= __MINCALLS__ and ok_days >= __MINDAYS__
| top __MAXROUTES__ by calls desc
'@

$TrendQueryTemplate = @'
AGWAccessLogs
| where TimeGenerated > ago(__DAYS__d)
| summarize calls = count(), errors = countif(HttpStatus >= 400) by day = startofday(TimeGenerated)
| order by day asc
'@

$ClientQueryTemplate = @'
AGWAccessLogs
| where TimeGenerated > ago(__DAYS__d)
| summarize calls = count() by ClientIp
| top 8 by calls desc
| project clientIp = ClientIp, calls
'@

# ---------------------------------------------------------------- helpers
function Get-Prop($Obj, [string]$Name) {
    if ($null -ne $Obj -and $Obj.PSObject.Properties[$Name]) { return $Obj.$Name }
}
function Test-Placeholder($Value) { return (-not $Value) -or ([string]$Value -match '^<.*>$') }

function ConvertTo-Utc($Value) {
    if ($null -eq $Value -or "$Value" -eq '') { return [datetime]::MinValue }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq 'Unspecified') { return [datetime]::SpecifyKind($Value, 'Utc') }
        return $Value.ToUniversalTime()
    }
    return [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal')
}
function Format-Utc($Value) { return (ConvertTo-Utc $Value).ToString('yyyy-MM-ddTHH:mm:ssZ') }
function Format-Day($Value) {
    $d = ConvertTo-Utc $Value
    if ($d -eq [datetime]::MinValue) { return '' }
    return $d.ToString('yyyy-MM-dd')
}
# Route keys are case-sensitive: /Orders and /orders are different routes.
function New-RouteTable { return New-Object System.Collections.Hashtable ([StringComparer]::Ordinal) }

function Read-Config {
    if (-not (Test-Path $ConfigPath)) {
        throw "No config at $ConfigPath. Copy config\config.example.json and fill it in."
    }
    $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    # gatewayName, subscriptionId and resourceGroup are optional. Without them
    # the gateway path rules are skipped and shadow detection uses only
    # config\known-apis.txt, if it exists.
    foreach ($key in 'tenantId','clientId','workspaceId','credentialFile') {
        if (Test-Placeholder (Get-Prop $cfg $key)) { throw "config is missing '$key'." }
    }
    return $cfg
}

function Get-Options($Cfg) {
    $o = [ordered]@{ windowDays = 7; minCalls = 10; minDays = 2; maxRoutes = 5000; newDays = 7; retireDays = 90 }
    foreach ($k in @($o.Keys)) {
        $v = Get-Prop $Cfg $k
        if ($null -ne $v) { $o[$k] = [int]$v }
        if ($o[$k] -lt 1) { throw "config '$k' must be 1 or more." }
    }
    if ($o.minDays -gt $o.windowDays) { throw "config 'minDays' cannot be more than 'windowDays'." }
    return [pscustomobject]$o
}

function Get-Queries($Opt) {
    $tokens = [ordered]@{
        '__DAYS__' = $Opt.windowDays; '__SEG__' = $SegmentRx; '__STATIC__' = $StaticRx
        '__MINCALLS__' = $Opt.minCalls; '__MINDAYS__' = $Opt.minDays; '__MAXROUTES__' = $Opt.maxRoutes
    }
    $q = [ordered]@{ RouteQuery = $RouteQueryTemplate; TrendQuery = $TrendQueryTemplate; ClientQuery = $ClientQueryTemplate }
    foreach ($k in @($q.Keys)) { foreach ($t in $tokens.Keys) { $q[$k] = $q[$k].Replace($t, [string]$tokens[$t]) } }
    return $q
}

# The same normalisation as the KQL, so the self-test can prove the regex.
function ConvertTo-RoutePath([string]$Uri) {
    $p = ($Uri -split '\?', 2)[0] + '/'
    $p = [regex]::Replace($p, $SegmentRx, '/{id}/')
    $p = [regex]::Replace($p, $SegmentRx, '/{id}/')
    $p = $p.TrimEnd('/')
    if (-not $p) { $p = '/' }
    return $p
}

function Unprotect-Credential([string]$Path) {
    if (-not (Test-Path $Path)) { throw "Credential file not found: $Path. Run with -Setup." }
    return ConvertTo-SecureString ((Get-Content $Path -Raw).Trim())
}

function Get-Token($Cfg, [string]$Scope) {
    $secret = Unprotect-Credential $Cfg.credentialFile
    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $Cfg.clientId
        client_secret = (New-Object PSCredential '.', $secret).GetNetworkCredential().Password
        scope         = $Scope
    }
    $uri = "https://login.microsoftonline.com/$($Cfg.tenantId)/oauth2/v2.0/token"
    $resp = Invoke-RestMethod -Method Post -Uri $uri -Body $body -ContentType 'application/x-www-form-urlencoded'
    if (-not $resp.access_token) { throw "Token response had no access_token." }
    return $resp.access_token
}

function Invoke-Kql($Cfg, $Token, $Query) {
    $uri = "https://api.loganalytics.azure.com/v1/workspaces/$($Cfg.workspaceId)/query"
    $resp = Invoke-RestMethod -Method Post -Uri $uri -TimeoutSec 300 `
        -Headers @{ Authorization = "Bearer $Token" } `
        -ContentType 'application/json' `
        -Body (@{ query = $Query } | ConvertTo-Json)
    $table = $resp.tables[0]
    $cols = @($table.columns | ForEach-Object { $_.name })
    $rows = foreach ($r in $table.rows) {
        $o = [ordered]@{}
        for ($i = 0; $i -lt $cols.Count; $i++) { $o[$cols[$i]] = $r[$i] }
        [pscustomobject]$o
    }
    return @($rows)
}

# ---------------------------------------------------------------- state
function Read-State([string]$Path) {
    $s = @{ created = $null; routes = (New-RouteTable) }
    if (-not $Path -or -not (Test-Path $Path)) { return $s }
    # A corrupt file stops the run instead of silently restarting the history.
    $j = Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $s.created = Get-Prop $j 'created'
    foreach ($r in @(Get-Prop $j 'routes')) { if ($r) { $s.routes[[string]$r.key] = $r } }
    return $s
}

# Written to a temp file and moved over, so a crash mid-write cannot leave a
# half-written history.
function Save-State($State, [string]$Path) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $obj = [pscustomobject]@{ created = $State.created; routes = @($State.routes.Values | Sort-Object key) }
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $obj -Depth 5), (New-Object Text.UTF8Encoding $false))
    Move-Item -Path $tmp -Destination $Path -Force
}

$StatFields = 'calls','ok_calls','errors','server_errors','denied','external','p95_ms'

# Returns a new state; the one passed in is not modified.
# ponytail: a route that falls below minCalls/minDays counts as Unused and its
# last_seen stops moving, so a route called a few times a week is dropped after
# retireDays. Track low-volume hits on known routes if that turns up in practice.
function Update-State($State, $Rows, [datetime]$Now, $Opt) {
    $nowS = Format-Utc $Now
    $created = $State.created
    if (-not $created) { $created = $nowS }
    $next = New-RouteTable
    foreach ($r in $Rows) {
        $key = '{0} {1}{2}' -f $r.method, $r.host, $r.path
        $rec = [ordered]@{
            key = $key; host = [string]$r.host; method = [string]$r.method; path = [string]$r.path
            listener = [string]$r.listener; rule = [string]$r.rule; pool = [string]$r.pool
            waf = [string](Get-Prop $r 'waf')
            first_seen = Format-Utc $r.first_seen; last_seen = Format-Utc $r.last_ok
            added = $nowS; changed = ''; change_note = ''
        }
        foreach ($f in $StatFields) { $rec[$f] = [int64]$r.$f }
        $old = $State.routes[$key]
        if ($old) {
            $rec.added = $old.added
            if ((ConvertTo-Utc $old.first_seen) -lt (ConvertTo-Utc $rec.first_seen)) { $rec.first_seen = $old.first_seen }
            $rec.changed = $old.changed; $rec.change_note = $old.change_note
            $diff = @(foreach ($f in 'listener','rule','pool') { if ([string]$old.$f -cne $rec[$f]) { "$f $($old.$f) -> $($rec[$f])" } })
            if ($diff.Count) { $rec.changed = $nowS; $rec.change_note = $diff -join '; ' }
        }
        $next[$key] = [pscustomobject]$rec
    }
    $cutoff = $Now.AddDays(-$Opt.retireDays)
    foreach ($old in $State.routes.Values) {
        if ($next.ContainsKey([string]$old.key)) { continue }
        if ((ConvertTo-Utc $old.last_seen) -lt $cutoff) { continue }   # retired
        $rec = [ordered]@{}
        foreach ($p in $old.PSObject.Properties) { $rec[$p.Name] = $p.Value }
        foreach ($f in $StatFields) { $rec[$f] = 0 }
        $next[[string]$old.key] = [pscustomobject]$rec
    }
    return @{ created = $created; routes = $next }
}

# The first run is the baseline: nothing in it is New.
function Get-Status($Route, [datetime]$Now, [datetime]$Created, $Opt) {
    if ($Route.calls -eq 0) { return 'Unused' }
    $recent = $Now.AddDays(-$Opt.newDays)
    $added = ConvertTo-Utc $Route.added
    if ($added -gt $Created -and $added -ge $recent) { return 'New' }
    if ($Route.changed -and (ConvertTo-Utc $Route.changed) -ge $recent) { return 'Changed' }
    return 'Active'
}

# ---------------------------------------------------------------- shadow
function Get-GatewayConfig($Cfg) {
    $sub = Get-Prop $Cfg 'subscriptionId'; $rg = Get-Prop $Cfg 'resourceGroup'; $name = Get-Prop $Cfg 'gatewayName'
    if ((Test-Placeholder $sub) -or (Test-Placeholder $rg) -or (Test-Placeholder $name)) { return $null }
    $token = Get-Token $Cfg 'https://management.azure.com/.default'
    $uri = "https://management.azure.com/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.Network/applicationGateways/${name}?api-version=2023-09-01"
    return Invoke-RestMethod -Method Get -Uri $uri -TimeoutSec 60 -Headers @{ Authorization = "Bearer $token" }
}

# Returns @{ routing = @{ rule name -> @{ basic; rules = @(@{ name; paths }) } }; pathRules = @{ path rule name -> $true } }
# Names are lower case.
function Get-RuleMap($Gateway) {
    $props = Get-Prop $Gateway 'properties'
    $maps = @{}
    foreach ($m in @(Get-Prop $props 'urlPathMaps') | Where-Object { $_ }) { $maps[([string]$m.id).ToLower()] = $m }
    $routing = @{}; $pathRules = @{}
    foreach ($r in @(Get-Prop $props 'requestRoutingRules') | Where-Object { $_ }) {
        $mapId = [string](Get-Prop (Get-Prop (Get-Prop $r 'properties') 'urlPathMap') 'id')
        $entry = @{ basic = $true; rules = @() }
        if ($mapId -and $maps.ContainsKey($mapId.ToLower())) {
            $entry.basic = $false
            $entry.rules = @(foreach ($pr in @(Get-Prop (Get-Prop $maps[$mapId.ToLower()] 'properties') 'pathRules') | Where-Object { $_ }) {
                $pathRules[([string]$pr.name).ToLower()] = $true
                [pscustomobject]@{ name = [string]$pr.name; paths = @(Get-Prop (Get-Prop $pr 'properties') 'paths') }
            })
        }
        $routing[([string]$r.name).ToLower()] = $entry
    }
    return @{ routing = $routing; pathRules = $pathRules }
}

# 'rule:<path rule>' = an explicit path rule sends it to a backend.
# 'default'          = only the path map's catch-all does (shadow).
# 'basic'            = the rule has no path map, so every path is expected.
# 'unknown'          = the rule in the log is not in the current config.
# App Gateway path patterns are exact or end in /*, matched case-insensitively,
# which is what -like does.
function Resolve-Declared($Route, $RuleMap) {
    if ($null -eq $RuleMap) { return '' }
    $sawDefault = $false; $sawBasic = $false
    foreach ($rn in ([string]$Route.rule -split ',\s*')) {
        if (-not $rn) { continue }
        $k = $rn.ToLower()
        if ($RuleMap.pathRules.ContainsKey($k)) { return "rule:$rn" }   # the log names the path rule itself
        if (-not $RuleMap.routing.ContainsKey($k)) { continue }
        $e = $RuleMap.routing[$k]
        if ($e.basic) { $sawBasic = $true; continue }
        foreach ($pr in $e.rules) { foreach ($p in $pr.paths) { if ($Route.path -like $p) { return "rule:$($pr.name)" } } }
        $sawDefault = $true
    }
    if ($sawDefault) { return 'default' }
    if ($sawBasic) { return 'basic' }
    return 'unknown'
}

# config\known-apis.txt: one route per line, "METHOD /path" or "/path", with
# * as a wildcard and # for comments. Returns $null when the file is missing.
# ponytail: paths only, no host. Add a host column when one gateway serves
# two hostnames whose paths overlap.
function Read-KnownApis([string]$Path) {
    if (-not (Test-Path $Path)) { return $null }
    $list = @(Get-Content $Path -Encoding UTF8 | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') } | ForEach-Object {
        $parts = @($_ -split '\s+', 2)
        if ($parts.Count -eq 2) { [pscustomobject]@{ method = $parts[0].ToUpper(); path = $parts[1] } }
        else { [pscustomobject]@{ method = '*'; path = $parts[0] } }
    })
    return ,$list
}

function Test-Known($Route, $Known) {
    foreach ($k in $Known) {
        if (($k.method -eq '*' -or $k.method -eq $Route.method) -and $Route.path -like $k.path) { return $true }
    }
    return $false
}

# ---------------------------------------------------------------- risk
# Like Wallarm's score: each flag has a weight, the score is the highest weight
# plus one for each further flag, capped at 10. 1 means no flags; 8+ is high.
function Add-Risk($Routes) {
    $verRx = '^(.*?/)v(\d+)(/|$)'
    $latest = @{}
    foreach ($r in $Routes) {
        if ($r.calls -gt 0 -and $r.path -match $verRx) {
            $fam = $r.host + $Matches[1]; $v = [int]$Matches[2]
            if (-not $latest.ContainsKey($fam) -or $latest[$fam] -lt $v) { $latest[$fam] = $v }
        }
    }
    foreach ($r in $Routes) {
        $f = [ordered]@{}
        if ($r.shadow) { $f['shadow'] = 8 }
        if ($r.path -match $verRx) {
            $top = $latest[$r.host + $Matches[1]]
            if ($top -and [int]$Matches[2] -lt $top) { $f["old version (v$top exists)"] = 7 }
        }
        if ($r.waf -eq 'Detection') { $f['WAF in detection mode'] = 5 }
        if ($r.calls -gt 0) {
            if (100 * $r.server_errors / $r.calls -ge 5) { $f['5xx >= 5%'] = 5 }
            if (100 * $r.denied / $r.calls -ge 20) { $f['401/403 >= 20%'] = 4 }
            if ($r.external -gt 0) { $f['external callers'] = 3 }
        }
        $r.flags = @($f.Keys)
        $r.risk = 1
        if ($f.Count) { $r.risk = [math]::Min(10, ($f.Values | Measure-Object -Maximum).Maximum + $f.Count - 1) }
    }
}

# ---------------------------------------------------------------- output
function Get-DashboardData($State, $Trend, $Clients, $RuleMap, $Known, [datetime]$Now, $Opt, [string]$GatewayNote) {
    $created = ConvertTo-Utc $State.created
    $routes = @(foreach ($r in $State.routes.Values) {
        $declared = Resolve-Declared $r $RuleMap
        $isKnown = $null
        if ($null -ne $Known) { $isKnown = Test-Known $r $Known }
        $shadow = $declared -eq 'default'
        if ($null -ne $Known) { $shadow = -not $isKnown }
        $errPct = 0
        if ($r.calls -gt 0) { $errPct = [math]::Round(100.0 * $r.errors / $r.calls, 2) }
        [pscustomobject][ordered]@{
            status = Get-Status $r $Now $created $Opt
            method = $r.method; host = $r.host; path = $r.path
            listener = $r.listener; pool = $r.pool
            calls = [int64]$r.calls; errors = [int64]$r.errors; error_pct = $errPct
            server_errors = [int64]$r.server_errors; denied = [int64]$r.denied; external = [int64]$r.external
            p95_ms = [int64]$r.p95_ms; waf = [string]$r.waf
            first_seen = Format-Day $r.first_seen; last_seen = Format-Day $r.last_seen
            declared = $declared; known = $isKnown; shadow = $shadow; change_note = [string]$r.change_note
            flags = @(); risk = 1
        }
    })
    Add-Risk $routes
    $basis = 'off: no gateway config and no config\known-apis.txt'
    if ($null -ne $Known) { $basis = 'not listed in config\known-apis.txt' }
    elseif ($null -ne $RuleMap) { $basis = 'reached only through the gateway''s default path rule' }
    return [pscustomobject]@{
        generated   = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        sample      = $false
        window      = $Opt.windowDays
        shadowBasis = $basis
        gateway     = $GatewayNote
        routes      = $routes
        trend       = @($Trend | ForEach-Object { [pscustomobject]@{ day = Format-Day $_.day; calls = [int64]$_.calls; errors = [int64]$_.errors } })
        clients     = @($Clients)
    }
}

function Write-Log([string]$Message) {
    $dir = Join-Path $Root 'logs'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path (Join-Path $dir 'run.log') -Value $line -Encoding UTF8
    Write-Output $line
}

# ConvertTo-Json writes < > & as \u003c etc., so log data cannot close the
# <script> block. The template escapes again when it builds the table.
function Write-Dashboard($Data, $OutPath) {
    $html = Get-Content (Join-Path $Root 'dashboard.template.html') -Raw -Encoding UTF8
    $html = $html.Replace('/*__DATA__*/', ($Data | ConvertTo-Json -Depth 6 -Compress))
    [System.IO.File]::WriteAllText($OutPath, $html, (New-Object System.Text.UTF8Encoding $false))
}

function Invoke-Setup {
    $cfg = Read-Config
    $dir = Split-Path -Parent $cfg.credentialFile
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $secure = Read-Host "App registration client secret" -AsSecureString
    ConvertFrom-SecureString $secure | Set-Content $cfg.credentialFile -NoNewline
    Write-Output "Credential stored for this Windows account at $($cfg.credentialFile)."
}

# ---------------------------------------------------------------- self-test
function Invoke-SelfTest {
    function Assert($Cond, [string]$Msg) { if (-not $Cond) { throw "self-test: $Msg" } }
    $tmp = Join-Path $env:TEMP ('apiinv-selftest-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        # 1. path normalisation and static filter: the regex the KQL uses
        $cases = [ordered]@{
            '/api/v1/customers/123?expand=1'                              = '/api/v1/customers/{id}'
            '/api/v1/orders/3f2504e0-4f89-11d3-9a0c-0305e82c3301/items/7' = '/api/v1/orders/{id}/items/{id}'
            '/a/1/2/3'                                                    = '/a/{id}/{id}/{id}'
            '/api/v2/report/2026-12-05'                                   = '/api/v2/report/{id}'
            '/users/bob@example.com/'                                     = '/users/{id}'
            '/files/9f86d081884c7d659a2feaa0c55ad015'                     = '/files/{id}'
            '/api/v1/customers'                                           = '/api/v1/customers'
            '/'                                                           = '/'
        }
        foreach ($c in $cases.GetEnumerator()) {
            $got = ConvertTo-RoutePath $c.Key
            Assert ($got -ceq $c.Value) "normalise '$($c.Key)' gave '$got', expected '$($c.Value)'"
        }
        Assert ('/static/app.min.js' -match $StaticRx) 'static file not filtered'
        Assert (-not ('/api/v1/report' -match $StaticRx)) 'API path filtered as static'
        $q = Get-Queries (Get-Options $null)
        Assert ($q.RouteQuery -notmatch '__[A-Z]+__') 'unreplaced token in RouteQuery'
        Assert ($q.RouteQuery -cmatch '\bHttpStatus\b' -and $q.RouteQuery -cnotmatch '\bhttpStatus\b') 'column names must be PascalCase'

        # 2. state across runs: baseline, then New / Changed / Unused, then retire
        function Row($Method, $Path, $Pool, $Rule, $Calls, $Ext, $Last) {
            [pscustomobject]@{ host = 'api.contoso.test'; method = $Method; path = $Path; listener = 'https-api'; rule = $Rule; pool = $Pool
                calls = $Calls; ok_calls = $Calls; errors = 0; server_errors = 0; denied = 0; external = $Ext; p95_ms = 80; waf = 'Prevention'
                first_seen = $Last.AddHours(-30).ToString('o'); last_ok = $Last.ToString('o') }
        }
        $opt = Get-Options $null
        $t0 = [datetime]::SpecifyKind([datetime]'2026-12-01T06:00:00', 'Utc')
        $t1 = $t0.AddDays(1)
        $s0 = Update-State (Read-State $null) @(
            (Row 'GET' '/api/v1/customers/{id}' 'pool-a' 'rule-api' 5000 0 $t0),
            (Row 'GET' '/legacy/soap/billing'   'pool-legacy' 'rule-legacy' 800 0 $t0),
            (Row 'GET' '/api/v2/customers/{id}' 'pool-a' 'rule-api' 9000 0 $t0)
        ) $t0 $opt
        foreach ($r in $s0.routes.Values) { Assert ((Get-Status $r $t0 (ConvertTo-Utc $s0.created) $opt) -eq 'Active') "baseline route $($r.key) should be Active" }

        # round trip through the file, twice, so the overwrite path is tested
        $statePath = Join-Path $tmp 'data\inventory.json'
        Save-State $s0 $statePath
        Save-State $s0 $statePath
        $s1 = Update-State (Read-State $statePath) @(
            (Row 'GET'  '/api/v1/customers/{id}' 'pool-b' 'rule-api' 4000 0 $t1),
            (Row 'GET'  '/api/v2/customers/{id}' 'pool-a' 'rule-api' 9000 0 $t1),
            (Row 'POST' '/internal/debug/{id}'   'pool-a' 'rule-api' 300 12 $t1),
            (Row 'GET'  '/api/v2/<img src=x onerror=alert(1)>' 'pool-a' 'rule-api' 20 0 $t1)
        ) $t1 $opt
        Assert ($s0.routes.Count -eq 3) 'Update-State modified the state passed in'
        Assert ($s1.created -eq $s0.created) 'created changed between runs'
        $st = @{}; foreach ($r in $s1.routes.Values) { $st[$r.key] = Get-Status $r $t1 (ConvertTo-Utc $s1.created) $opt }
        Assert ($st['GET api.contoso.test/api/v1/customers/{id}'] -eq 'Changed') 'pool change not detected'
        Assert ($s1.routes['GET api.contoso.test/api/v1/customers/{id}'].change_note -eq 'pool pool-a -> pool-b') 'change note wrong'
        Assert ($st['POST api.contoso.test/internal/debug/{id}'] -eq 'New') 'new route not marked New'
        Assert ($st['GET api.contoso.test/legacy/soap/billing'] -eq 'Unused') 'missing route not marked Unused'
        Assert ($st['GET api.contoso.test/api/v2/customers/{id}'] -eq 'Active') 'steady route not Active'
        Assert ((ConvertTo-Utc $s1.routes['GET api.contoso.test/api/v1/customers/{id}'].first_seen) -lt $t0) 'first_seen moved forward'

        $t2 = $t0.AddDays(100)
        $s2 = Update-State $s1 @((Row 'GET' '/api/v2/customers/{id}' 'pool-a' 'rule-api' 9000 0 $t2)) $t2 $opt
        Assert ($s2.routes.Count -eq 1 -and -not $s2.routes.ContainsKey('GET api.contoso.test/legacy/soap/billing')) "retire left $($s2.routes.Count) routes"

        # 3. gateway path rules -> declared / shadow
        $gw = @'
{"properties":{
  "urlPathMaps":[{"id":"/sub/x/urlPathMaps/map-api","name":"map-api","properties":{"pathRules":[
    {"name":"customers","properties":{"paths":["/api/*"]}}]}}],
  "requestRoutingRules":[
    {"name":"rule-api","properties":{"ruleType":"PathBasedRouting","urlPathMap":{"id":"/SUB/X/urlPathMaps/map-api"}}},
    {"name":"rule-legacy","properties":{"ruleType":"Basic"}}]}}
'@ | ConvertFrom-Json
        $map = Get-RuleMap $gw
        $data = Get-DashboardData $s1 @() @() $map $null $t1 $opt 'ok'
        $by = @{}; foreach ($r in $data.routes) { $by[$r.method + ' ' + $r.path] = $r }
        Assert ($by['GET /api/v1/customers/{id}'].declared -eq 'rule:customers') 'path rule not matched'
        Assert ($by['POST /internal/debug/{id}'].declared -eq 'default' -and $by['POST /internal/debug/{id}'].shadow) 'default-rule route not Shadow'
        Assert ($by['GET /legacy/soap/billing'].declared -eq 'basic' -and -not $by['GET /legacy/soap/billing'].shadow) 'basic-rule route misclassified'
        Assert ((Resolve-Declared ([pscustomobject]@{ rule = 'Customers'; path = '/x' }) $map) -eq 'rule:Customers') 'log naming the path rule not accepted'

        # 4. risk flags and score
        $d = $by['POST /internal/debug/{id}']
        Assert ($d.flags -contains 'shadow' -and $d.flags -contains 'external callers') "debug flags: $($d.flags -join ',')"
        Assert ($d.risk -eq 9) "debug risk $($d.risk), expected 9"
        Assert ($by['GET /api/v1/customers/{id}'].flags -contains 'old version (v2 exists)') 'old version not flagged'
        Assert ($by['GET /api/v2/customers/{id}'].risk -eq 1) 'clean route should score 1'

        # 5. a known-API list replaces the gateway view
        $kf = Join-Path $tmp 'known-apis.txt'
        Set-Content $kf "# known`nGET /api/*`n/legacy/soap/billing" -Encoding UTF8
        $known = Read-KnownApis $kf
        Assert ($known.Count -eq 2) "known list parsed $($known.Count) entries"
        $kd = Get-DashboardData $s1 @() @() $map $known $t1 $opt 'ok'
        $kb = @{}; foreach ($r in $kd.routes) { $kb[$r.method + ' ' + $r.path] = $r }
        Assert (-not $kb['GET /api/v1/customers/{id}'].shadow) 'listed route marked Shadow'
        Assert ($kb['POST /internal/debug/{id}'].shadow) 'unlisted POST not Shadow'
        Set-Content $kf '# nothing yet' -Encoding UTF8
        $empty = Read-KnownApis $kf
        Assert ($null -ne $empty -and $empty.Count -eq 0) 'a list with only comments should be empty, not missing'
        Assert ($null -eq (Read-KnownApis (Join-Path $tmp 'missing.txt'))) 'a missing list should be $null'

        # 6. dashboard HTML
        $data.trend = @([pscustomobject]@{ day = '2026-12-01'; calls = 655800; errors = 120 })
        $data.clients = @([pscustomobject]@{ clientIp = '10.4.12.8'; calls = 210440 })
        $out = if ($env:SELFTEST_OUT) { $env:SELFTEST_OUT } else { Join-Path $tmp 'index.html' }
        Write-Dashboard $data $out
        $html = Get-Content $out -Raw -Encoding UTF8
        Assert ($html -match '"path":"/api/v1/customers/\{id\}"') 'dashboard HTML is missing the route data'
        Assert ($html -notmatch '/\*__DATA__\*/') 'data placeholder was not replaced'
        Assert ($html -notmatch '<img src=x') 'log data reached the HTML unescaped'
        Assert ($html.Contains([string][char]0x2013) -and -not $html.Contains([string][char]0x00E2)) 'template not read as UTF-8 (dashes become mojibake)'
    } finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Output ("self-test ok: {0} routes, {1}, highest risk {2}" -f $data.routes.Count,
        (($data.routes | Group-Object status | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '),
        ($data.routes | Measure-Object risk -Maximum).Maximum)
}

# ---------------------------------------------------------------- main
if ($SelfTest) { Invoke-SelfTest; return }
if ($Setup)   { Invoke-Setup;   return }
if ($ShowQueries) {
    $c = $null
    if (Test-Path $ConfigPath) { $c = Get-Content $ConfigPath -Raw | ConvertFrom-Json }
    [pscustomobject]@{ segmentRx = $SegmentRx; queries = [pscustomobject](Get-Queries (Get-Options $c)) } | ConvertTo-Json -Depth 3
    return
}

$cfg = Read-Config
$opt = Get-Options $cfg
$queries = Get-Queries $opt
$now = [datetime]::UtcNow
$token = Get-Token $cfg 'https://api.loganalytics.azure.com/.default'
$rows = @(Invoke-Kql $cfg $token $queries.RouteQuery)
if ($rows.Count -ge $opt.maxRoutes) {
    Write-Log "WARNING: hit maxRoutes ($($opt.maxRoutes)). The path normalisation probably misses an ID format; look at the paths with the most variants."
}
$trend = @(Invoke-Kql $cfg $token $queries.TrendQuery)
$clients = @(Invoke-Kql $cfg $token $queries.ClientQuery)

$state = Update-State (Read-State $StatePath) $rows $now $opt

# The gateway rules are optional: if reading them fails, the inventory still runs.
$ruleMap = $null
$gwNote = 'not configured (set gatewayName, subscriptionId and resourceGroup in config.json)'
try {
    $gw = Get-GatewayConfig $cfg
    if ($gw) { $ruleMap = Get-RuleMap $gw; $gwNote = "path rules read from $($cfg.gatewayName)" }
} catch {
    $gwNote = 'could not read the gateway config: ' + $_.Exception.Message
    Write-Log "Gateway config: $gwNote"
}

$data = Get-DashboardData $state $trend $clients $ruleMap (Read-KnownApis $KnownPath) $now $opt $gwNote
$outDir = Join-Path $Root 'www'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }
$out = Join-Path $outDir 'index.html'
Write-Dashboard $data $out
Save-State $state $StatePath
$counts = ($data.routes | Group-Object status | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '
$shadowCount = @($data.routes | Where-Object { $_.shadow }).Count
Write-Log ("Wrote {0} routes to {1} ({2}; shadow {3})" -f $data.routes.Count, $out, $counts, $shadowCount)
