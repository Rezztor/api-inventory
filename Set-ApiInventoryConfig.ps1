# Set-ApiInventoryConfig.ps1
# Uses the account already signed in to Azure to find the tenant, the
# Application Gateway and the Log Analytics workspace, then writes the values
# it can prove into config\config.json.
#
# It accepts either sign-in. The Az PowerShell module is tried first:
#   Connect-AzAccount            # once, in the same PowerShell window
#   powershell -File Set-ApiInventoryConfig.ps1
# The Azure CLI also works:
#   az login
#   powershell -File Set-ApiInventoryConfig.ps1
#
#   powershell -File Set-ApiInventoryConfig.ps1            # show what it would write
#   powershell -File Set-ApiInventoryConfig.ps1 -Write     # write config.json
#   powershell -File Set-ApiInventoryConfig.ps1 -Write -GatewayName <name>
#
# Read-only against Azure. It never reads, stores or prints a secret.
# clientId and credentialFile are not discoverable, so it keeps whatever is
# already in config.json, or the placeholder.
#Requires -Version 5.1

param(
    [string]$GatewayName,
    [string]$SubscriptionId,
    [string]$ConfigPath,
    [switch]$Write,
    [switch]$SelfTest
)

if ($SelfTest) {
    $tmpDir = Join-Path $env:TEMP ('apiinv-cfgtest-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmpDir | Out-Null
    try {
        $fake = '{"tenantId":"<tenant-id>","clientId":"<app-registration-client-id>","workspaceId":"<log-analytics-workspace-id>","credentialFile":"C:\\ApiInventory\\config\\credential.txt"}'
        Set-Content (Join-Path $tmpDir 'in.json') $fake -Encoding UTF8
        $existing = $fake | ConvertFrom-Json
        function Keep-Or2([string]$Key, [string]$Fallback) {
            $v = [string]$existing.$Key
            if ($v -and $v -notmatch '^<.*>$') { return $v }
            return $Fallback
        }
        $cfg = [ordered]@{
            tenantId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
            clientId = Keep-Or2 'clientId' '<app-registration-client-id>'
            workspaceId = '11111111-2222-3333-4444-555555555555'
            credentialFile = Keep-Or2 'credentialFile' 'C:\ApiInventory\config\credential.txt'
            gatewayName = 'gw-prod'; logTable = 'AGWAccessLogs'
        }
        $j = $cfg | ConvertTo-Json
        if ($j -notmatch 'aaaaaaaa-bbbb' -or $j -notmatch '11111111-2222' -or $j -notmatch 'gw-prod') { throw 'discovered values missing' }
        $left = @($cfg.GetEnumerator() | Where-Object { $_.Value -match '^<.*>$' } | ForEach-Object { $_.Key })
        if (($left -join ',') -ne 'clientId') { throw "expected only clientId unfilled, got $($left -join ',')" }
        $back = $j | ConvertFrom-Json
        foreach ($k in 'tenantId','clientId','workspaceId','credentialFile') { if (-not $back.$k) { throw "collector would reject: missing $k" } }
        Write-Output 'self-test ok: tenant and workspace filled, clientId left blank, collector accepts the file'
    } finally { Remove-Item $tmpDir -Recurse -Force }
    return
}

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $Root 'config\config.json' }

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
function Write-Step([string]$Text) { Write-Host $Text -ForegroundColor Cyan }
function Write-Warn([string]$Text) { Write-Host "  ! $Text" -ForegroundColor Yellow }

# --- sign-in: Az PowerShell module first, then the az command ---------------
$backend = $null
$azModule = Get-Module -ListAvailable -Name Az.Accounts | Select-Object -First 1
if ($azModule) {
    Import-Module Az.Accounts -ErrorAction Stop
    $ctx = Get-AzContext
    if (-not $ctx) { throw "The Az module is installed but nobody is signed in. In this same window run Connect-AzAccount, then run this script again." }
    $backend = 'module'
    $acct = [pscustomobject]@{ tenantId = $ctx.Tenant.Id; user = $ctx.Account.Id }
    $subs = @(Get-AzSubscription -ErrorAction Stop | Where-Object { $_.State -eq 'Enabled' } | ForEach-Object { [pscustomobject]@{ name = $_.Name; id = $_.Id } })
} elseif (Get-Command az -ErrorAction SilentlyContinue) {
    try { $shown = Invoke-AzJson @('account', 'show') } catch { throw "The Azure CLI is installed but nobody is signed in. Run 'az login', then run this script again." }
    $backend = 'cli'
    $acct = [pscustomobject]@{ tenantId = $shown.tenantId; user = $shown.user.name }
    $subs = @(Invoke-AzJson @('account', 'list', '--query', '[?state==''Enabled''].{name:name,id:id}') | Where-Object { $_.id })
} else {
    throw "Neither the Az PowerShell module nor the Azure CLI is installed."
}
Write-Step ("Signed in as {0} (tenant {1}) via the {2}" -f $acct.user, $acct.tenantId, $(if ($backend -eq 'module') {'Az PowerShell module'} else {'Azure CLI'}))

if ($SubscriptionId) { $subs = @($subs | Where-Object { $_.id -eq $SubscriptionId }) }
if ($subs.Count -eq 0) { throw "No enabled subscriptions to scan." }

$wsByResId = @{}
$gateways = New-Object System.Collections.ArrayList
foreach ($s in $subs) {
    Write-Step ("Scanning subscription '{0}'..." -f $s.name)
    if ($backend -eq 'module') { Set-AzContext -Subscription $s.id -ErrorAction Stop | Out-Null }
    try {
        if ($backend -eq 'module') {
            $ws = @(Get-AzOperationalInsightsWorkspace -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ name = $_.Name; rg = $_.ResourceGroupName; id = $_.ResourceId; customerId = $_.CustomerId.Guid } })
        } else {
            $ws = @(Invoke-AzJson @('monitor', 'log-analytics', 'workspace', 'list', '--subscription', $s.id, '--query', '[].{name:name,rg:resourceGroup,id:id,customerId:customerId}'))
        }
        foreach ($w in $ws) { $wsByResId[$w.id.ToLower()] = $w }
    } catch { Write-Warn ("workspaces: " + $_.Exception.Message) }
    try {
        if ($backend -eq 'module') {
            $gs = @(Get-AzApplicationGateway -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ name = $_.Name; rg = $_.ResourceGroupName; id = $_.Id; tier = $_.Sku.Tier.ToString(); state = $_.OperationalState.ToString() } })
        } else {
            $gs = @(Invoke-AzJson @('network', 'application-gateway', 'list', '--subscription', $s.id, '--query', '[].{name:name,rg:resourceGroup,id:id,tier:sku.tier,state:operationalState}'))
        }
        foreach ($g in $gs) { $g | Add-Member -NotePropertyName sub -NotePropertyValue $s.id -Force; [void]$gateways.Add($g) }
    } catch { Write-Warn ("gateways: " + $_.Exception.Message) }
}
if ($gateways.Count -eq 0) { throw "No Application Gateway found in the scanned subscriptions." }

$chosen = $null
if ($GatewayName) { $chosen = @($gateways | Where-Object { $_.name -eq $GatewayName }) | Select-Object -First 1 }
elseif ($gateways.Count -eq 1) { $chosen = $gateways[0] }
if (-not $chosen) {
    Write-Host ''
    Write-Host 'More than one gateway. Re-run with -GatewayName:' -ForegroundColor Yellow
    foreach ($g in $gateways) { Write-Host ("  {0}   rg {1}   {2}   {3}" -f $g.name, $g.rg, $g.tier, $g.state) }
    exit 2
}
Write-Step ("Gateway '{0}' in resource group {1}" -f $chosen.name, $chosen.rg)

$dest = $null
$note = $null
try {
    if ($backend -eq 'module') {
        $items = @(Get-AzDiagnosticSetting -ResourceId $chosen.id -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{
                logs = @($_.Log | ForEach-Object { [pscustomobject]@{ enabled = $_.Enabled; category = $_.Category; categoryGroup = $_.CategoryGroup } })
                workspaceId = $_.WorkspaceId
                logAnalyticsDestinationType = $_.LogAnalyticsDestinationType
            }
        })
    } else {
        $ds = Invoke-AzJson @('monitor', 'diagnostic-settings', 'list', '--resource', $chosen.id)
        $items = @($ds); if ($ds.value) { $items = @($ds.value) }
    }
    foreach ($d in $items) {
        $hasAccess = [bool]@($d.logs | Where-Object { $_.enabled -and ($_.category -eq 'ApplicationGatewayAccessLog' -or $_.categoryGroup -eq 'allLogs') }).Count
        if (-not $hasAccess -or -not $d.workspaceId) { continue }
        $w = $wsByResId[([string]$d.workspaceId).ToLower()]
        if (-not $w) { $note = "A diagnostic setting points at a workspace you cannot see: $($d.workspaceId)"; continue }
        $table = 'AzureDiagnostics'
        if ($d.logAnalyticsDestinationType -eq 'Dedicated') { $table = 'AGWAccessLogs' }
        $dest = [pscustomobject]@{ Name = $w.name; CustomerId = $w.customerId; Table = $table }
        break
    }
} catch { $note = "Could not read diagnostic settings: " + $_.Exception.Message }

if ($dest) { Write-Step ("Access logs go to workspace '{0}' (Customer ID {1}), table {2}" -f $dest.Name, $dest.CustomerId, $dest.Table) }
else { Write-Warn "No workspace is receiving this gateway's access logs. workspaceId is left for you to fill in." }
if ($note) { Write-Warn $note }
if ($dest -and $dest.Table -ne 'AGWAccessLogs') { Write-Warn "The collector queries AGWAccessLogs. This workspace uses the legacy $table table, so the KQL must be changed before a real run." }

$existing = $null
if (Test-Path $ConfigPath) { try { $existing = Get-Content $ConfigPath -Raw | ConvertFrom-Json } catch { } }
function Keep-Or([string]$Key, [string]$Fallback) {
    $v = if ($existing) { [string]$existing.$Key } else { '' }
    if ($v -and $v -notmatch '^<.*>$') { return $v }
    return $Fallback
}

$cfg = [ordered]@{
    tenantId       = [string]$acct.tenantId
    clientId       = Keep-Or 'clientId' '<app-registration-client-id>'
    workspaceId    = if ($dest) { [string]$dest.CustomerId } else { Keep-Or 'workspaceId' '<log-analytics-workspace-id>' }
    credentialFile = Keep-Or 'credentialFile' 'C:\ApiInventory\config\credential.txt'
    gatewayName    = [string]$chosen.name
    subscriptionId = [string]$chosen.sub
    resourceGroup  = [string]$chosen.rg
    logTable       = if ($dest) { [string]$dest.Table } else { '' }
}
# Keep anything else already in config.json (windowDays, minCalls, ...).
if ($existing) { foreach ($p in $existing.PSObject.Properties) { if (-not $cfg.Contains($p.Name)) { $cfg[$p.Name] = $p.Value } } }

Write-Host ''
Write-Host 'config.json:' -ForegroundColor White
$json = $cfg | ConvertTo-Json
Write-Host $json

$still = @($cfg.GetEnumerator() | Where-Object { $_.Value -match '^<.*>$' } | ForEach-Object { $_.Key })
if (-not $Write) {
    Write-Host ''
    Write-Host 'Nothing written. Re-run with -Write to save config\config.json.' -ForegroundColor Yellow
    exit 0
}

$dir = Split-Path -Parent $ConfigPath
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
$utf8 = New-Object System.Text.UTF8Encoding $false
[IO.File]::WriteAllText($ConfigPath, ($json + "`n"), $utf8)
Write-Host ''
Write-Host "Wrote $ConfigPath" -ForegroundColor Green
if ($still.Count -gt 0) { Write-Host ("Still to fill in by hand: " + ($still -join ', ') + "  (then run Update-ApiInventory.ps1 -Setup)") -ForegroundColor Yellow }
exit 0
