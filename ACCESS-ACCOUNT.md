# Read-only access account: setup order and naming

Applies to `Update-ApiInventory.ps1`. Read-only means the account can read the gateway and its logs and can change nothing.

## 1. Recommended names

| What | Name | Why |
|---|---|---|
| Azure identity (app registration / service principal) | **`sp-agw-inventory-reader`** | `sp` = service principal, `agw` = Application Gateway, `reader` = read-only |
| Windows account that runs the scheduled task | **`svc-apiinventory`** (or a gMSA named `gmsa-apiinv`) | One account for this job only, so its access is easy to audit |

Keep the two separate. The Azure identity is what Azure sees. The Windows account only runs the task and decrypts the stored secret.

If your company already has a naming standard, follow it and keep the `reader` suffix, so nobody mistakes it for a writer.

| Field | Value |
|---|---|
| Type | App registration / service principal (not a user account, no mailbox, no MFA) |
| Purpose | Read gateway config and access logs for the API Inventory dashboard |
| Owner | `<your name or team>` |
| Used by | Scheduled task on the Windows Server only |
| Secret lifetime | 6 months or less |
| Review date | `<6 months after creation>` |

Do not use your own `az login` for the scheduled job. Your session can be broken by MFA, Conditional Access or a role change, and your Network Contributor role can modify the gateway. Use your login only to look things up and create this account.

## 2. Permissions the people doing the setup need

These are for whoever runs the steps below, not for the reader account.

| Step | Permission needed | Who usually has it |
|---|---|---|
| Create the app registration | Entra role such as Application Developer, or "users can register applications" turned on | Entra admin |
| Assign roles | Owner, User Access Administrator, or Role Based Access Control Administrator at that scope | Azure admin |
| Turn on gateway logging (only if off) | Monitoring Contributor on the gateway, plus write rights on the destination workspace | Azure admin |

Reader and Network Contributor are probably not enough for any of these. If one step fails with an authorization error, send this file to the admin and ask them to run it.

## 3. Roles the reader account gets

| Role | Scope | Needed for |
|---|---|---|
| Reader | The Application Gateway | Listeners, rules, backend pools |
| Log Analytics Reader | The workspace that receives the gateway logs | KQL queries on `AGWAccessLogs` |
| Storage Blob Data Reader | The log storage account, only if logs go to blobs | Reading log blobs |

Never grant Owner, Contributor, Network Contributor, User Access Administrator or any Key Vault role. Grant at the resource, not the subscription or resource group, unless one resource scope genuinely won't work.

## 4. Order of work

### Step 0: Decide who does what
Show this file to the Azure admin and agree who runs steps 2 and 3.

### Step 1: Collect the IDs (read-only, your login)
```bash
az account show --query "{sub:id, tenant:tenantId}" -o table
az network application-gateway list --query "[].{name:name, rg:resourceGroup, id:id}" -o table
az monitor log-analytics workspace list --query "[].{name:name, rg:resourceGroup, id:id, customerId:customerId}" -o table
az monitor diagnostic-settings list --resource <gateway-id> -o table
```
Record the tenant ID, gateway ID, workspace ID and the workspace `customerId` (a GUID; the script's `workspaceId` is this value, not the resource ID).

If the diagnostic-settings list is empty, logging is off. Do step 1b before anything else, because there is nothing to read until it exists.

**Step 1b (only if logging is off).** Someone with Monitoring Contributor adds a diagnostic setting that sends `ApplicationGatewayAccessLog` to the workspace, using the resource-specific destination table. Then confirm `AGWAccessLogs` returns rows. If the logs land in `AzureDiagnostics` instead, the script's KQL needs changing first.

### Step 2: Create the identity with no roles
```bash
az ad sp create-for-rbac --name sp-agw-inventory-reader
```
With no `--role`, recent CLI versions create it with no role assignments. If your CLI still assigns Contributor by default, add `--skip-assignment`. Check the output of step 5 either way.

The command prints an `appId` and a `password`. The password is shown once. Run this on the server or another trusted machine, never in a shared chat. Set the secret expiry to 6 months or less (Portal: Entra ID, App registrations, Certificates and secrets). A certificate is preferred over a secret, and its private key must stay in the machine store on the server.

### Step 3: Assign the roles
```bash
az role assignment create --assignee <appId> --role "Reader" --scope <gateway-id>
az role assignment create --assignee <appId> --role "Log Analytics Reader" --scope <workspace-id>
# only if logs go to blobs:
az role assignment create --assignee <appId> --role "Storage Blob Data Reader" --scope <storage-account-id>
```

### Step 4: Store the secret on the server
1. Copy `config\config.example.json` to `config\config.json` and fill in `tenantId`, `clientId` (the `appId`) and `workspaceId` (the workspace `customerId`).
2. Log on as `svc-apiinventory` and run `Update-ApiInventory.ps1 -Setup`. The secret is encrypted with DPAPI for that account on that machine.
3. Do not put the secret in the repo, `config.json`, OneDrive or a chat.

### Step 5: Verify
```bash
az role assignment list --assignee <appId> --all -o table
```
Expect only the rows from section 3. If you see Contributor, Owner or any subscription-level row, remove it now.

Then, on the server, run `Update-ApiInventory.ps1` by hand as `svc-apiinventory`. Check `logs\run.log` and `www\index.html`.

### Step 6: Record it
Keep a register outside this repo (ticket, password manager note, or the admin's list) with: name, `appId`, roles, scopes, expiry, owner and review date. Never record the secret.

## 5. Rotation and removal

- **Before the secret expires:** create a new secret, run `-Setup` with it, run the script once, then delete the old secret.
- **When the project ends:** delete the role assignments, then the app registration, then `config\credential.txt` on the server.

## 6. Checklist

- [ ] Azure identity is named `sp-agw-inventory-reader`
- [ ] Windows account is `svc-apiinventory` (or the gMSA) and runs the task
- [ ] Gateway logging exists and `AGWAccessLogs` returns rows
- [ ] No roles at creation
- [ ] Reader on the gateway only
- [ ] Log Analytics Reader on the workspace only
- [ ] Storage Blob Data Reader only if blobs are used
- [ ] No Owner, Contributor, Network Contributor, User Access Administrator or Key Vault roles
- [ ] Secret expiry 6 months or less, stored on the server (DPAPI) and nowhere else
- [ ] Register updated with owner and review date

## 7. Open items

- Gateway name, resource group, subscription: not yet known.
- Whether a diagnostic setting exists, and whether logs are in Log Analytics or blobs: not yet known.
- Who can create the app and assign roles: not yet known.
