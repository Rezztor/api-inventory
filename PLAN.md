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
        |  gateway path rules from management.azure.com (optional, for Shadow)
        v
data\inventory.json   (route history: New / Changed / Unused)
www\index.html        (dashboard.template.html with the data embedded)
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

## 5. How discovery works

Modelled on how API discovery products do it (Cloudflare API Shield, Wallarm,
F5): collect traffic, keep only real API calls, collapse IDs, drop noise,
compare with what is declared, track changes over time. Request and response
bodies are not in the access log, so schema learning, sensitive-data and
auth-type detection are out of scope. Those need APIM + Defender for APIs.

1. **Normalise.** The query string is dropped, and path segments that are IDs
   (numbers, GUIDs, dates, long hex, long tokens, e-mail addresses) become
   `{id}`. A route is `METHOD host/path`, for example
   `GET api.contoso.com/api/v1/orders/{id}`.
2. **Filter noise.** `OPTIONS`/`HEAD` and static files are dropped. A route
   must have at least `minCalls` 2xx/304 answers on at least `minDays`
   separate days in the last `windowDays` days. Scanners (all 404) and
   one-day spikes never become routes. Error counts still include everything.
3. **Keep history.** `data\inventory.json` holds every route seen.
   - **New**: first seen in the last `newDays` days. The first run is the baseline, so nothing in it is New.
   - **Changed**: its listener, rule or backend pool changed in the last `newDays` days.
   - **Unused**: no qualifying traffic in this window. Dropped after `retireDays` unseen.
4. **Shadow.** If `config\known-apis.txt` exists, any route not listed there is
   Shadow. Otherwise the job reads the gateway (Reader, `management.azure.com`).
   Any route that reaches a backend only through a path map's *default* rule,
   rather than an explicit path rule, is Shadow. Routes behind a basic rule are
   not flagged, because a basic rule sends every path on.
5. **Risk 1–10.** The highest flag weight plus one per extra flag:
   - shadow 8
   - old version still called while a higher `/vN` exists 7
   - WAF in detection mode 5
   - 5xx ≥ 5% 5
   - 401/403 ≥ 20% 4
   - external (non-private IPv4) callers 3

All aggregation runs in KQL, so the server only ever sees one row per route.
`Update-ApiInventory.ps1 -ShowQueries` prints the exact KQL. The defaults
(`windowDays` 7, `minCalls` 10, `minDays` 2, `newDays` 7, `retireDays` 90,
`maxRoutes` 5000) can be overridden in `config.json`. If a run hits
`maxRoutes`, `logs\run.log` says so: an ID format is probably not being
collapsed.

## 6. Build phases

1. **Collector and dashboard** — done. Verified with `-SelfTest`, an offline
   Kusto parse of the queries against the `AGWAccessLogs` schema, and a
   browser render. Not yet run against Azure.
2. **Confirm the data path** — diagnostic setting exists? which workspace?
   One sample query returning rows. Blocked on the roles in section 3.
3. **First real run** — fill in `config\config.json`, run `-Setup`, run the
   script once by hand, check `www\index.html`.
4. **Schedule** — Task Scheduler entry, 6h, log its own success/failure.
5. **Inventory over time** — done: New / Changed / Unused / Shadow and risk,
   kept in `data\inventory.json`.

## 7. Open questions

- Gateway name, resource group, subscription?
- Is a Log Analytics workspace already receiving its logs?
- Who can grant the roles in section 3?
- Single gateway or several (the dashboard filters already assume several)?
