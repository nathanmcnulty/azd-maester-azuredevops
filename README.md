# azd-maester-azuredevops

Deploys a production-style Maester monitoring solution using Azure DevOps Pipelines with:

- Azure DevOps Azure Repos Git repository + YAML pipeline
- Azure DevOps Azure Resource Manager service connection using workload identity federation (no secrets/certificates)
- Entra workload identity app + federated credential automation
- Federated application permissions (Graph app roles + optional Exchange/Teams/Azure)
- Storage-backed report history (`archive`) and latest pointer (`latest/latest.html`)
- [Approved custom tests](docs/approved-custom-tests.md) as an explicit, separately qualified manual run.
- Optional App Service + Easy Auth portal in WebApp mode

Local setup and pipeline execution require **PowerShell 7.6 or newer**. See
[development validation](docs/development.md) for the test and agent requirements.

The deployed assessment uses Maester **3.0.0** with the broad built-in assessment and the configured connectors. See the [coverage and permission changes](docs/maester-300-qualification.md).

## Quickstart (existing Azure DevOps project)

After `azd init -t nathanmcnulty/azd-maester-azuredevops`, run from the template root:

`azd up`

For offline repository checks, see [the development validation guide](docs/development.md).
For pipeline failures and report readback, see [assessment diagnostics](docs/assessment-diagnostics.md).

Follow the [administrator sign-in steps](docs/operator-authentication.md) before setup.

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

This template uses the stable Maester module `3.0.0`. Shared azd hooks,
permission setup, and the optional report web app are vendored from
`nathanmcnulty/azd-reference` and recorded in `azd-components.lock.json`.

The original multi-variant catalog remains available at
[`nathanmcnulty/azd-maester`](https://github.com/nathanmcnulty/azd-maester) while
the migration is being completed.

During interactive `azd up`, the preprovision wizard prompts for:

- Include Web App / Exchange / Teams / Azure
- Security group object ID (required when Web App is enabled)
- Azure RBAC scopes (when Azure is enabled)
- Azure DevOps organization/project (required)
- Separate default-off mail and report-write choices
- Optional mail recipient

Storage and App Service reports do not require the Microsoft Graph application
role `Mail.Send`. Leave mail disabled when you only use those report destinations.
The pipeline has no email delivery step. Approved drift rejects a configured mail recipient.

For fresh environments, `preprovision` creates the selected absent dedicated resource group and records its exact creation outcome. Existing groups are never silently adopted for cleanup.

## What setup does

- Provisions Azure resources after direct selected-tenant/subscription guards
- Prints read-only bootstrap or access plans before setup writes
- Preserves federated runtime identity and exact repository/endpoint ownership
- Separately approves runtime app/SP creation, resolved FIC trust and endpoint binding
- Separately approves Graph reads using the selected azd environment’s Minimal (8 roles) or Extended (19 roles) profile. Blank defaults to Extended.
- Keeps mail, report-setting writes, Exchange, Teams, Azure and Easy Auth optional
- Revalidates the aggregate delta and rendered source hashes before applying
- Activates the chosen schedule only after separately approved exact-pipeline
  access; explicit validation runs are default-off
- Separately prepares reviewed runtime files and an exact unrun pipeline
- Authorizes only that pipeline to use its endpoint and repository; project-wide
  pipeline access is rejected
- Preserves existing private reports and default-off isolated approved drift

Setup reuses an existing repository only when it matches the selected project
and repository name. Teardown preserves an adopted repository and its files.
Only repositories recorded as created by the current environment are eligible
for removal. Read [the staged setup workflow](docs/setup-consent.md) and
[locked Maester runtime packages](docs/runtime-package-pins.md) before applying.

Setup verifies the pipeline definition's project, repository, YAML path,
branch and revision before granting access or starting a run. It grants
access only to the owned pipeline definition and preserves existing grants.
An adopted pipeline uses its existing authorization.

Keep the original azd environment through teardown. Predown checks the saved
pipeline creation receipt against the current definition. Postdown checks
Azure resource absence before deleting external objects. If an owned pipeline
DELETE has no recorded acknowledgement, reconcile the exact target before
retrying. Keep the environment's deletion checkpoint for later cleanup retries.

## Permission lifecycle

- Toggling an option from `Yes` to `No` in a later `azd up` run is additive only and does **not** revoke prior assignments.
- `azd down` checks ownership first and removes only exactly receipted external objects after Azure absence and a fresh cleanup approval.

## Authority boundaries

Some environments already have the required Microsoft Graph permissions consented and assigned. If Graph consent has not been completed previously, the deployment may require a **Global Administrator or Privileged Role Administrator**. See the selected profile and permission sections for solution-specific details. Optional Exchange, Teams, Azure, and Easy Auth setup has its own prerequisites, so a successful repository or service-connection setup is not proof that the monitoring workload is ready.

The Azure DevOps identity used for setup must have Code access in the organization (for example, a Basic access level or a Visual Studio subscription) and `Create repository` permission in the target project. Stakeholder access cannot create or use the Azure Repos repository required by this template. The hooks use the selected Azure CLI account to acquire the Azure DevOps token.

## Operations

- Provision/update:
  - `azd up -e <env>`
- Remove environment + Azure resources + Azure DevOps artifacts (with separate owned-lock and postdown cleanup approvals):
  - `azd down -e <env>`
- Only after complete cleanup and preserving recovery evidence, optionally remove local azd env files:
  - `azd env remove <env> --force`

### Teardown behavior

`azd down` validates the fresh dedicated resource group's ownership and exact declared inventory. Foreign resources or locks block teardown. Exact owned locks require a separate default-No confirmation; canceling azd afterward leaves those approved locks removed but resources and authorization unchanged.

After Azure deletion, `scripts/Run-AzdPostDown.ps1` proves the bound group/runtime absent, previews the remaining exact external objects, and requires a new default-No confirmation or current plan hash before deletion. Unknown outcomes, foreign dependencies and unsupported restoration of shared changes block cleanup and retain the journal for retry. A generic `--force` does not approve either hook's plan.

Preserve both `.azure/<env>/maester-*-ownership.json` receipts until cleanup is verified. The Graph SDK client and selected report access group are outside deployment ownership. Deleting owned accounts removes their stored contents; owned ADO definition deletion also removes associated builds/history/artifacts. See [ownership and recovery limits](docs/ownership-lifecycle.md) before teardown. Live before/after acceptance is still required.

## Notes

- For a manual postprovision retry, select the same azd environment after a successful provision. Setup binds the exact `STORAGE_ACCOUNT_NAME`, `WEB_APP_NAME`, and `WEB_APP_ENABLED` deployment outputs and writes receipts back to that named environment. A false enablement output skips Web App setup even when other sites exist; missing or mismatched targets stop setup before Azure DevOps, Graph, or role changes.
- This solution intentionally avoids secrets and certificates.
- If automatic repository push fails, setup writes manual files to `outputs/<env>-pipeline-files`.
- Setup summary is written to `outputs/<env>-setup-summary.md`.

## Script map

- azd hooks: `scripts/Run-AzdPreUp.ps1`, `scripts/Run-AzdPreProvision.ps1`, `scripts/Run-AzdPostProvision.ps1`, `scripts/Run-AzdPreDown.ps1`, `scripts/Run-AzdPostDown.ps1`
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

## Local template upgrades

From the initialized project's root, run the helper from a separate trusted
Git checkout of the reviewed target release. Both version tags must be
available in that checkout. Use versions that match the installed source and
the approved target. An installation without a verified source tag needs manual
review.

```powershell
../upstream/scripts/Update-Solution.ps1 -Source ../upstream -From v0.1.0 -To v0.1.1
```

Review the proposed changes and release notes before repeating with `-Apply`.
The helper changes local source files and preserves azd environments and their
ownership records under `.azure/`, reports, and GitHub workflows. Review [Ownership and recovery](docs/ownership-lifecycle.md)
before running any deployment or recovery operation.

To prepare release metadata, use a full checkout of the exact approved tag
and confirm that the version in `azure.yaml` matches the tag. Set `NOTES`
to the release and migration guidance. Select `routine`, `permissions`,
`configuration`, `both`, or `review` when uncertain. Review host-specific
settings when selecting the impact, including settings outside the main Bicep
files. Generate the asset for the existing release process.

```powershell
$env:NOTES = '<release and migration guidance>'
python3 scripts/solution_release.py 0.1.1 (git rev-parse HEAD) review > azd-solution-update.json
```

Attach the asset to the approved release for that same tag. The generator
describes only the previous stable tag, when one exists. It does not publish a
release or grant approval for deployment.

Keep the protected annotated-tag and source-attestation checks in the
existing Azure DevOps template release workflow.
