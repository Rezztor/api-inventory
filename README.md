# API Inventory

A read-only dashboard of the APIs served by an Azure Application Gateway, built from its access logs. It runs as a scheduled task on a Windows Server and produces a single HTML file.

Nothing in this repository connects to Azure. There are no credentials, tenant IDs, subscription IDs, or resource names here. Those stay on the server.

## Status

The collector and dashboard are built and the offline self-test passes.
They have not been run against Azure yet, because the access in
`PERMISSIONS.md` has not been granted and the gateway is not known.

```powershell
powershell -File Update-ApiInventory.ps1 -SelfTest   # no Azure, checks the build
powershell -File Set-ApiInventoryConfig.ps1            # find the gateway and workspace from the az login
powershell -File Set-ApiInventoryConfig.ps1 -Write     # write them into config.json
powershell -File Test-ApiInventorySetup.ps1            # read-only: is this machine ready, and can the app read the logs
powershell -File Update-ApiInventory.ps1 -Setup      # store the credential once
powershell -File Update-ApiInventory.ps1             # query Azure, write www\index.html
```

## What is here

| File | What it is |
|---|---|
| `Update-ApiInventory.ps1` | Reads the access logs and writes the dashboard |
| `Set-ApiInventoryConfig.ps1` | Uses the existing `az login` to find the gateway and workspace and fill `config.json` |
| `Test-ApiInventorySetup.ps1` | Read-only test: checks this machine, the config, the sign-in, and whether the current setup can query the logs |
| `dashboard.template.html` | The dashboard layout. The script fills in the data |
| `www\chart.umd.min.js` | Chart.js, kept in the repo so the page works with no internet |
| `config\config.example.json` | The settings file to copy and fill in on the server |
| `PLAN.md` | How it is built and run |
| `PERMISSIONS.md` | The Azure roles required, and how the credential is stored |
| `ACCESS-ACCOUNT.md` | The read-only account name, and the order to create it and its permissions |
| `SERVER-REQUIREMENTS.md` | What the Windows Server needs |
| `api-inventory-sample.html` | An earlier mockup with invented data. The real output is `www\index.html` |

## What is deliberately not here

- Tenant ID, client ID, client secret, certificates
- Subscription IDs, resource group names, gateway names, workspace IDs
- Log data, or anything derived from it
- The output of `Test-ApiInventorySetup.ps1` (saved under `reports\`, which is gitignored)
- Server names, IP addresses, or account names
