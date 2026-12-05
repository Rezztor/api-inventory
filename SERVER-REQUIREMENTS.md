# API Inventory: Windows Server Requirements

The dashboard job runs on the Windows Server. It is a scheduled PowerShell script that queries Azure Log Analytics and writes a static HTML file. No database, no runtime install, and no always-on service.

## 1. Server

| Item | Requirement |
|---|---|
| OS | Windows Server 2016 or later |
| CPU / RAM | 2 vCPU, 4 GB. The heavy work happens in Log Analytics, not on the server |
| Disk | 10 GB free. Output is small JSON and HTML plus a short log |
| Domain | Domain-joined, so viewers can sign in with their Windows accounts |
| Time | Domain time sync. Entra token requests fail if the clock drifts |

## 2. Software

- Windows PowerShell 5.1, which is already on the server. Do not install PowerShell 7, Node.js, Python, or the Azure CLI for the job itself.
- IIS, only if you choose IIS to host the page (see section 6). It is a built-in role: Web Server with Static Content and Windows Authentication. No extra download.
- Azure CLI is optional, and only for the admin checks in `PERMISSIONS.md`.

## 3. TLS 1.2

Server 2016 can negotiate older TLS and then fail the Entra login. Put this at the top of the script:

```powershell
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
```

## 4. Network

### Outbound (the server to Azure)

HTTPS (443) to:

| Host | Purpose |
|---|---|
| `login.microsoftonline.com` | Get the Entra token |
| `api.loganalytics.azure.com` | Run the KQL query |
| `management.azure.com` | Read the gateway configuration (only if the job does this) |

The server sits behind the corporate web proxy, which returns HTTP 407 to calls that do not authenticate. Either:

- have those three hosts exempted from proxy authentication for this server, or
- give the service account proxy credentials and have the script use them.

Test the connection while logged in as the service account, not as yourself. Do not bypass the proxy unless the server has a direct route to the internet.

### Inbound (viewers to the server)

One HTTPS port only, for the dashboard page. Allow it from the viewer subnets only. Open nothing else.

## 5. Account and secret

- A dedicated service account runs the scheduled task, with the "Log on as a batch job" right. A group Managed Service Account (gMSA) is best if Active Directory supports it. Do not use the SYSTEM account or a personal account.
- The Entra app credential (see `PERMISSIONS.md`) is stored as a certificate in the Local Machine certificate store, with the private key readable only by the service account.
- Fallback: a secret encrypted with Windows DPAPI (`ConvertFrom-SecureString`), created while logged in as the service account, so only that account on this server can decrypt it.
- Do not use Windows Credential Manager. It is per user, and a task running as another account cannot read it.
- Keep the credential out of the script, the config file, the logs, and the HTML output.

## 6. Hosting the dashboard

Two options, both already available on the server:

| Option | When to use it |
|---|---|
| IIS static site with Windows Authentication | Preferred. Restrict the folder to an Active Directory group |
| PowerShell `HttpListener` | Same pattern already used for the FortiGate geo web UI, if IIS is not wanted |

Use HTTPS with a certificate from the internal CA.

The page must be served over HTTP or HTTPS, not opened as a file, if it loads its data with `fetch()`. The simpler choice is to have the job embed the data into the HTML when it generates the file, which is what the sample does.

## 7. Chart library

The sample loads Chart.js from a CDN. Viewers may not have internet access, so keep a local copy next to the HTML file and point the page at that. Download it once, from the server or from a machine that can reach the internet:

```powershell
Invoke-WebRequest "https://cdn.jsdelivr.net/npm/chart.js@4.5.1/dist/chart.umd.min.js" -OutFile "C:\ApiInventory\www\chart.umd.min.js"
```

## 8. Folders

```
C:\ApiInventory\
    www\        the generated dashboard HTML and chart.umd.min.js
    data\       inventory.json from the last run
    logs\       one log file per run
    config\     non-secret settings only (workspace id, gateway resource id)
```

- ACL: the service account and administrators only. Viewers get read access to `www\` and nothing else.
- Do not put this under OneDrive or any synced folder. The output is derived from access logs.
- Keep 30 days of logs, then delete them.

## 9. Scheduled task

- Trigger: every 6 hours.
- Run as the service account, whether the user is logged on or not.
- Action: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\ApiInventory\Update-ApiInventory.ps1`
- Stop the task if it runs longer than 30 minutes.
- On success the script writes `www\index.html` and appends a line to
  `logs\run.log`. Check that log after the first run.

## 10. Checklist

- [ ] Server is Server 2016 or later, domain-joined, time in sync.
- [ ] Service account exists and can log on as a batch job.
- [ ] Outbound 443 to the hosts in section 4 works as that account (no HTTP 407).
- [ ] Certificate (or DPAPI secret) is stored and readable only by that account.
- [ ] Folders exist with the ACL from section 8.
- [ ] Chart.js is saved locally.
- [ ] Scheduled task runs once by hand and writes `logs\` plus the HTML.
- [ ] The page loads over HTTPS and only for the allowed group.
