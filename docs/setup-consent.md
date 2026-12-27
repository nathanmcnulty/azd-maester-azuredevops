# Reviewed setup and federation consent

The runtime uses Maester 3.0.0. The existing 2.2.0 permission profile contract remains the basis of consent. Shared hooks 4.6.0 are
vendored at the exact source revision in [the component lockfile](../azd-components.lock.json).
The separate delegated-session coordinator 1.3.0 is pinned to Reference revision
`a62e59c6d1e0bd519f8c2c9e82c2aa76fa70d345`. Both components have per-file lock hashes. The wizard preserves **Extended (19 read roles)** or **Minimal (8)** in the selected azd environment. Blank selects Extended. Selecting a profile does not grant permissions. Neither Extended nor
Minimal promises complete app-only, license, workload or test coverage.

`INCLUDE_MAIL_SEND` and `INCLUDE_REPORT_SETTINGS_WRITE` are independent,
default-off capabilities. A mail recipient alone grants and sends nothing.
Existing grants are retained, even after selecting a smaller profile. A grant does not add a delivery step.

## Optional Maester 3.0 Graph checks

The broad default assessment excludes two families that require new application
roles. `CIS.M365.5.3.2` and `CIS.M365.5.3.3` use `AccessReview.Read.All`.
`MT.1238` through `MT.1251` use `DeviceManagementApps.Read.All`. Set the pipeline variable `MAESTER_ENABLE_ADDITIONAL_GRAPH_CHECKS=true` to select these checks.
An administrator can grant those roles separately to the runtime identity after
review. Enabling the checks grants no permissions.

## Administrator sign-in

Follow [administrator sign-in](operator-authentication.md) for standard
Microsoft Graph PowerShell and the scope union for selected setup features.
Existing application and pipeline approvals bind the observed SDK client,
the operator and the exact deployment target. Generate a fresh plan when
changing the operator session.

## Interactive teardown

Run `azd down` in an interactive terminal and omit `--no-prompt`. When external cleanup records remain, hooks 4.6.0 refuses the interactive path in CI, with `AZD_NON_INTERACTIVE=true`, or when stdin is redirected, before removing owned locks or Azure resources. The guard checks actual prompt availability; it does not promise that `--no-prompt` is exposed to shell hooks as an environment signal. `-PlanOnly` remains a read-only preview. If Azure is removed before external cleanup is declined or blocked, receipts remain. Recover in an interactive terminal with the original anchors: `./scripts/Run-AzdPostDown.ps1 -EnvironmentName <original-environment> -TenantId <original-tenant> -SubscriptionId <original-subscription> -InteractiveConsent`. This can select a fresh normal-browser login if needed, then separately asks approval for the fresh cleanup plan. Deliberate noninteractive cleanup remains supported with a matching Graph SDK context and a fresh exact `-ApprovedPlanHash`. A Process context must be established in the PowerShell process running the command.

## Phase 1: bootstrap exact runtime identities

Provision the Azure infrastructure in the selected azd environment. The normal
postprovision setup is plan-only and stops if runtime bootstrap is incomplete.
No broad identity discovery or first-match adoption substitutes for exact targets.
Use an organization name such as `contoso`, not a URL.

Run `./scripts/Setup-PostDeploy.ps1 -Bootstrap` with the selected environment,
tenant, subscription and configured ADO organization/project/repository/endpoint.
It prints a read-only `AzureDevOpsRuntimeBootstrap` plan and hash. Review every
requested object, existing identity, credential and consequence. To apply just
that plan, rerun with `-ApplyBootstrap -ApprovedBootstrapPlanHash <hash>`.

Fresh environments normally require multiple bootstrap reviews:

1. Create the selected missing repository, draft federated endpoint and
   single-tenant runtime application. No service-principal or FIC placeholders
   authorize additional work.
2. Review the resolved app and create its exact tenant-owned service principal.
3. Review the resolved endpoint, tenant-owned app/SP, exact federation issuer,
   subject and sole `api://AzureADTokenExchange` audience. Approve creation of
   that trust and finalization of the same endpoint to the same app and exact
   resource-group scope.

Each apply regenerates all inventories and compares the current hash before the
first write, executes only that stage's listed operations, verifies returned
identifiers against fresh inventories, and stops. A newly resolved FIC is never
covered by an earlier unknown-output plan. Repeating a completed stage is a no-op.
Partial failures remain visible; retry by reviewing a fresh plan.

Existing credentials and federations are preserved and hashed, with existing
application permissions and direct directory roles shown. Any new trust can use
all existing app privileges. Inherited/group-based access, broader Azure RBAC
and workload-specific RBAC are explicitly not proven by this bootstrap inventory.
Review those externally before adding trust. Missing, unreadable, ambiguous or
paginated inventories fail closed. The setup application cannot be the runtime.

The host reads the selected organization's `ConnectionData.instanceId` before
trust planning. The [documented legacy issuer/subject](https://learn.microsoft.com/en-us/azure/devops/pipelines/release/troubleshoot-workload-identity?view=azure-devops)
must match that organization ID and the exact organization/project/endpoint
names. Microsoft Entra-issued endpoints must use the selected tenant's `/v2.0`
issuer and exact organization/endpoint-ID subject suffix. The opaque Entra prefix
is copied from the selected endpoint and hashed, never invented or rewritten.
Changing between issuer formats is not an automatic migration.

The older ADOPS finalize call dropped `authorization.parameters.scope`.
Existing endpoints missing the exact resource-group scope require a reviewed
bootstrap binding update. Setup never silently rebinds an endpoint to a different
client, tenant, project or subscription, and never changes the runtime to a
managed identity. Host scope metadata is an additional guard; Azure RBAC remains
the enforcement boundary.

## Phase 2: prepare the exact unrun pipeline

After runtime bootstrap, run `./scripts/Setup-PostDeploy.ps1 -PreparePipeline`.
The read-only preparation plan binds the exact repository, branch, reviewed
file bytes and pipeline name/YAML path. Apply only that stage with
`-ApplyPipeline -ApprovedPipelinePlanHash <hash>`. Setup publishes the reviewed
manual-only files, creates the missing pipeline and verifies its returned ID
and definition revision. It stops before Graph/RBAC grants, pipeline resource
authorization or an assessment run. Ordinary setup also returns this preparation
plan when the selected pipeline is missing; an access-approval hash cannot
authorize preparation.

Preparation retains `trigger: none` and `pr: none` and does not activate a
schedule, even when the requested production configuration includes one. Review
a fresh access plan after the exact pipeline exists. The ordinary default
schedule remains weekly (`0 0 * * 0`), resolved after `AZDO_SCHEDULE_CRON`.
To choose manual-only execution, explicitly pass `-ScheduleCron ''` on preparation
and later access passes; this overrides an environment cron. An assessment run
is default-off. Select `-ValidatePipelineRun $true` (or the explicit environment
setting) only when the final plan should also request that run.

## Phase 3: aggregate access plan, then application

Run `./scripts/Setup-PostDeploy.ps1` without apply flags. It verifies direct Azure
deployment outputs/ownership and exact ADO project, repository, endpoint,
Application SP, FIC, pipeline definition and branch. The plan includes:

- Current/desired/missing Graph application roles and optional capabilities
- Runtime Azure Reader at the exact deployment resource group, Storage Blob
  Data Contributor at the exact storage account and optional Website Contributor
  at the exact Web App, plus operator Storage Blob Data Reader at that storage
  account
- Selected Exchange, Teams and Azure Reader grants
- Selected Easy Auth application, exact security group, delegated consent delta
  and auth settings
- ADO endpoint/repository authorization for only the exact selected pipeline
  ID. Project-wide `allPipelines` access must remain false. Existing grants to
  other individual pipelines are preserved and included in the review; setup
  refuses unexpected broad access rather than revoking it or silently accepting
  a wider permission boundary
- Exact current branch commit, pipeline definition ID/revision, selected
  schedule and optional validation run. When `PushPipelineFiles` is enabled
  (the default), the plan also includes the new rendered file hashes and a
  publication action. Schedule activation, changes or disabling happen only
  after approved access changes. Publication and queuing each require approval
  even when every access grant already exists

`IncludeAzure` is a separate, default-off workload option, independent of the
Graph profile. When enabled without explicit `AzureScopes`, it selects Reader
at the selected subscription; explicit scopes may be subscriptions or management
groups. This optional broader scope is distinct from the always-planned Reader
on the deployment resource group.

No Graph/ARM/ADO write, environment receipt, file push or pipeline run happens
in plan-only mode. Apply using `-Apply -ApprovedPlanHash <hash>`. An interactive
operator may instead use `-InteractiveConsent`; permission expansion defaults
to **No**. Capability selection is never consent approval. The entire plan is
rebuilt and checked before the first write. Source, branch, identity, existing
permission, target or optional-feature changes invalidate the approval.

Only a verified current branch is used for a push; a concurrent change requires
a new plan. Updates to a deployment-owned repository retain a linked successor
receipt with exact previous/new commits rather than overwriting the preparation
receipt. An unchanged publication creates no successor. Explicit `-ScheduleCron
''` with publication enabled removes the generated schedule on a later approved
update. `-PushPipelineFiles $false` preserves remote files and their existing
scheduling; it does not apply a requested local cron. This narrow update path
does not adopt a shared repository or restore its history. Nonempty existing repositories must already have the selected
branch. Existing pipelines must match the selected repo/YAML/default branch.
The exact definition ID, revision and targets are checked again before reuse and
at validation dispatch. The run API is called by exact ID and `pipelineVersion`,
with the reviewed or newly published immutable repository commit, rather than a
second name lookup. The emitted UTF-8 file bytes match the reviewed hashes; staged Git blobs are
checked against raw files, and line-ending/filter transformations fail closed.
During final access setup, ordinary local Git failures before push may produce
manual files and block validation until a fresh review after manual publication.
Preparation failures and source/ownership conflicts stop without that fallback.
Once a push has started, an unknown outcome leaves a pending ownership record
and stops setup before later pipeline actions. The preparation and final access
stages remain separately approved; an earlier hash never approves a newly
resolved pipeline or a later schedule. Existing
private project/build artifacts and approved drift isolation remain unchanged.

Azure setup dependencies (Az.Accounts and ADOPS, plus selected Exchange support)
must already be installed; planning never prompts to install them. Setup retains
previous role receipts on idempotent reruns. Canonical Graph assignments and
ADO pipeline authorization have readback checks; ARM RBAC, Exchange, Teams and
Easy Auth operation receipts establish accepted write responses, not independently
verified effective access or propagation. Their `configured` status must not be
read as a live workload acceptance result. Each new external object and grant
now has a durable per-operation ownership receipt; reused parents are preserved.
See [ownership and interrupted operations](ownership-lifecycle.md) for pending
outcomes, shared-object conflicts, and publication evidence. No live login, grant, application,
service connection, pipeline, deployment or mail operation was used to qualify
this source adoption; those remain explicit operator acceptance gates.
