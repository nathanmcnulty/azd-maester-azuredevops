# Administrator sign-in for Maester setup

Use Azure CLI and azd to select the deployment, then use Microsoft Graph
PowerShell for the operator's delegated session. The SDK uses Microsoft Graph
Command Line Tools. Enter your normal account in the SDK sign-in dialog and
complete any consent required by tenant policy. An administrator with the
required Entra role must authorize any permissions the tenant requires.

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
az login --tenant <tenant-id>
az account set --subscription <subscription-id>
azd auth login --tenant-id <tenant-id>

$scopes = @('Application.Read.All', 'AppRoleAssignment.ReadWrite.All', 'Directory.Read.All')
Connect-MgGraph -TenantId <tenant-id> -Scopes $scopes
azd up
```

Connect from the PowerShell session you use for azd. The SDK's default
CurrentUser context can be reused by setup when available. Setup verifies the
client, tenant, operator UPN and requested scopes. It takes the expected UPN
from the selected Azure CLI user. Set `MAESTER_SETUP_ACCOUNT` to the exact UPN
when using a different operator account or a CLI service identity.

Extend the scope list when selecting optional setup features:

- Teams role assignment needs `RoleManagement.ReadWrite.Directory`.
- The report Web App needs `Application.ReadWrite.All`,
  `DelegatedPermissionGrant.ReadWrite.All`, and `Group.Read.All`.
- Explicit Azure DevOps runtime application bootstrap needs `Application.ReadWrite.All`.

Delegated scopes belong to the setup session. Existing runtime Graph grants,
managed identities, and optional report application configuration use their
own resources and authorization. Previously saved `MAESTER_SETUP_CLIENT_ID`
values are ignored. Retain existing workload IDs and ownership records.

Azure DevOps repository and pipeline access uses the selected Azure CLI account. The federated workload application and service connection identify the scheduled run. Their IDs still belong in runtime configuration.

[Microsoft Graph PowerShell authentication](https://learn.microsoft.com/en-us/powershell/microsoftgraph/authentication-commands?view=graph-powershell-1.0) · [Microsoft Graph app-role assignment permissions](https://learn.microsoft.com/en-us/graph/api/serviceprincipal-post-approleassignments?view=graph-rest-1.0)
