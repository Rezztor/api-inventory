# Test-ApiInventorySetup.ps1
# Read-only readiness test and discovery for Update-ApiInventory.ps1.
# Changes nothing in Azure or on disk (except a report file under .\reports).
#
#   powershell -File Test-ApiInventorySetup.ps1
#   powershell -File Test-ApiInventorySetup.ps1 -SkipAzure
#   powershell -File Test-ApiInventorySetup.ps1 -SubscriptionId <id>,<id>
#
# Secrets and tokens are never printed or written to the report.
#Requires -Version 5.1

param(
    [string]$ConfigPath,
    [string[]]$SubscriptionId,
    [int]$MaxSubscriptions = 10,
    [switch]$SkipAzure
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $Root 'config\config.json' }

$Lines    = New-Object System.Collections.ArrayList
$Failures = New-Object System.Collections.ArrayList
$Counts   = @{ PASS = 0; WARN = 0; FAIL = 0; INFO = 0 }
$Colors   = @{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red'; INFO = 'Cyan' }
$GuidRx   = '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'

function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
    $Counts[$Status]++
    $line = "[{0}] {1}" -f $Status, $Name
    if ($Detail) { $line += " - $Detail" }
    if ($Status -eq 'FAIL') { [void]$Failures.Add($line) }
    Write-Host $line -ForegroundColor $Colors[$Status]
    [void]$Lines.Add($line)
}
function Add-Section([string]$Title) {
    Write-Host ''; Write-Host "== $Title ==" -ForegroundColor White
    [void]$Lines.Add(''); [void]$Lines.Add("== $Title ==")
}
function Add-Text([string]$Text) { Write-Host "    $Text"; [void]$Lines.Add("    $Text") }

function Get-ErrText($err) {
    $m = $err.Exception.Message
    if ($err.ErrorDetails -and $err.ErrorDetails.Message) { $m = $err.ErrorDetails.Message }
    $m = $m -replace '\s+', ' '
    if ($m.Length -gt 300) { $m = $m.Substring(0, 300) + '...' }
    return $m
}

function Test-Endpoint([string]$Url, [switch]$ProxyCreds) {
    $p = @{ Uri = $Url; UseBasicParsing = $true; TimeoutSec = 20; Method = 'Get' }
    if ($ProxyCreds) { $p.ProxyUseDefaultCredentials = $true }
    try {
        $r = Invoke-WebRequest @p
        return [pscustomobject]@{ Code = [int]$r.StatusCode; Date = $r.Headers['Date']; Error = $null }
    } catch {
        $resp = $_.Exception.Response
        if ($resp) {
            $d = $null
            try { $d = $resp.Headers['Date'] } catch { }
            return [pscustomobject]@{ Code = [int]$resp.StatusCode; Date = $d; Error = $null }
        }
        return [pscustomobject]@{ Code = 0; Date = $null; Error = $_.Exception.Message }
    }
}

function Invoke-La([string]$Ws, [string]$Token, [string]$Query) {
    $uri = "https://api.loganalytics.azure.com/v1/workspaces/$Ws/query"
    $resp = Invoke-RestMethod -Method Post -Uri $uri -TimeoutSec 120 `
        -Headers @{ Authorization = "Bearer $Token" } -ContentType 'application/json' `
        -Body (@{ query = $Query } | ConvertTo-Json)
    $t = $resp.tables[0]
    $cols = @($t.columns | ForEach-Object { $_.name })
    $rows = foreach ($r in $t.rows) {
        $o = [ordered]@{}
        for ($i = 0; $i -lt $cols.Count; $i++) { $o[$cols[$i]] = $r[$i] }
        [pscustomobject]$o
    }
    return @($rows)
}

function Invoke-Az([string[]]$AzArgs) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & az @AzArgs 2>&1; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
    $err = @($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $std = @($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    if ($code -ne 0) { throw (($err -join ' ') -replace '\s+', ' ') }
    return ($std -join "`n")
}
function Invoke-AzJson([string[]]$AzArgs) {
    $txt = Invoke-Az ($AzArgs + @('-o', 'json'))
    if (-not $txt.Trim()) { return @() }
    return ($txt | ConvertFrom-Json)
}

# ---------------------------------------------------------------- 1. local
Add-Section '1. This machine'
$ver = $PSVersionTable.PSVersion
if ($ver.Major -gt 5 -or ($ver.Major -eq 5 -and $ver.Minor -ge 1)) { Add-Result PASS 'PowerShell' "$ver" }
else { Add-Result FAIL 'PowerShell' "$ver - need 5.1 or later" }
try { Add-Result INFO 'Operating system' ((Get-CimInstance Win32_OperatingSystem).Caption) } catch { Add-Result INFO 'Operating system' 'unknown' }
Add-Result INFO 'Running as' ([Security.Principal.WindowsIdentity]::GetCurrent().Name + '  (the stored secret only decrypts for this account on this machine)')
if ([Net.ServicePointManager]::SecurityProtocol -band [Net.SecurityProtocolType]::Tls12) { Add-Result PASS 'TLS 1.2' 'enabled' }
else { Add-Result FAIL 'TLS 1.2' 'not available' }

foreach ($f in 'Update-ApiInventory.ps1', 'dashboard.template.html', 'www\chart.umd.min.js') {
    if (Test-Path (Join-Path $Root $f)) { Add-Result PASS "File $f" '' }
    else { Add-Result FAIL "File $f" 'missing from the project folder - pull the latest from the repo' }
}

# DPAPI roundtrip, same pattern the collector uses
$tmp = Join-Path $env:TEMP ('apiinv-' + [guid]::NewGuid().ToString('N') + '.txt')
try {
    $probe = ConvertTo-SecureString 'probe-value' -AsPlainText -Force
    ConvertFrom-SecureString $probe | Set-Content $tmp -NoNewline
    $back = ConvertTo-SecureString (Get-Content $tmp -Raw)
    if ((New-Object PSCredential '.', $back).GetNetworkCredential().Password -eq 'probe-value') { Add-Result PASS 'DPAPI encrypt/decrypt' 'works for this account' }
    else { Add-Result FAIL 'DPAPI encrypt/decrypt' 'value changed on roundtrip' }
} catch { Add-Result FAIL 'DPAPI encrypt/decrypt' (Get-ErrText $_) }
finally { Remove-Item $tmp -ErrorAction SilentlyContinue }

# ---------------------------------------------------------------- 2. network
Add-Section '2. Network (the collector needs the first two)'
try {
    $px = [Net.WebRequest]::GetSystemWebProxy().GetProxy([uri]'https://login.microsoftonline.com')
    if ($px.Host -eq 'login.microsoftonline.com') { Add-Result INFO 'Proxy' 'none, direct connection' }
    else { Add-Result INFO 'Proxy' ("{0}:{1}" -f $px.Host, $px.Port) }
} catch { Add-Result INFO 'Proxy' 'could not read system proxy' }

$clockDate = $null
$endpoints = @(
    @{ Name = 'login.microsoftonline.com'; Url = 'https://login.microsoftonline.com/common/.well-known/openid-configuration'; Need = $true },
    @{ Name = 'api.loganalytics.azure.com'; Url = 'https://api.loganalytics.azure.com/v1/workspaces/00000000-0000-0000-0000-000000000000/query'; Need = $true },
    @{ Name = 'management.azure.com (optional)'; Url = 'https://management.azure.com/'; Need = $false }
)
foreach ($e in $endpoints) {
    $r = Test-Endpoint $e.Url
    if ($r.Code -eq 407) {
        $r2 = Test-Endpoint $e.Url -ProxyCreds
        if ($r2.Code -ne 407 -and $r2.Code -ne 0) {
            Add-Result FAIL $e.Name 'proxy demands a login (HTTP 407); works with this Windows account''s credentials. The collector does not send them: add [Net.WebRequest]::DefaultWebProxy.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials near its top, or ask for a proxy exemption.'
        } else {
            Add-Result FAIL $e.Name 'proxy demands a login (HTTP 407) and the Windows account was not accepted. Ask for a proxy exemption for this host.'
        }
    }
    elseif ($r.Code -eq 0) {
        $st = 'FAIL'; if (-not $e.Need) { $st = 'WARN' }
        Add-Result $st $e.Name ("cannot connect: " + $r.Error)
    }
    else { Add-Result PASS $e.Name ("reachable (HTTP {0})" -f $r.Code) }
    if ($e.Name -like 'login*' -and $r.Date) { $clockDate = $r.Date }
}
if ($clockDate) {
    try {
        $srv = [datetime]::Parse($clockDate, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal')
        $skew = [math]::Abs(([datetime]::UtcNow - $srv).TotalSeconds)
        if ($skew -lt 120) { Add-Result PASS 'Clock' ("{0:N0}s from Microsoft's clock" -f $skew) }
        else { Add-Result FAIL 'Clock' ("{0:N0}s out - token requests fail past about 5 minutes. Fix time sync." -f $skew) }
    } catch { Add-Result INFO 'Clock' 'could not compare' }
}

# ---------------------------------------------------------------- 3. config + credential
Add-Section '3. Configuration'
$cfg = $null
if (-not (Test-Path $ConfigPath)) {
    Add-Result FAIL 'config.json' "not found at $ConfigPath - copy config\config.example.json and fill it in"
} else {
    try { $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json } catch { Add-Result FAIL 'config.json' ('not valid JSON: ' + $_.Exception.Message) }
}
$cfgOk = $false
if ($cfg) {
    $bad = 0
    foreach ($k in 'tenantId', 'clientId', 'workspaceId', 'credentialFile') {
        $v = [string]$cfg.$k
        if (-not $v) { Add-Result FAIL "config $k" 'missing'; $bad++ }
        elseif ($v -match '^<.*>$') { Add-Result FAIL "config $k" 'still the placeholder'; $bad++ }
        elseif ($k -ne 'credentialFile' -and $v -notmatch $GuidRx) { Add-Result FAIL "config $k" 'not a GUID'; $bad++ }
        else { Add-Result PASS "config $k" '' }
    }
    if ($bad -eq 0) { $cfgOk = $true }
    Add-Text 'workspaceId must be the workspace Customer ID (a GUID), not the long resource ID.'
}

$secretPlain = $null
if ($cfgOk) {
    if (-not (Test-Path $cfg.credentialFile)) {
        Add-Result FAIL 'Stored secret' ("$($cfg.credentialFile) not found - run Update-ApiInventory.ps1 -Setup as the account that runs the task")
    } else {
        try {
            $sec = ConvertTo-SecureString ((Get-Content $cfg.credentialFile -Raw).Trim())
            $secretPlain = (New-Object PSCredential '.', $sec).GetNetworkCredential().Password
            if ($secretPlain) { Add-Result PASS 'Stored secret' 'decrypts for this account' }
            else { Add-Result FAIL 'Stored secret' 'decrypted but empty - run -Setup again'; $secretPlain = $null }
        } catch { Add-Result FAIL 'Stored secret' 'cannot decrypt - it was made by another account or machine. Run -Setup as this account.' }
    }
}

# ---------------------------------------------------------------- 4. sign-in
Add-Section '4. Sign-in as the app registration'
$spToken = $null
if ($cfgOk -and $secretPlain) {
    try {
        $body = @{ grant_type = 'client_credentials'; client_id = $cfg.clientId; client_secret = $secretPlain
                   scope = 'https://api.loganalytics.azure.com/.default' }
        $resp = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$($cfg.tenantId)/oauth2/v2.0/token" `
            -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 30
        if ($resp.access_token) { $spToken = $resp.access_token; Add-Result PASS 'Token request' ("accepted, valid for {0} min" -f [int]($resp.expires_in / 60)) }
        else { Add-Result FAIL 'Token request' 'response had no access_token' }
        # Gateway path rules (shadow detection). Optional: the collector runs without them.
        $gwKeys = @('subscriptionId', 'resourceGroup', 'gatewayName' | Where-Object { $cfg.PSObject.Properties[$_] -and [string]$cfg.$_ -and [string]$cfg.$_ -notmatch '^<.*>$' })
        if ($gwKeys.Count -eq 3) {
            try {
                $body.scope = 'https://management.azure.com/.default'
                $mt = (Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$($cfg.tenantId)/oauth2/v2.0/token" -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 30).access_token
                $gwUri = "https://management.azure.com/subscriptions/$($cfg.subscriptionId)/resourceGroups/$($cfg.resourceGroup)/providers/Microsoft.Network/applicationGateways/$($cfg.gatewayName)?api-version=2023-09-01"
                $gwObj = Invoke-RestMethod -Uri $gwUri -Headers @{ Authorization = "Bearer $mt" } -TimeoutSec 60
                $nMaps = @($gwObj.properties.urlPathMaps | Where-Object { $_ }).Count
                $nRules = @($gwObj.properties.requestRoutingRules | Where-Object { $_ }).Count
                Add-Result PASS 'Gateway config (shadow detection)' ("read {0} routing rules, {1} path maps" -f $nRules, $nMaps)
                if ($nMaps -eq 0) { Add-Text 'No path maps: every route is behind a basic rule, so shadow detection needs config\known-apis.txt.' }
            } catch {
                $t = Get-ErrText $_
                if ($t -match 'AuthorizationFailed|403') { $t = 'refused - Reader is missing on the gateway' }
                Add-Result WARN 'Gateway config (shadow detection)' "$t. The collector still runs, without gateway-based shadow detection."
            }
        } else { Add-Result INFO 'Gateway config (shadow detection)' 'skipped - gatewayName, subscriptionId and resourceGroup are not all in config.json' }
    } catch {
        $t = Get-ErrText $_
        $hint = $t
        if ($t -match 'AADSTS7000215') { $hint = 'wrong client secret. Use the secret VALUE, not the secret ID. Run -Setup again.' }
        elseif ($t -match 'AADSTS7000222') { $hint = 'client secret has expired. Create a new one and run -Setup.' }
        elseif ($t -match 'AADSTS700016') { $hint = 'client ID not found in this tenant.' }
        elseif ($t -match 'AADSTS90002|AADSTS900023') { $hint = 'tenant ID not found or invalid.' }
        Add-Result FAIL 'Token request' $hint
    }
    $secretPlain = $null
} else { Add-Result INFO 'Token request' 'skipped - needs a valid config and stored secret (sections 3)' }

# ---------------------------------------------------------------- 5. collector queries present
Add-Section '5. Collector queries'
$Queries = @{}
$SegmentRx = $null
$collectorPath = Join-Path $Root 'Update-ApiInventory.ps1'
if (Test-Path $collectorPath) {
    try {
        $shown = (& powershell -NoProfile -ExecutionPolicy Bypass -File $collectorPath -ShowQueries -ConfigPath $ConfigPath | Out-String) | ConvertFrom-Json
        foreach ($p in $shown.queries.PSObject.Properties) { $Queries[$p.Name] = [string]$p.Value }
        $SegmentRx = [string]$shown.segmentRx
    } catch { Add-Result FAIL 'Queries read from the collector' (Get-ErrText $_) }
    if ($Queries.Count -eq 3) { Add-Result PASS 'Queries read from the collector' 'RouteQuery, TrendQuery, ClientQuery' }
    elseif ($Queries.Count) { Add-Result FAIL 'Queries read from the collector' ("found {0} of 3" -f $Queries.Count) }
} else { Add-Result FAIL 'Collector script' 'missing' }

# ---------------------------------------------------------------- 6. azure discovery
$destWorkspaces = @{}   # customerId -> name
$userToken = $null
Add-Section '6. Azure discovery (az login, read-only)'
$azOk = $false
if ($SkipAzure) { Add-Result INFO 'Azure CLI' 'skipped (-SkipAzure)' }
elseif (-not (Get-Command az -ErrorAction SilentlyContinue)) { Add-Result INFO 'Azure CLI' 'not installed on this machine - install it, or run this section from a machine that has it' }
else {
    try {
        $acct = Invoke-AzJson @('account', 'show')
        $azOk = $true
        Add-Result PASS 'az login' ("signed in as {0}" -f $acct.user.name)
        Add-Result INFO 'Tenant ID' $acct.tenantId
    } catch { Add-Result INFO 'az login' 'not signed in - run: az login' }
}

if ($azOk) {
    $subs = @()
    try {
        $all = @(Invoke-AzJson @('account', 'list', '--query', '[].{name:name,id:id,state:state}') | Where-Object { $_.state -eq 'Enabled' })
        if ($SubscriptionId) { $subs = @($all | Where-Object { $SubscriptionId -contains $_.id }) } else { $subs = $all }
        Add-Result INFO 'Subscriptions' ("{0} enabled" -f $all.Count)
        if ($subs.Count -gt $MaxSubscriptions) {
            Add-Text ("Scanning the first $MaxSubscriptions only. Use -SubscriptionId <id> to pick one.")
            $subs = @($subs | Select-Object -First $MaxSubscriptions)
        }
    } catch { Add-Result WARN 'Subscriptions' (Get-ErrText $_) }

    $wsByResId = @{}
    $gateways = New-Object System.Collections.ArrayList
    foreach ($s in $subs) {
        try {
            foreach ($w in @(Invoke-AzJson @('monitor', 'log-analytics', 'workspace', 'list', '--subscription', $s.id, '--query', '[].{name:name,rg:resourceGroup,id:id,customerId:customerId}'))) {
                $wsByResId[$w.id.ToLower()] = $w
            }
        } catch { Add-Text ("workspaces in {0}: {1}" -f $s.name, (Get-ErrText $_)) }
        try {
            foreach ($g in @(Invoke-AzJson @('network', 'application-gateway', 'list', '--subscription', $s.id, '--query', '[].{name:name,rg:resourceGroup,id:id,tier:sku.tier,state:operationalState}'))) {
                $g | Add-Member -NotePropertyName sub -NotePropertyValue $s.id -Force
                $g | Add-Member -NotePropertyName subName -NotePropertyValue $s.name -Force
                [void]$gateways.Add($g)
            }
        } catch { Add-Text ("gateways in {0}: {1}" -f $s.name, (Get-ErrText $_)) }
    }
    if ($gateways.Count -eq 0) { Add-Result WARN 'Application Gateways' 'none found in the scanned subscriptions' }

    foreach ($g in $gateways) {
        Add-Result INFO ("Gateway {0}" -f $g.name) ("subscription '{0}', resource group {1}, {2}, state {3}" -f $g.subName, $g.rg, $g.tier, $g.state)
        try {
            $ds = Invoke-AzJson @('monitor', 'diagnostic-settings', 'list', '--resource', $g.id)
            $items = @($ds); if ($ds.value) { $items = @($ds.value) }
            $found = $false
            foreach ($d in $items) {
                $enabled = @($d.logs | Where-Object { $_.enabled })
                $hasAccess = [bool]@($enabled | Where-Object { $_.category -eq 'ApplicationGatewayAccessLog' -or $_.categoryGroup -eq 'allLogs' }).Count
                if (-not $hasAccess) { continue }
                $found = $true
                $dest = @()
                $custId = $null
                if ($d.workspaceId) {
                    $w = $wsByResId[([string]$d.workspaceId).ToLower()]
                    if ($w) { $custId = $w.customerId; $destWorkspaces[$custId] = $w.name; $dest += "workspace '$($w.name)' (Customer ID $custId)" }
                    else { $dest += "workspace $($d.workspaceId) (not visible to you)" }
                    $tbl = 'AzureDiagnostics (legacy table)'
                    if ($d.logAnalyticsDestinationType -eq 'Dedicated') { $tbl = 'AGWAccessLogs (resource-specific table)' }
                    $dest += "table: $tbl"
                }
                if ($d.storageAccountId) { $dest += 'storage account (blobs, not queryable by this collector)' }
                if ($d.eventHubName -or $d.eventHubAuthorizationRuleId) { $dest += 'event hub' }
                Add-Result PASS ("Access log setting '{0}'" -f $d.name) ($dest -join '; ')
            }
            if (-not $found) { Add-Result FAIL ("Access logging on {0}" -f $g.name) 'no diagnostic setting sends ApplicationGatewayAccessLog anywhere. Someone with Monitoring Contributor must add one.' }
        } catch { Add-Result WARN ("Diagnostic settings on {0}" -f $g.name) (Get-ErrText $_) }
    }

    if ($wsByResId.Count -gt 0) {
        Add-Text 'Log Analytics workspaces you can see (use the Customer ID as workspaceId):'
        foreach ($w in $wsByResId.Values) { Add-Text ("  {0}   Customer ID {1}   rg {2}" -f $w.name, $w.customerId, $w.rg) }
    }
    if ($cfgOk -and $destWorkspaces.Count -gt 0) {
        if ($destWorkspaces.ContainsKey([string]$cfg.workspaceId)) { Add-Result PASS 'config workspaceId' ("matches the log destination '{0}'" -f $destWorkspaces[[string]$cfg.workspaceId]) }
        else { Add-Result FAIL 'config workspaceId' 'is not a workspace any gateway sends access logs to - check the Customer ID' }
    }

    if ($cfgOk) {
        try {
            $ra = @(Invoke-AzJson @('role', 'assignment', 'list', '--assignee', $cfg.clientId, '--all', '--query', '[].{role:roleDefinitionName,scope:scope}'))
            if ($ra.Count -eq 0) { Add-Result FAIL 'Roles of the app registration' 'none assigned - it can sign in but read nothing' }
            else {
                $allowed = 'Reader', 'Log Analytics Reader', 'Storage Blob Data Reader'
                $extra = @($ra | Where-Object { $allowed -notcontains $_.role })
                foreach ($x in $ra) { Add-Text ("  {0}  on  {1}" -f $x.role, $x.scope) }
                if ($extra.Count -gt 0) { Add-Result FAIL 'Roles of the app registration' ("more than read-only: " + (($extra | ForEach-Object { $_.role }) -join ', ') + ' - remove them') }
                else {
                    $has = @{ Reader = $false; LA = $false }
                    foreach ($x in $ra) { if ($x.role -eq 'Reader') { $has.Reader = $true }; if ($x.role -eq 'Log Analytics Reader') { $has.LA = $true } }
                    if ($has.Reader -and $has.LA) { Add-Result PASS 'Roles of the app registration' 'Reader and Log Analytics Reader, nothing extra' }
                    else { Add-Result FAIL 'Roles of the app registration' 'needs both Reader (gateway) and Log Analytics Reader (workspace)' }
                }
            }
        } catch { Add-Result WARN 'Roles of the app registration' ('could not list: ' + (Get-ErrText $_)) }
    }

    if (-not $spToken) {
        try {
            $userToken = (Invoke-Az @('account', 'get-access-token', '--resource', 'https://api.loganalytics.io', '--query', 'accessToken', '-o', 'tsv')).Trim()
        } catch { $userToken = $null }
    }
}

# ---------------------------------------------------------------- 7. log analytics
function Test-LogAnalytics([string]$Ws, [string]$Token, [string]$Label) {
    Add-Section "7. Log Analytics: $Label"
    $table = $null
    $first = 'AGWAccessLogs | where TimeGenerated > ago(7d) | summarize rows=count(), first=min(TimeGenerated), last=max(TimeGenerated)'
    try {
        $r = @(Invoke-La $Ws $Token $first)
        $n = [int64]$r[0].rows
        $table = 'AGWAccessLogs'
        if ($n -gt 0) { Add-Result PASS 'AGWAccessLogs' ("{0:N0} rows, {1} to {2}" -f $n, $r[0].first, $r[0].last) }
        else { Add-Result WARN 'AGWAccessLogs' 'table exists but has no rows in 7 days (idle gateway, or logging just enabled)' }
    } catch {
        $t = Get-ErrText $_
        if ($t -match 'Failed to resolve|SEM0100|could not be resolved|resolve table') {
            try {
                $r2 = @(Invoke-La $Ws $Token 'AzureDiagnostics | where Category == "ApplicationGatewayAccessLog" | where TimeGenerated > ago(7d) | summarize rows=count()')
                if ([int64]$r2[0].rows -gt 0) { Add-Result WARN 'AGWAccessLogs' ("table not found, but {0:N0} access-log rows are in the legacy AzureDiagnostics table. The collector queries AGWAccessLogs, so either switch the diagnostic setting to resource-specific, or the KQL must be rewritten." -f [int64]$r2[0].rows) }
                else { Add-Result FAIL 'Access log data' 'no access-log rows in AGWAccessLogs or AzureDiagnostics - logging is off, or this is the wrong workspace' }
            } catch { Add-Result FAIL 'Access log data' (Get-ErrText $_) }
        }
        elseif ($t -match 'InsufficientAccess|Forbidden|403|not authorized|AuthorizationFailed') { Add-Result FAIL 'Query access' 'refused - Log Analytics Reader is missing on this workspace' }
        elseif ($t -match 'WorkspaceNotFound|PathNotFound|404|not found') { Add-Result FAIL 'Query access' 'workspace not found - workspaceId must be the Customer ID GUID' }
        else { Add-Result FAIL 'Query access' $t }
        return
    }
    if (-not $table) { return }

    $schema = @()
    try {
        $schema = @(Invoke-La $Ws $Token 'AGWAccessLogs | getschema | project ColumnName' | ForEach-Object { $_.ColumnName })
        Add-Result INFO 'AGWAccessLogs columns' (($schema | Sort-Object) -join ', ')
    } catch { Add-Result WARN 'Schema' (Get-ErrText $_) }

    if ($schema.Count -gt 0 -and $Queries.Count -gt 0) {
        $allq = ($Queries.Values -join "`n")
        $mismatch = @()
        foreach ($c in $schema) {
            if ($allq -match ("(?i)\b" + [regex]::Escape($c) + "\b") -and $allq -cnotmatch ("\b" + [regex]::Escape($c) + "\b")) { $mismatch += $c }
        }
        if ($mismatch.Count -gt 0) { Add-Result FAIL 'Column names in the collector' ("KQL is case-sensitive. The collector spells these differently from the table: " + ($mismatch -join ', ')) }
        else { Add-Result PASS 'Column names in the collector' 'spelling matches the table' }
    }

    try {
        $p = @(Invoke-La $Ws $Token ('print a = replace_regex(replace_regex("/api/v1/customers/123/7/", @"{0}", "/{{id}}/"), @"{0}", "/{{id}}/")' -f $SegmentRx))
        if ($p[0].a -eq '/api/v1/customers/{id}/{id}/') { Add-Result PASS 'Path normalisation in Kusto' 'IDs collapse to {id}' }
        else { Add-Result FAIL 'Path normalisation in Kusto' ("returned '{0}' - routes would not collapse" -f $p[0].a) }
    } catch { Add-Result FAIL 'Path normalisation in Kusto' (Get-ErrText $_) }

    foreach ($n in 'RouteQuery', 'TrendQuery', 'ClientQuery') {
        if (-not $Queries.ContainsKey($n)) { continue }
        try {
            $rows = @(Invoke-La $Ws $Token ($Queries[$n] + "`n| take 3"))
            if ($rows.Count -gt 0) { Add-Result PASS "Collector $n" ("runs, {0} sample rows" -f $rows.Count) }
            else { Add-Result WARN "Collector $n" 'runs but returns no rows' }
        } catch { Add-Result FAIL "Collector $n" (Get-ErrText $_) }
    }
}

if ($spToken -and $cfgOk) { Test-LogAnalytics ([string]$cfg.workspaceId) $spToken 'as the app registration (the real test)' }
elseif ($userToken -and $destWorkspaces.Count -gt 0) {
    Add-Section '7. Log Analytics'
    Add-Result INFO 'Note' 'the app registration is not usable yet, so the queries below run as YOU. They prove the table, columns and KQL are right. They do not prove the app registration has access.'
    foreach ($id in @($destWorkspaces.Keys | Select-Object -First 3)) { Test-LogAnalytics $id $userToken ("as you, workspace '{0}'" -f $destWorkspaces[$id]) }
}
else {
    Add-Section '7. Log Analytics'
    Add-Result INFO 'Queries' 'skipped - no working app registration and no az login with a discovered workspace'
}

# ---------------------------------------------------------------- summary
Add-Section 'Summary'
Add-Text ("PASS {0}   WARN {1}   FAIL {2}" -f $Counts.PASS, $Counts.WARN, $Counts.FAIL)
$exit = 0
if ($Counts.FAIL -eq 0) { Write-Host 'READY: nothing blocks a real run.' -ForegroundColor Green; [void]$Lines.Add('READY: nothing blocks a real run.') }
else {
    $exit = 1
    Write-Host 'NOT READY. Fix these first:' -ForegroundColor Red; [void]$Lines.Add('NOT READY. Fix these first:')
    foreach ($f in $Failures) { Add-Text $f }
}

$repDir = Join-Path $Root 'reports'
if (-not (Test-Path $repDir)) { New-Item -ItemType Directory -Path $repDir | Out-Null }
$rep = Join-Path $repDir ("setup-test-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
[IO.File]::WriteAllLines($rep, [string[]]$Lines.ToArray(), (New-Object Text.UTF8Encoding $false))
Write-Host ''
Write-Host "Report saved: $rep  (contains IDs, keep it out of git)" -ForegroundColor Gray
exit $exit
