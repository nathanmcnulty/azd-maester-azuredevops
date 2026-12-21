# azd-maester-azuredevops

Deploys a production-style Maester monitoring solution using Azure DevOps Pipelines with:

- Azure DevOps Azure Repos Git repository + YAML pipeline
- Azure DevOps Azure Resource Manager service connection using workload identity federation (no secrets/certificates)
- Entra workload identity app + federated credential automation
- Managed identity style permissions (Graph app roles + optional Exchange/Teams/Azure)
- Storage-backed report history (`archive`) and latest pointer (`latest/latest.html`)
- Optional App Service + Easy Auth portal in WebApp mode

Local setup and pipeline execution require **PowerShell 7.6 or newer**. See
[development validation](docs/development.md) for the test and agent requirements.

## Quickstart (existing Azure DevOps project)

After `azd init -t nathanmcnulty/azd-maester-azuredevops`, run from the template root:

`azd up`

For offline repository checks, see [the development validation guide](docs/development.md).
For pipeline failures and report readback, see [assessment diagnostics](docs/assessment-diagnostics.md).

## Troubleshoot sign-in before provisioning

The Azure Developer CLI (`azd`) and Azure CLI (`az`) keep separate sign-in sessions.
`azd` runs provisioning; the preprovision hook uses `az` to request an Azure
DevOps token for the selected subscription. Signing into one CLI does not
refresh the other session.

Check both from the shell where you will run `azd up`. Set `$environmentName`
to the existing azd environment and `$tenantId` to its intended tenant ID.

```powershell
$subscriptionId = azd env get-value AZURE_SUBSCRIPTION_ID --environment $environmentName
azd auth login --check-status
az account show --subscription $subscriptionId --query '{subscription:id,tenant:tenantId,state:state}' --output json
```

Confirm the subscription ID, tenant ID and `Enabled` state before retrying.
If a session expired or used another tenant, refresh the affected CLI with its
normal interactive sign-in and complete your organization's MFA prompts.

```powershell
azd auth login --tenant-id $tenantId
az login --tenant $tenantId
```

If you prefer one sign-in for this deployment, configure `azd` to use the
Azure CLI session. Run this in a shell with `AZD_CONFIG_DIR` set to the
configuration directory you want to use for this lab, then check the account
and tenant before provisioning.

```powershell
az login --tenant $tenantId
az account show --subscription $subscriptionId --query '{account:user.name,tenant:tenantId,state:state}' --output json
azd config set auth.useAzCliAuth true
azd auth status
```

This setting applies to every environment that uses that `azd` configuration.
Run `azd config unset auth.useAzCliAuth` in the same shell to return to the
built-in sign-in. Azure DevOps project access must still pass the template's
preprovision check.

If Azure sign-in succeeds but the project preflight still returns `TF400813`,
`401` or `403`, verify that the signed-in operator can open the selected Azure
DevOps organization and project. Project membership and permission to create
or push to a repository are separate from Azure subscription access. Share the
failing step and status, keeping access tokens and account details private.

## Versioning and shared components

This template uses the stable Maester module `2.2.0`. Shared azd hooks,
permission setup, and the optional report web app are vendored from
`nathanmcnulty/azd-reference` and recorded in `azd-components.lock.json`.

Scheduled runs use Maester 2.2.0. The candidate pipeline also exposes Maester
3.0.0 as a manual queue parameter for the mixed native and Pester profile.
Commit your reviewed Pester controls as `Custom/*.Tests.ps1` and record the
expected executed test IDs as a JSON array in `maester300-pester-ids.json`.
The pipeline verifies the exact executed membership, fresh NUnit3 engine
output, and Maester report artifacts before publication. A built-in-only
profile needs its own native execution witness. Native Azure DevOps
qualification is pending. Approved drift and mail delivery are outside this
opt-in.

The original multi-variant catalog remains available at
[`nathanmcnulty/azd-maester`](https://github.com/nathanmcnulty/azd-maester) while
the migration is being completed.

During interactive `azd up`, the preprovision wizard prompts for:

- Include Web App / Exchange / Teams / Azure
- Security group object ID (required when Web App is enabled)
- Azure RBAC scopes (when Azure is enabled)
- Azure DevOps organization/project (required)
- Optional mail recipient setting (`MAIL_RECIPIENT`)

The standalone assessment publishes reports to Azure Storage and optionally to
App Service. Its current pipeline has no email delivery step. A nonempty
`MAIL_RECIPIENT` causes setup to request the Microsoft Graph application role
`Mail.Send`. That role is unnecessary for storage and App Service reports.
Leave the setting blank or unset if you only use these report destinations.
Approved drift rejects a configured mail recipient.

For non-interactive runs (`azd up --no-prompt`), if `AZURE_RESOURCE_GROUP` is set, `preup` creates it automatically when missing.

## What setup does

- Resolves azd environment values through the preprovision wizard and provisions Azure infra.
- Before Azure provisioning, verifies that the selected Azure DevOps project is accessible and that a missing repository can be created.
- Creates or reuses Azure Repos repository (default enabled).
- Creates or reuses Azure DevOps service connection with workload identity federation (`CreationMode=Manual`).
- Creates or reuses Entra app/service principal and federated credential.
- Finalizes service connection with the federated app identity.
- Grants Graph app roles required by Maester (`Minimal` or `Extended` profile).
- Optionally grants:
  - Exchange `Exchange.ManageAsApp` + Exchange RBAC `View-Only Configuration`
  - Entra `Teams Reader`
  - Azure RBAC `Reader` at selected scopes
- Renders and pushes pipeline files to Azure Repos.
- Creates or reuses pipeline and validates first run (default enabled).

Setup reuses an existing repository only when it matches the selected project
and repository name. Teardown preserves that repository and its files unless
the environment already recorded creating it. A repository created by the current environment is tracked and
removed by `azd down`.

Setup verifies the pipeline definition's project, repository, YAML path,
branch and revision before granting access or starting a run. It grants
access only to the owned pipeline definition and preserves existing grants.
An adopted pipeline uses its existing authorization.

Keep the original azd environment through teardown. The predown hook deletes
a pipeline only when its saved creation receipt matches the current definition.
If a DELETE has no recorded acknowledgement, the hook stops for exact-target
reconciliation. The environment's deletion checkpoint is required to resume
after a later cleanup failure.

## Permission lifecycle

- Toggling an option from `Yes` to `No` in a later `azd up` run is additive only and does **not** revoke prior assignments.
- Revocation/best-effort cleanup runs on `azd down` (predown hook).

## Authority boundaries

Some environments already have the required Microsoft Graph permissions consented and assigned. If Graph consent has not been completed previously, the deployment may require a **Global Administrator or Privileged Role Administrator**. See the selected profile and permission sections for solution-specific details. Optional Exchange, Teams, Azure, and Easy Auth setup has its own prerequisites, so a successful repository or service-connection setup is not proof that the monitoring workload is ready.

The Azure DevOps identity used for setup must have Code access in the organization (for example, a Basic access level or a Visual Studio subscription) and `Create repository` permission in the target project. Stakeholder access cannot create or use the Azure Repos repository required by this template. The hooks use the selected Azure CLI token first and retain Azure PowerShell token acquisition as a fallback.

## Operations

- Provision/update:
  - `azd up -e <env>`
- Remove environment + Azure resources + Azure DevOps artifacts (includes predown cleanup):
  - `azd down -e <env> --force --purge`
- Optionally remove local azd env files:
  - `azd env remove <env> --force`

### Teardown behavior

`azd down` runs `scripts/Run-AzdPreDown.ps1`, which performs best-effort cleanup of:

- Azure DevOps pipeline
- Azure DevOps service connection
- Azure DevOps repository
- Entra workload identity app registration
- Easy Auth Entra app (if created)
- Tracked Teams/Exchange/Azure role assignments created during setup

Pre-existing or reused Azure DevOps repositories are intentionally preserved;
only a repository created by the current environment is removed.

## Notes

- For a manual postprovision retry, select the same azd environment after a successful provision. Setup binds the exact `STORAGE_ACCOUNT_NAME`, `WEB_APP_NAME`, and `WEB_APP_ENABLED` deployment outputs and writes receipts back to that named environment. A false enablement output skips Web App setup even when other sites exist; missing or mismatched targets stop setup before Azure DevOps, Graph, or role changes.
- This solution intentionally avoids secrets and certificates.
- If automatic repository push fails, setup writes manual files to `outputs/<env>-pipeline-files`.
- Setup summary is written to `outputs/<env>-setup-summary.md`.

## Script map

- azd hooks: `scripts/Run-AzdPreUp.ps1`, `scripts/Run-AzdPreProvision.ps1`, `scripts/Run-AzdPostProvision.ps1`, `scripts/Run-AzdPreDown.ps1`
- Core provisioning: `scripts/Setup-PostDeploy.ps1`
- Pipeline runtime script (committed to Azure Repos): `scripts/Invoke-MaesterAzureDevOpsRun.ps1`
- Pipeline validation: `scripts/Invoke-PipelineValidation.ps1`

## Reference docs

- Maester Azure DevOps guide: https://maester.dev/docs/monitoring/azure-devops
- Azure DevOps pipeline schedule syntax: https://learn.microsoft.com/azure/devops/pipelines/process/scheduled-triggers
- Azure Developer CLI hooks: https://learn.microsoft.com/azure/developer/azure-developer-cli/azd-extensibility

Configuration drift remains disabled: the runner isolates inherited drift input
from the ordinary assessment. See [drift isolation and remaining gates](docs/drift-isolation.md)
(MADO-011 and MADO-012).
