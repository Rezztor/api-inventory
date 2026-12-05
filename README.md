# API Inventory

A read-only dashboard of the APIs served by an Azure Application Gateway, built from its access logs. It runs as a scheduled task on a Windows Server and produces a single HTML file.

Nothing in this repository connects to Azure. There are no credentials, tenant IDs, subscription IDs, or resource names here. Those stay on the server.

## What is here

| File | What it is |
|---|---|
| `PLAN.md` | How the dashboard is built and run |
| `PERMISSIONS.md` | The Azure roles required, and how the credential is stored |
| `SERVER-REQUIREMENTS.md` | What the Windows Server needs |
| `api-inventory-sample.html` | The dashboard with sample data, so the layout can be reviewed before any Azure access exists |

## What is deliberately not here

- Tenant ID, client ID, client secret, certificates
- Subscription IDs, resource group names, gateway names, workspace IDs
- Log data, or anything derived from it
- Server names, IP addresses, or account names

## Status

Planning stage. The sample dashboard uses invented data. Real data needs the access described in `PERMISSIONS.md`, which has not been granted yet.
