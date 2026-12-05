# API Inventory: Permissions and Access Requirements

Scope: read-only access to the Azure Application Gateway configuration and its access logs, so the API Inventory dashboard can run on the Windows Server (see `PLAN.md`).

Replace every `<placeholder>` with a real value before use.

## 1. Summary

The dashboard only reads. It never changes the gateway, the network, or the logs.

| Need | Azure role | Scope | Required |
|---|---|---|---|
| Read gateway config (listeners, rules, backend pools) | Reader | the Application Gateway | Yes |
| Query access logs with KQL | Log Analytics Reader | the Log Analytics workspace | Yes, if logs go to Log Analytics |
| Read blob access logs | Storage Blob Data Reader | the storage account (or log container) | Only if logs go to a storage account |
| Turn on diagnostic logging | Monitoring Contributor | the Application Gateway | One-time, only if logging is off |

Do not grant Owner, Contributor, User Access Administrator, Key Vault roles, or Network Contributor. None is needed.

## 2. Who needs what

| Person or identity | Access | Why |
|---|---|---|
| Azure admin | Assigns roles, creates the app registration, enables diagnostics if needed | Only an admin can assign roles |
| Dashboard service identity | Reader + Log Analytics Reader | Runs the scheduled job |
| Dashboard viewers | None in Azure | They open the generated HTML, which holds data, not credentials |
| Developer | Reader on a non-production gateway, if one exists | Test without touching production |

## 3. Identity

The Windows Server is not an Azure VM, so use an **app registration**. A managed identity is only available on Azure VMs or Arc-enabled servers.

1. In Microsoft Entra ID, create an app registration named `api-inventory-reader`.
2. Create a credential:
   - Preferred: a certificate, stored in the Windows certificate store.
   - Acceptable: a client secret that expires in 6 months or less.
3. Assign the roles from section 1 to this app registration, at the scopes listed.
4. Record the tenant ID, client ID, and the secret or certificate thumbprint. Keep them outside the project folder.

## 4. Roles in detail

### 4.1 Reader on the Application Gateway
- Lets the identity read listeners, routing rules, backend pools, probes, and TLS settings.
- Scope: the gateway resource only. Widen to the resource group only if there are several gateways.
- Cannot change anything.

### 4.2 Log Analytics Reader on the workspace
- Lets the identity run KQL against the access log table: `AGWAccessLogs` (resource-specific mode) or `AzureDiagnostics` (shared mode).
- Scope: the workspace that receives the gateway's diagnostic logs.
- Cannot delete data, change retention, or change workspace settings.

### 4.3 Storage Blob Data Reader (only if logs go to storage)
- Lets the identity read the JSON log blobs.
- Scope: the storage account, or narrower, the container holding the gateway logs.
- Use this RBAC role, not account keys. Keys give full access.

### 4.4 Monitoring Contributor (one-time, only if needed)
- Lets the person creating the diagnostic setting send the `ApplicationGatewayAccessLog` category to the workspace or storage.
- Scope: the gateway.
- The same person also needs rights on the destination (for a workspace, permission to write to it, such as Log Analytics Contributor). Check this with the admin.
- Give it to the admin or setup person, not the dashboard identity. Remove it once the setting exists.

## 5. Diagnostic logging prerequisites

The access log is empty until a diagnostic setting exists.

1. Check for an existing setting (Portal: Gateway, Monitoring, Diagnostic settings), or:
   ```
   az monitor diagnostic-settings list --resource /subscriptions/<subscription-id>/resourceGroups/<resource-group>/providers/Microsoft.Network/applicationGateways/<gateway-name> -o table
   ```
2. If none exists, create one that sends `ApplicationGatewayAccessLog` to the workspace. Prefer the resource-specific destination table.
3. Wait up to 15 minutes for the first rows.
4. Confirm rows arrive (needs the `log-analytics` CLI extension):
   ```
   az monitor log-analytics query -w <workspace-customer-id> --analytics-query "AGWAccessLogs | take 5" -o table
   ```
   If the table is `AzureDiagnostics`, use `AzureDiagnostics | where Category == "ApplicationGatewayAccessLog" | take 5`.

### Retention and cost
- Workspace retention limits how far back the dashboard can report. Check it.
- Access logs are verbose. Check daily ingestion before enabling on a busy gateway, and ask the admin about a daily cap.
- The dashboard job aggregates in KQL. It must not pull raw rows to the server.

## 6. Network access from the Windows Server

Outbound HTTPS only. Allow these on the corporate proxy:

| Endpoint | Purpose |
|---|---|
| `login.microsoftonline.com` | Entra ID token requests |
| `management.azure.com` | Gateway configuration (ARM) |
| `api.loganalytics.azure.com` | KQL queries (some tenants still use `api.loganalytics.io`; confirm before requesting the allowlist entry) |
| `<storage-account>.blob.core.windows.net` | Only if reading blob logs |

- The server's proxy returns 407 to unauthenticated calls. The job must use the proxy with credentials, or the hosts above must be exempted. Test as the exact account the scheduled task runs under.
- Open no inbound ports.

## 7. Secret handling

- Keep the secret or certificate outside the OneDrive project folder. That folder syncs to the cloud.
- On the server, prefer a certificate in the machine store with access limited to the task's account. Otherwise encrypt the secret with Windows DPAPI (`ConvertFrom-SecureString`), which only the same user on the same machine can read.
- Never put it in `config.json`, `PLAN.md`, logs, or the HTML output.
- Record the expiry date and rotate before it passes.
- If it leaks, delete the credential from the app registration immediately.

## 8. Data sensitivity

Access logs contain client IPs, request URLs (query strings can hold sensitive values), user agents, host names, and API paths.

- Treat the dashboard as internal data. Do not publish or send it outside the company.
- Restrict who can open the HTML file with file permissions.
- Store aggregated counts only, never raw log rows.
- Ask the compliance owner whether IPs need masking or a retention limit.

## 9. Verification checklist

Run after the admin assigns the roles.

- [ ] App registration exists; IDs recorded outside the project folder.
- [ ] `az role assignment list --assignee <client-id> --all -o table` shows Reader on the gateway and Log Analytics Reader on the workspace, and no Owner or Contributor.
- [ ] A diagnostic setting for `ApplicationGatewayAccessLog` exists.
- [ ] The access log table returns rows within 15 minutes of traffic.
- [ ] From the server, as the task's account, a token request to `login.microsoftonline.com` succeeds (no 407).
- [ ] A read of the gateway config through ARM succeeds.
- [ ] A write attempt (for example, changing a tag on the gateway) is refused. This proves the access is read-only.
- [ ] Credential is stored in the approved location and its expiry is recorded.

Note: the `az` CLI is not installed on the machine where this was drafted. Install it on the server, or use the REST APIs with the same tokens, before running the checklist.

## 10. Removing access

When the dashboard is retired:
1. Remove the role assignments on the gateway and workspace.
2. Delete the app registration or its credentials.
3. Delete the stored secret or certificate on the server.
4. Delete generated dashboard files that contain log-derived data.

## 11. Open items

- Gateway name, resource group, subscription: not yet known.
- Whether a diagnostic setting and workspace already exist: not yet known.
- Who in the company can assign these roles: not yet known.

## 12. Change log

| Date | Change |
|---|---|
| 2026-12-05 | First version, drafted for review |
