# API Inventory Dashboard — Plan

Source: Azure Application Gateway access logs. Runs on the Windows Server.
Status: plan + sample design only. No Azure changes made yet.

## 1. What we are building

A self-contained HTML dashboard (no web server, opens in a browser) showing the
API surface behind the Application Gateway: every listener / path / backend,
who calls it, how often, and how healthy it is.

KPIs: total requests, unique routes, error rate (4xx/5xx), p95 latency.
Charts: requests over time, status-code breakdown, top routes, top clients.
Table: one row per route — method, path, listener, backend pool, calls,
error %, avg latency, last seen.

## 2. Skills installed (this session)

| Skill | Source | Why |
|---|---|---|
| azure-diagnostics | microsoft/azure-skills (local copy) | diagnostic settings + KQL patterns |
| azure-kusto | microsoft/azure-skills (skills.sh) | KQL against Log Analytics |
| azure-resource-lookup | microsoft/azure-skills (skills.sh) | find the gateway + workspace via Resource Graph |
| build-dashboard | anthropics/knowledge-work-plugins (skills.sh) | single-file HTML dashboard pattern |

Note: azure-skills ships **no Application Gateway skill**. The catalog install
of azure-diagnostics was blocked by the skills scanner, so it was copied in
from the repo directly. The other three installed cleanly.

## 3. Access and permissions needed

Full detail, checklist and secret handling: see `PERMISSIONS.md`.

Least privilege. Ask the Azure admin for these, nothing more.

### A. Read the gateway and its config (inventory of listeners, rules, pools)

- Role: **Reader** on the Application Gateway resource (or its resource group).
- Gives: listeners, routing rules, backend pools, health probes, WAF policy link.
- This is the "what exists" half of the inventory. No logs required.

### B. Read the access logs (the "what is actually called" half)

App Gateway access logs only exist if a **diagnostic setting** sends them somewhere.
Check first: Azure portal → gateway → Monitoring → Diagnostic settings.
The category we need is **ApplicationGatewayAccessLog**.

Two destinations, pick whichever is already configured:

1. **Log Analytics workspace** (preferred — queryable with KQL)
   - Role: **Log Analytics Reader** on that workspace.
   - Table: `AGWAccessLogs` (resource-specific) or `AzureDiagnostics` (legacy).
2. **Storage account** (blobs of JSON)
   - Role: **Storage Blob Data Reader** on the log storage account.
   - Needs a scheduled parser job (more work — avoid if Log Analytics is an option).

### C. Turn logs on, if no diagnostic setting exists

- Role: **Monitoring Contributor** on the gateway, one time, to add the setting.
- Also needs the workspace resource id as the destination.
- Cost note: access logs are verbose. Set a retention cap (e.g. 30 days) and
  confirm the workspace ingestion budget before enabling on a busy gateway.

### D. Identity the server runs as

- Create an **App Registration** (or use a managed identity if the server is an
  Azure VM) with the roles above assigned.
- Server needs: tenant id, client id, and a certificate (preferred) or client
  secret. Store it in the Local Machine certificate store, or DPAPI-encrypted
  for the service account. Not in Windows Credential Manager — a scheduled
  task running as another account cannot read it. Never in the repo. See
  `SERVER-REQUIREMENTS.md` section 5.
- The server also needs outbound HTTPS to `login.microsoftonline.com` and
  `api.loganalytics.azure.com` — check the corporate proxy (this server uses one).

### Explicitly NOT needed

Owner, Contributor, Key Vault access, or anything that can change the gateway
config. This is a read-only inventory.

## 4. How it runs on the Windows Server

`Update-ApiInventory.ps1` does this. It uses only Windows PowerShell 5.1.

```
Task Scheduler (every 6h, service account)
        |
        v
Update-ApiInventory.ps1
        |  token from login.microsoftonline.com (credential is DPAPI encrypted)
        |  3 KQL queries, aggregated, against api.loganalytics.azure.com
        v
www\index.html   (dashboard.template.html with the data embedded)
```

Setup on the server, in order:

1. `powershell -File Set-ApiInventoryConfig.ps1` uses the account already
   signed in with `az login` to find the gateway and the workspace, and shows
   what it would write. Add `-Write` to save `config\config.json`. It fills the
   tenant and the workspace Customer ID. It cannot know the app registration,
   so `clientId` stays for you to fill in. If it lists several gateways, rerun
   with `-GatewayName`.
2. Fill in `clientId`, then `powershell -File Update-ApiInventory.ps1 -Setup`
   and enter the client secret. This writes `config\credential.txt`, encrypted
   for the account that ran it, so run it as the service account. `config\` is
   gitignored.
3. `powershell -File Test-ApiInventorySetup.ps1` and read the summary.
   changes nothing. It checks the machine, the stored secret, the sign-in, the
   roles, and runs the collector's own queries against the logs. It also lists
   the gateways, workspaces and Customer IDs it can see, which is what step 1
   needs. Fix every FAIL before going on.
4. `powershell -File Update-ApiInventory.ps1` once by hand and open `www\index.html`.
5. Add the scheduled task from `SERVER-REQUIREMENTS.md` section 9.

- Aggregation happens in KQL, not in the browser. Access logs are millions of
  rows; the dashboard only ever sees the summary.
- No IIS is required to generate the page. IIS is only needed to serve it to
  other people (see `SERVER-REQUIREMENTS.md` section 6).
- The script never changes anything in Azure. It only reads.

## 5. KQL shape (Log Analytics)

```kusto
AGWAccessLogs
| where TimeGenerated > ago(7d)
| extend route = strcat(httpMethod, " ", requestUri)   // trim query string upstream
| summarize calls = count(),
            errors = countif(httpStatus >= 400),
            p95_ms = percentile(timeTaken, 95),
            last_seen = max(TimeGenerated)
      by listenerName, route, backendPoolName
| extend error_pct = round(100.0 * errors / calls, 2)
| order by calls desc
```

Exact column names depend on resource-specific vs legacy `AzureDiagnostics`
schema — confirm against a sample row before building the job.

## 6. Build phases

1. **Collector and dashboard** — done. `Update-ApiInventory.ps1` plus
   `dashboard.template.html`. Verified with `-SelfTest` and by rendering the
   output in a browser. Not yet run against Azure.
2. **Confirm the data path** — diagnostic setting exists? which workspace?
   One sample query returning rows. Blocked on the roles in section 3.
3. **First real run** — fill in `config\config.json`, run `-Setup`, run the
   script once by hand, check `www\index.html`.
4. **Schedule** — Task Scheduler entry, 6h, log its own success/failure.
5. **Diffs over time** (later) — keep the last JSON, flag routes that are new
   or disappeared since the previous run. That is the actual inventory value.

## 7. Open questions

- Gateway name, resource group, subscription?
- Is a Log Analytics workspace already receiving its logs?
- Who can grant the roles in section 3?
- Single gateway or several (the dashboard filters already assume several)?
