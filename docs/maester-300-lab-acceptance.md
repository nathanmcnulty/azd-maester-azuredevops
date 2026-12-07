# Maester 3.0.0 Lab Acceptance Plan (Azure DevOps)

This plan defines the required live-lab verification gates before promoting
Maester **3.0.0** on the normal `azd-maester-azuredevops` deployment pipeline.
No mutable Azure, Entra, or Azure DevOps actions are performed during offline
preparation; every command below must be executed by an authorized operator in
an isolated disposable lab.

## Scope, prerequisites, and open-stack boundaries

- **Pinned runtime**: `Maester` `3.0.0` (Gallery SHA-256
  `56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10`),
  `Microsoft.Graph.Authentication` `2.41.0`, and `Pester` `6.2.0` from
  `runtime-packages.lock.json`.
- **Rollback baseline**: `Maester` `2.2.0` (Gallery SHA-256
  `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c`) on
  `origin/main` (`74cb37751469e9bbc19d60a0cff6fb0ea79dfa5b`) with NUnit output.
- **No silent feature discard**: All existing `origin/main` options
  (`IncludeExchange`, `IncludeTeams`, `IncludeAzure`, `IncludeWebApp`,
  `MailRecipient`, `FailOnTestFailures`, `Minimal`/`Extended` profiles) are
  preserved.
  - Enabled workloads (`ExchangeOnline`/`SecurityCompliance`, `Teams`, `Azure`)
    fail closed on connection errors and require catalog-backed execution
    evidence in `assessment-evidence.json`.
  - **Mail delivery is unavailable through normal `azd up` / `Setup-PostDeploy.ps1`**
    unless effective sender-mailbox restriction can be separately proved.
    Microsoft documents that Exchange Application RBAC is additive with Entra
    application `Mail.Send`, so combining them can leave tenant-wide send
    authority. `Setup-PostDeploy.ps1` does not assert effective mailbox
    restriction, so setting `MAIL_RECIPIENT` fails closed with
    `consent.mailSenderScopeNotProven`. Enabling mail mode requires explicit
    `MAIL_RECIPIENT`, explicit approved `MAIL_SENDER`,
    `APPROVE_MAIL_SEND_GRANT=true`, and separate verified sender-scope evidence
    (`-VerifiedEffectiveSenderScope` / `-SenderScopeEvidence`). The worker
    builds the payload via `Send-MtMail -CreateBodyOnly` and posts directly to
    Graph `/users/<MAIL_SENDER>/sendMail`, recording `Mail = "Accepted"`
    (Graph HTTP `202` establishes submission acceptance only, not delivery).
- **Open prerequisite stacks not merged blindly (gated before writes)**:
  - **PR #36** (`codex/maester-230-full-assessment`, `ad904219e256e34fc5a809e6f337923f15670da2`,
    dependent on `azd-reference#134`) owns the administrator-created public setup
    client and staged federated consent coordinator. Until #36 lands,
    `scripts/Setup-PostDeploy.ps1` gates both workload Graph app-role mutations
    and optional Web App Easy Auth `oauth2PermissionGrants` writes before
    execution via `scripts/AdoConsentGate.psm1`:
    - **Narrow lab test mode (zero Graph grant writes)**: Set
      `SKIP_GRAPH_GRANT_CHANGES=true` (or `-SkipGraphGrantChanges`) against an
      **already-approved workload identity** in the lab. Setup verifies all
      required Graph application roles are already present and makes zero Graph
      grant writes (failing closed if any role is missing).
    - **Grant-changing lab mode**: Requires explicit operator approval
      (`APPROVE_GRAPH_GRANT_CHANGES=true` / `-ApproveGraphGrantChanges`, and
      `APPROVE_MAIL_SEND_GRANT=true` if `Mail.Send` is requested) after
      reviewing `azd-permissions.json`.
  - **PR #39** (`codex/maester-owned-lifecycle`, `c66f1e6d16ee52f6a212599ddce1987629363075`)
    owns `postdown` verified Azure absence and lock-removal preflight. Until #39
    lands, disposable lab scoping and the explicit post-cleanup comparison
    commands in Section 6 are mandatory.
- **Azure RBAC scope accuracy**:
  - Base RBAC always assigns `Reader` on the solution resource group,
    `Storage Blob Data Contributor` on the solution storage account, and
    `Storage Blob Data Reader` on the storage account for the operator (plus
    optional `Website Contributor` on the Web App when `IncludeWebApp=true`).
  - When `IncludeAzure=true`, `scripts/Setup-PostDeploy.ps1` assigns `Reader` at
    `AZURE_RBAC_SCOPES`, which **defaults to subscription scope
    `/subscriptions/<subscriptionId>`** unless narrower scopes (such as a lab
    resource group) are explicitly set in `AZURE_RBAC_SCOPES`.

## Choose your lab path

Two distinct lab paths are supported. **Never run Section 5 rollback on a fresh
deploy that skipped capturing an actual 2.2.0 baseline.**

- **Path A — Upgrade + Exact Rollback (recommended for release promotion)**:
  1. Start from an actual deployed `2.2.0` (`74cb37751469e9bbc19d60a0cff6fb0ea79dfa5b`)
     lab environment (or deploy `2.2.0` first to a fresh disposable lab).
  2. Run **Section 1 (Path A)** to capture the exact 2.2.0 baseline snapshot,
     generated repo files, and 2.2.0 report/blob bytes.
  3. Run **Sections 2, 3, and 4** to upgrade to `3.0.0`, verify strict bindings,
     and validate repeated runs.
  4. Run **Section 5** to roll back to the exact retained `2.2.0` files and
     verify the restored `2.2.0` pipeline actually executes.
  5. Run **Section 6** to clean up and verify pre-existing grants survive.
- **Path B — Fresh 3.0.0 Deploy + Cleanup (no 2.2.0 rollback)**:
  1. Run **Section 1 (Path B)** to capture the pre-deployment baseline snapshot
     (existing principals, grants, and ADO objects).
  2. Run **Sections 2, 3, and 4** to deploy and validate `3.0.0`.
  3. Skip Section 5 (no prior 2.2.0 baseline exists on this environment) and run
     **Section 6** to clean up and verify pre-existing grants survive.

---

## 1. Disposable lab scoping and executable pre-run baseline capture

Select a dedicated **private** Azure DevOps project (`visibility == "private"`),
a disposable Azure resource group, and a non-production Entra tenant.

```powershell
# Common lab variables (fill in for your isolated lab)
$LabDir        = Join-Path $PWD "lab-evidence-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
$TenantId      = '<lab-tenant-id>'
$Subscription  = '<lab-subscription-id>'
$ResourceGroup = '<lab-rg>'
$AdoOrg        = '<lab-ado-org>'
$AdoProject    = '<lab-private-ado-project>'
$AdoRepo       = '<lab-ado-repo>'
$AdoPipeline   = '<lab-ado-pipeline>'
$AdoScName     = '<lab-ado-service-connection>'
$EnvName       = '<lab-azd-env>'
New-Item -ItemType Directory -Path $LabDir -Force | Out-Null

$adoToken = (az account get-access-token --subscription $Subscription --resource 499b84ac-1321-427f-aa17-267ca6975798 --query accessToken -o tsv).Trim()
$adoHeaders = @{ Authorization = "Bearer $adoToken" }
$graphToken = (az account get-access-token --tenant $TenantId --resource https://graph.microsoft.com --query accessToken -o tsv).Trim()
$graphHeaders = @{ Authorization = "Bearer $graphToken" }
$projEnc = [uri]::EscapeDataString($AdoProject)

# 1. Verify ADO project is strictly private
$project = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/_apis/projects/$($projEnc)?api-version=7.1" -Headers $adoHeaders
if ($project.visibility -ine 'private') { throw "Project '$AdoProject' is not private ($($project.visibility))." }

# 2. Capture pre-run Entra principals, Graph appRoleAssignments, Azure RBAC, and ADO state
$appPrefix = "sc-app-maester-$($EnvName.ToLowerInvariant())"
$apps = (Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=startswith(displayName,'$appPrefix')&`$select=id,appId,displayName" -Headers $graphHeaders).value
$principalSnapshots = foreach ($app in @($apps)) {
  $sp = @((Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$($app.appId)'&`$select=id,appId,displayName" -Headers $graphHeaders).value)[0]
  $graphRoles = if ($sp) { (Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$($sp.id)/appRoleAssignments" -Headers $graphHeaders).value } else { @() }
  $dirRoles = if ($sp) { (Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments?`$filter=principalId eq '$($sp.id)'" -Headers $graphHeaders).value } else { @() }
  $fics = (Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/applications/$($app.id)/federatedIdentityCredentials" -Headers $graphHeaders).value
  [ordered]@{
    AppObjectId = $app.id; AppId = $app.appId; DisplayName = $app.displayName
    ServicePrincipalObjectId = if ($sp) { $sp.id } else { $null }
    GraphAppRoleAssignments  = @($graphRoles | Select-Object id, principalId, resourceId, appRoleId)
    DirectoryRoleAssignments = @($dirRoles | Select-Object id, principalId, roleDefinitionId, directoryScopeId)
    FederatedCredentials     = @($fics | Select-Object id, name, issuer, subject)
  }
}

$subRbac = az role assignment list --subscription $Subscription --all --output json | ConvertFrom-Json
$repos = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/git/repositories?api-version=7.1" -Headers $adoHeaders).value
$pipelines = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/pipelines?api-version=7.1" -Headers $adoHeaders).value
$endpoints = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/serviceendpoint/endpoints?api-version=7.1" -Headers $adoHeaders).value

$repoPermissions = foreach ($r in $repos) {
  $perm = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/pipelines/pipelinePermissions/repository/$($project.id).$($r.id)?api-version=7.1-preview.1" -Headers $adoHeaders
  [ordered]@{ RepositoryId = $r.id; Name = $r.name; Permissions = $perm }
}
$endpointPermissions = foreach ($ep in $endpoints) {
  $perm = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/pipelines/pipelinePermissions/endpoint/$($ep.id)?api-version=7.1-preview.1" -Headers $adoHeaders
  [ordered]@{ EndpointId = $ep.id; Name = $ep.name; Permissions = $perm }
}

$baseline = [ordered]@{
  CapturedAt             = [datetimeoffset]::UtcNow.ToString('o')
  TenantId               = $TenantId
  SubscriptionId         = $Subscription
  ResourceGroup          = $ResourceGroup
  Project                = [ordered]@{ Id = $project.id; Name = $project.name; Visibility = $project.visibility }
  Principals             = @($principalSnapshots)
  AzureRbac              = @($subRbac | Select-Object id, principalId, roleDefinitionId, roleDefinitionName, scope)
  AdoRepositories        = @($repos | Select-Object id, name, defaultBranch, remoteUrl)
  AdoRepositoryPerms     = @($repoPermissions)
  AdoPipelines           = @($pipelines | Select-Object id, name, folder)
  AdoEndpoints           = @($endpoints | Select-Object id, name, type, isShared)
  AdoEndpointPermissions = @($endpointPermissions)
}
$baseline | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $LabDir 'baseline-inventory.json') -Encoding utf8
```

### Path A additional capture (exact 2.2.0 repository, pipeline, schedule, and report bytes)

Run this **only for Path A** before upgrading to `3.0.0`:

```powershell
$repoObj = @($repos | Where-Object name -IEQ $AdoRepo)[0]
$pipeObj = @($pipelines | Where-Object name -IEQ $AdoPipeline)[0]
$pipeDef = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/pipelines/$($pipeObj.id)?api-version=7.1" -Headers $adoHeaders
$pipeDef | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $LabDir 'baseline-220-pipeline-definition.json') -Encoding utf8

# Clone exact 2.2.0 repo commit and retain exact generated files + SHA-256 manifest
$baselineRepoDir = Join-Path $LabDir 'baseline-220-repo'
git -c "http.extraheader=AUTHORIZATION: bearer $adoToken" clone $repoObj.remoteUrl $baselineRepoDir
$baseline220Commit = (git -C $baselineRepoDir rev-parse HEAD).Trim()

# Prove the captured baseline commit actually pins Maester 2.2.0 and has a completed baseline build
$baselineLockPath = Join-Path $baselineRepoDir 'runtime-packages.lock.json'
if (-not (Test-Path -LiteralPath $baselineLockPath)) {
  throw 'FAIL: Captured baseline repository is missing runtime-packages.lock.json.'
}
$baselineLock = Get-Content -LiteralPath $baselineLockPath -Raw | ConvertFrom-Json
$baselineMaesterPkg = @($baselineLock.packages | Where-Object { $_.name -ceq 'Maester' })[0]
if (-not $baselineMaesterPkg -or $baselineMaesterPkg.version -cne '2.2.0' -or
    $baselineMaesterPkg.sha256 -ine '8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c') {
  throw "FAIL: Captured baseline commit '$baseline220Commit' does not pin Maester 2.2.0 (found $($baselineMaesterPkg.version))."
}

$baselineBuilds = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/build/builds?definitions=$($pipeObj.id)&statusFilter=completed&api-version=7.1" -Headers $adoHeaders).value
$matchingBaselineBuild = @($baselineBuilds | Where-Object { $_.sourceVersion -ieq $baseline220Commit -and $_.result -in @('succeeded', 'failed') } | Select-Object -First 1)
if ($matchingBaselineBuild.Count -lt 1) {
  throw "FAIL: No completed baseline build was found for captured 2.2.0 commit '$baseline220Commit'."
}
$baselineTimeline = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/build/builds/$($matchingBaselineBuild[0].id)/timeline?api-version=7.1" -Headers $adoHeaders).records
foreach ($pubTask in @('Publish Maester Html Report', 'Publish Pester Test Results')) {
  $taskRec = @($baselineTimeline | Where-Object { $_.type -eq 'Task' -and $_.name -eq $pubTask })
  if ($taskRec.Count -ne 1 -or $taskRec[0].result -ine 'succeeded') {
    throw "FAIL: Baseline 2.2.0 build $($matchingBaselineBuild[0].id) did not succeed task '$pubTask'."
  }
}

$baselineFiles = Get-ChildItem -LiteralPath $baselineRepoDir -Recurse -File | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } | ForEach-Object {
  [ordered]@{
    Path   = [IO.Path]::GetRelativePath($baselineRepoDir, $_.FullName).Replace('\', '/')
    Sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
  }
}
[ordered]@{
  CommitSha        = $baseline220Commit
  BaselineBuildId  = [string]$matchingBaselineBuild[0].id
  MaesterVersion   = $baselineMaesterPkg.version
  MaesterSha256    = $baselineMaesterPkg.sha256
  RepositoryId     = $repoObj.id
  PipelineId       = $pipeObj.id
  YamlPath         = $pipeDef.configuration.path
  GeneratedFiles   = @($baselineFiles)
} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $LabDir 'baseline-220-source.json') -Encoding utf8

# Retain prior 2.2.0 storage blobs and SHA-256 digests
$storageName = (azd env get-value STORAGE_ACCOUNT_NAME -e $EnvName).Trim()
$priorBlobsDir = Join-Path $LabDir 'baseline-220-blobs'
New-Item -ItemType Directory -Path $priorBlobsDir -Force | Out-Null
az storage blob download --account-name $storageName --container-name latest --name latest.html --file (Join-Path $priorBlobsDir 'latest.html') --auth-mode login | Out-Null
$latestArchiveName = (az storage blob list --account-name $storageName --container-name archive --auth-mode login --query "sort_by([*], &properties.lastModified)[-1].name" -o tsv).Trim()
if ($latestArchiveName) {
  az storage blob download --account-name $storageName --container-name archive --name $latestArchiveName --file (Join-Path $priorBlobsDir $latestArchiveName) --auth-mode login | Out-Null
}
Get-ChildItem -LiteralPath $priorBlobsDir -File | Get-FileHash -Algorithm SHA256 | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $LabDir 'baseline-220-blob-hashes.json') -Encoding utf8
```

---

## 2. Deploy 3.0.0 and verify WIF, pipeline-scoped authorization, and exact grants

1. Choose consent mode explicitly before running `azd up -e $EnvName`:
   - Narrow lab mode (existing approved workload identity, zero Graph grant writes):
     `azd env set SKIP_GRAPH_GRANT_CHANGES true -e $EnvName`
   - Grant-changing lab mode (after reviewing `azd-permissions.json`):
     `azd env set APPROVE_GRAPH_GRANT_CHANGES true -e $EnvName`
   - Keep `MAIL_RECIPIENT` unset unless explicitly testing scoped mail (which
     also requires `MAIL_SENDER` and `APPROVE_MAIL_SEND_GRANT=true`).
2. Run `azd up -e $EnvName` from the candidate branch.
3. Run the post-deploy verification script to prove exact pipeline-scoped
   authorization (`allPipelines.authorized == false`), exact workload grants,
   and exact RBAC scopes:

```powershell
$adoToken = (az account get-access-token --subscription $Subscription --resource 499b84ac-1321-427f-aa17-267ca6975798 --query accessToken -o tsv).Trim()
$adoHeaders = @{ Authorization = "Bearer $adoToken" }
$graphToken = (az account get-access-token --tenant $TenantId --resource https://graph.microsoft.com --query accessToken -o tsv).Trim()
$graphHeaders = @{ Authorization = "Bearer $graphToken" }
$projEnc = [uri]::EscapeDataString($AdoProject)

$pipelineId = [int](azd env get-value AZDO_PIPELINE_ID -e $EnvName).Trim()
$repoId     = (azd env get-value AZDO_REPOSITORY_ID -e $EnvName).Trim()
$scId       = (azd env get-value AZDO_SERVICE_CONNECTION_ID -e $EnvName).Trim()
$spObjId    = (azd env get-value AZDO_WORKLOAD_SERVICE_PRINCIPAL_OBJECT_ID -e $EnvName).Trim()
$commitSha  = (azd env get-value AZDO_PIPELINE_COMMIT_SHA -e $EnvName).Trim()

# 1. Verify WIF service connection and repo authorize ONLY $pipelineId (allPipelines == false)
$scPerms = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/pipelines/pipelinePermissions/endpoint/$($scId)?api-version=7.1-preview.1" -Headers $adoHeaders
$repoPerms = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/pipelines/pipelinePermissions/repository/$($project.id).$($repoId)?api-version=7.1-preview.1" -Headers $adoHeaders
if ($scPerms.allPipelines.authorized -eq $true) { throw 'FAIL: WIF service connection authorizes allPipelines.' }
if (@($scPerms.pipelines | Where-Object { $_.authorized -eq $true }).Count -ne 1 -or
    @($scPerms.pipelines | Where-Object { $_.id -eq $pipelineId -and $_.authorized -eq $true }).Count -ne 1) {
  throw "FAIL: WIF service connection is not restricted exclusively to pipeline $pipelineId."
}
if ($repoPerms.allPipelines.authorized -eq $true) { throw 'FAIL: Repository authorizes allPipelines.' }
if (@($repoPerms.pipelines | Where-Object { $_.id -eq $pipelineId -and $_.authorized -eq $true }).Count -ne 1) {
  throw "FAIL: Repository does not authorize pipeline $pipelineId."
}

# 2. Capture post-deploy Graph appRoleAssignments and Azure RBAC with exact assignment IDs & scopes
$postGraph = (Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$spObjId/appRoleAssignments" -Headers $graphHeaders).value
$postRbac = az role assignment list --assignee $spObjId --all --output json | ConvertFrom-Json
[ordered]@{
  CapturedAt         = [datetimeoffset]::UtcNow.ToString('o')
  PipelineId         = $pipelineId
  CommitSha          = $commitSha
  ServiceConnection  = $scPerms
  RepositoryPerms    = $repoPerms
  GraphAssignments   = @($postGraph | Select-Object id, principalId, resourceId, appRoleId)
  WorkloadAzureRbac  = @($postRbac | Select-Object id, principalId, roleDefinitionId, roleDefinitionName, scope)
} | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $LabDir 'post-deploy-300-grants.json') -Encoding utf8
```

Confirm:
- `ReportSettings.ReadWrite.All` is **not** assigned.
- `Mail.Send` is **not** assigned unless `MAIL_RECIPIENT`, `MAIL_SENDER`, and
  `APPROVE_MAIL_SEND_GRANT=true` were explicitly supplied.
- When `IncludeAzure=false`, workload `Reader` is scoped only to the lab
  resource group; when `IncludeAzure=true`, verify `WorkloadAzureRbac` matches
  `AZURE_RBAC_SCOPES` (subscription scope by default).

---

## 3. Windows agent execution, artifact/JUnit ingestion, and private blob readback

`Setup-PostDeploy.ps1` invokes `scripts/Invoke-PipelineValidation.ps1` bound to
the exact pipeline ID, repository ID, YAML path, commit SHA, source hashes,
enabled workloads, and storage account. Independently verify the build's
downloaded `TestResults` artifact, JUnit ingestion, and private storage blobs:

```powershell
$runId = (azd env get-value AZDO_LAST_PIPELINE_RUN_ID -e $EnvName).Trim()
$storageName = (azd env get-value STORAGE_ACCOUNT_NAME -e $EnvName).Trim()

# Confirm anonymous blob access is denied (allowBlobPublicAccess == false)
$allowPublic = (az storage account show --name $storageName --resource-group $ResourceGroup --query allowBlobPublicAccess -o tsv).Trim()
if ($allowPublic -ieq 'true') { throw 'FAIL: Storage account allows public blob access.' }

# Verify ADO build sourceVersion, retain verified 3.0.0 receipt, and verify ingested JUnit test run via buildUri
$build = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/build/builds/$($runId)?api-version=7.1" -Headers $adoHeaders
if ($build.sourceVersion -ine $commitSha) { throw "FAIL: Build commit $($build.sourceVersion) != $commitSha." }
$buildUri = if ($build.uri) { [string]$build.uri } else { "vstfs:///Build/Build/$runId" }
$encodedBuildUri = [System.Uri]::EscapeDataString($buildUri)
$testRuns = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/test/runs?buildUri=$encodedBuildUri&includeRunDetails=true&api-version=7.1" -Headers $adoHeaders).value
Write-Host "Build $runId commit=$($build.sourceVersion) ingestedTestRuns=$($testRuns.Count) totalTests=$(($testRuns | Measure-Object totalTests -Sum).Sum)"

# Retain each verified 3.0.0 assessment-evidence.json receipt for post-rollback archive verification
$receipts300Dir = Join-Path $LabDir 'verified-300-receipts'
New-Item -ItemType Directory -Path $receipts300Dir -Force | Out-Null
$artifactInfo = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/build/builds/$runId/artifacts?artifactName=TestResults&api-version=7.1" -Headers $adoHeaders
$artifactZip = Join-Path $LabDir "testresults-300-$runId.zip"
$artifactExtract = Join-Path $LabDir "testresults-300-$runId"
Invoke-RestMethod -Uri $artifactInfo.resource.downloadUrl -Headers $adoHeaders -OutFile $artifactZip
Expand-Archive -LiteralPath $artifactZip -DestinationPath $artifactExtract -Force
$receiptFile = Get-ChildItem -LiteralPath $artifactExtract -Recurse -Filter 'assessment-evidence.json' | Select-Object -First 1
if (-not $receiptFile) { throw "FAIL: Verified 3.0.0 build $runId TestResults artifact is missing assessment-evidence.json." }
Copy-Item -LiteralPath $receiptFile.FullName -Destination (Join-Path $receipts300Dir "receipt-300-$runId.json") -Force
```

Verify in the downloaded `TestResults` artifact (`assessment-evidence.json`):
- Only the 6 staged accepted files exist (`assessment-evidence.json`,
  `assessment.html`, `latest.html`, `assessment.json`, `test-results.xml`,
  `maester-report-<timestamp>-<runId>.html.gz`).
- `Assessment.Outcome == "Completed"`, `Assessment.MaesterVersion == "3.0.0"`,
  `Assessment.Counts.ErrorCount == 0`, `Assessment.JunitErrors == 0`.
- `Assessment.CoreCases."MT.1068"` and `"MT.1069"` are each `"Passed"` or
  `"Failed"`.
- Every enabled workload in `Assessment.Workloads` (`Graph`, plus enabled
  `ExchangeOnline`, `SecurityCompliance`, `Teams`, `Azure`) has
  `ExecutedCount >= 1`.
- `Publication.Archive == "Published"` and `Publication.Latest == "Published"`,
  and storage blobs `archive/<ArchiveBlob>` and `latest/latest.html` match
  `Assessment.ArchiveGzipSha256` and `Assessment.ReportSha256` byte-for-byte.
- **Negative test**: In a controlled failure (e.g., revoked scope or invalid
  token), confirm `MAESTER_EVIDENCE_ACCEPTED` stays `false`, neither
  `Publish Maester Html Report` nor `Publish Pester Test Results` runs,
  `latest/latest.html` is untouched, and no `sendMail` Graph call is made.

---

## 4. Repeated run verification

Trigger a second manual run of the same pipeline without re-running `azd up`:

```powershell
$run2Result = & ./scripts/Invoke-PipelineValidation.ps1 `
  -AdoOrganization $AdoOrg `
  -AdoProject $AdoProject `
  -PipelineName $AdoPipeline `
  -ExpectedPipelineId $pipelineId `
  -ExpectedRepositoryId $repoId `
  -ExpectedYamlPath '/azure-pipelines.yml' `
  -ExpectedCommitSha $commitSha `
  -ExpectedTenantId $TenantId `
  -ExpectedClientId (azd env get-value AZDO_WORKLOAD_APP_ID -e $EnvName).Trim() `
  -ExpectedSubscriptionId $Subscription `
  -StorageAccountName $storageName `
  -SubscriptionId $Subscription `
  -TenantId $TenantId `
  -PassThru

$run2Id = [string]$run2Result.RunId
if ([string]::IsNullOrWhiteSpace($run2Id) -or $run2Id -ceq $runId) {
  throw "FAIL: Repeated 3.0.0 run did not produce a distinct build ID (Run1=$runId, Run2=$run2Id)."
}

# Retain Run 2's verified 3.0.0 receipt alongside Run 1's receipt
$artifact2Info = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/build/builds/$run2Id/artifacts?artifactName=TestResults&api-version=7.1" -Headers $adoHeaders
$artifact2Zip = Join-Path $LabDir "testresults-300-$run2Id.zip"
$artifact2Extract = Join-Path $LabDir "testresults-300-$run2Id"
Invoke-RestMethod -Uri $artifact2Info.resource.downloadUrl -Headers $adoHeaders -OutFile $artifact2Zip
Expand-Archive -LiteralPath $artifact2Zip -DestinationPath $artifact2Extract -Force
$receipt2File = Get-ChildItem -LiteralPath $artifact2Extract -Recurse -Filter 'assessment-evidence.json' | Select-Object -First 1
if (-not $receipt2File) { throw "FAIL: Repeated 3.0.0 build $run2Id TestResults artifact is missing assessment-evidence.json." }
Copy-Item -LiteralPath $receipt2File.FullName -Destination (Join-Path $receipts300Dir "receipt-300-$run2Id.json") -Force
```

Confirm:
- No duplicate Entra app roles, federated credentials, or service connections.
- Both Run 1 (`$runId`) and Run 2 (`$run2Id`) have distinct build IDs and
  retained `verified-300-receipts/receipt-300-*.json` files.
- A new `archive/maester-report-<timestamp>-<runId>.html.gz` blob is added
  while Run 1's archive blob remains intact and readable.
- `latest/latest.html` updates to Run 2's exact `ReportSha256`.

---

## 5. Exact rollback to retained 2.2.0 baseline (Path A only)

> **Prerequisite**: Only execute this section on **Path A** where Section 1
> captured `baseline-220-repo` and `baseline-220-source.json`.

```powershell
$baselineSource = Get-Content -LiteralPath (Join-Path $LabDir 'baseline-220-source.json') -Raw | ConvertFrom-Json
$rollbackDir = Join-Path $LabDir 'rollback-work'
git -c "http.extraheader=AUTHORIZATION: bearer $adoToken" clone $repoObj.remoteUrl $rollbackDir
git -C $rollbackDir checkout main

# Restore exact retained 2.2.0 file tree (removing 3.0.0-only scripts/Maester.AssessmentEvidence.psm1 and .gitattributes)
Get-ChildItem -LiteralPath $rollbackDir -Force | Where-Object Name -NE '.git' | Remove-Item -Recurse -Force
Get-ChildItem -LiteralPath (Join-Path $LabDir 'baseline-220-repo') -Force | Where-Object Name -NE '.git' | Copy-Item -Destination $rollbackDir -Recurse -Force

git -C $rollbackDir -c core.autocrlf=false add --all
git -C $rollbackDir -c user.name='maester-rollback' -c user.email='maester-rollback@local' commit -m "revert: restore retained Maester 2.2.0 baseline ($($baselineSource.CommitSha))"
$rollbackCommit = (git -C $rollbackDir rev-parse HEAD).Trim()

# Compare the ACTUAL committed Git tree at $rollbackCommit (via git archive) against baseline-220-source.json BEFORE pushing
$committedVerifyDir = Join-Path $LabDir "rollback-committed-$rollbackCommit"
New-Item -ItemType Directory -Path $committedVerifyDir -Force | Out-Null
$committedArchiveTar = Join-Path $LabDir "rollback-committed-$rollbackCommit.tar"
git -C $rollbackDir archive --format=tar --output=$committedArchiveTar $rollbackCommit
tar -xf $committedArchiveTar -C $committedVerifyDir
$committedFiles = @(Get-ChildItem -LiteralPath $committedVerifyDir -Recurse -File | ForEach-Object {
  [ordered]@{
    Path   = [IO.Path]::GetRelativePath($committedVerifyDir, $_.FullName).Replace('\', '/')
    Sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
  }
} | Sort-Object Path)
$expectedBaselineFiles = @($baselineSource.GeneratedFiles | Sort-Object Path)
if ($committedFiles.Count -ne $expectedBaselineFiles.Count) {
  throw "FAIL: Committed 2.2.0 Git tree at $rollbackCommit file count ($($committedFiles.Count)) disagreed with baseline ($($expectedBaselineFiles.Count))."
}
for ($i = 0; $i -lt $expectedBaselineFiles.Count; $i++) {
  if ($committedFiles[$i].Path -cne $expectedBaselineFiles[$i].Path -or $committedFiles[$i].Sha256 -cne $expectedBaselineFiles[$i].Sha256) {
    throw "FAIL: Committed 2.2.0 Git tree mismatch at '$($committedFiles[$i].Path)' (expected '$($expectedBaselineFiles[$i].Path)' sha=$($expectedBaselineFiles[$i].Sha256), got sha=$($committedFiles[$i].Sha256))."
  }
}

git -C $rollbackDir -c "http.extraheader=AUTHORIZATION: bearer $adoToken" push origin main

# Trigger the restored 2.2.0 pipeline at the exact $rollbackCommit and verify build readback
$runBody = @{ resources = @{ repositories = @{ self = @{ refName = 'refs/heads/main'; version = $rollbackCommit } } } } | ConvertTo-Json -Depth 6
$rbRun = Invoke-RestMethod -Method POST -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/pipelines/$($baselineSource.PipelineId)/runs?api-version=7.1" -Headers $adoHeaders -Body $runBody -ContentType 'application/json'
do {
  Start-Sleep -Seconds 20
  $rbState = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/pipelines/$($baselineSource.PipelineId)/runs/$($rbRun.id)?api-version=7.1" -Headers $adoHeaders
  Write-Host "Rollback run $($rbRun.id): state=$($rbState.state) result=$($rbState.result)"
} while ($rbState.state -ne 'completed')

$rbBuild = Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/build/builds/$($rbRun.id)?api-version=7.1" -Headers $adoHeaders
if ($rbBuild.sourceVersion -ine $rollbackCommit) { throw "FAIL: Rollback build ran commit $($rbBuild.sourceVersion), expected $rollbackCommit." }
if ($rbState.result -notin @('succeeded', 'failed')) { throw "FAIL: Rollback build ended with result $($rbState.result)." }

# Confirm NUnit test run ingested for this exact buildUri and bound to $rbBuild.id
$rbBuildUri = if ($rbBuild.uri) { [string]$rbBuild.uri } else { "vstfs:///Build/Build/$($rbRun.id)" }
$rbEncodedBuildUri = [System.Uri]::EscapeDataString($rbBuildUri)
$rbTestRuns = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/test/runs?buildUri=$rbEncodedBuildUri&includeRunDetails=true&api-version=7.1" -Headers $adoHeaders).value
$rbBoundRuns = @($rbTestRuns | Where-Object { $_.state -ieq 'Completed' -and ([string]$_.build.id -ceq [string]$rbRun.id -or [string]$_.buildConfiguration.id -ceq [string]$rbRun.id) })
if ($rbBoundRuns.Count -lt 1) { throw "FAIL: Restored 2.2.0 run $($rbRun.id) did not ingest completed NUnit test results bound to buildUri '$rbBuildUri'." }
$rbNunitFailed = ($rbBoundRuns | Measure-Object unanalyzedTests -Sum).Sum

# Require both publishers succeeded; if rollback build failed, require Run Maester to be the sole failed task
# AND require actual 2.2 findings marker/count in the runner log to match NUnit failed count (reject operational errors)
$rbTimeline = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/build/builds/$($rbRun.id)/timeline?api-version=7.1" -Headers $adoHeaders).records
$rbTasks = @($rbTimeline | Where-Object { $_.type -eq 'Task' })
foreach ($pubTask in @('Publish Maester Html Report', 'Publish Pester Test Results')) {
  $rec = @($rbTasks | Where-Object { $_.name -eq $pubTask })
  if ($rec.Count -ne 1 -or $rec[0].result -ine 'succeeded') {
    throw "FAIL: Rollback build $($rbRun.id) did not succeed task '$pubTask'."
  }
}
$unexpectedFailed = @($rbTasks | Where-Object { $_.result -ieq 'failed' -and $_.name -ne 'Run Maester' })
if ($unexpectedFailed.Count -gt 0) {
  throw "FAIL: Rollback build $($rbRun.id) had unexpected failed task(s): $(($unexpectedFailed.name) -join ', ')"
}
if ($rbState.result -eq 'failed') {
  $rbRunnerTask = @($rbTasks | Where-Object { $_.name -eq 'Run Maester' })[0]
  if (-not $rbRunnerTask -or $rbRunnerTask.result -ine 'failed' -or -not $rbRunnerTask.log -or -not $rbRunnerTask.log.url) {
    throw "FAIL: Rollback build $($rbRun.id) failed without a verifiable failed 'Run Maester' task log."
  }
  $rbRunnerLog = [string](Invoke-RestMethod -Uri $rbRunnerTask.log.url -Headers $adoHeaders)
  if ($rbRunnerLog -notmatch '(?m)AZD_MAESTER_RESULT=FINDINGS;FAILED=([1-9][0-9]*)\r?$') {
    throw "FAIL: Rollback build $($rbRun.id) failed due to an operational error (missing 2.2 findings marker AZD_MAESTER_RESULT=FINDINGS;FAILED=<N>)."
  }
  $rbMarkerFailed = [int]$Matches[1]
  if ($rbMarkerFailed -ne [int]$rbNunitFailed) {
    throw "FAIL: Rollback 2.2 findings marker count ($rbMarkerFailed) disagreed with ingested NUnit failed test count ($rbNunitFailed)."
  }
}

# Download BOTH retained 3.0.0 archive blobs (distinct BuildIds from Sections 3 & 4) and verify both exact SHA-256 hashes
$retainedReceipts = @(Get-ChildItem -LiteralPath (Join-Path $LabDir 'verified-300-receipts') -Filter 'receipt-300-*.json' -File)
if ($retainedReceipts.Count -lt 2) {
  throw "FAIL: Expected at least 2 retained 3.0.0 receipts (Run 1 and Run 2) in verified-300-receipts/, found $($retainedReceipts.Count)."
}
$distinctBuildIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$distinctArchiveBlobs = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($rf in $retainedReceipts) {
  $receipt300 = Get-Content -LiteralPath $rf.FullName -Raw | ConvertFrom-Json
  $null = $distinctBuildIds.Add([string]$receipt300.BuildId)
  $null = $distinctArchiveBlobs.Add([string]$receipt300.Publication.ArchiveBlob)
  $retained300Path = Join-Path $LabDir "retained-300-$($receipt300.Publication.ArchiveBlob)"
  az storage blob download --account-name $storageName --container-name archive --name $receipt300.Publication.ArchiveBlob --file $retained300Path --auth-mode login | Out-Null
  $retained300Sha = (Get-FileHash -LiteralPath $retained300Path -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($retained300Sha -cne $receipt300.Assessment.ArchiveGzipSha256) {
    throw "FAIL: Retained 3.0.0 archive blob '$($receipt300.Publication.ArchiveBlob)' SHA-256 '$retained300Sha' disagreed with receipt '$($receipt300.Assessment.ArchiveGzipSha256)'."
  }
}
if ($distinctBuildIds.Count -lt 2 -or $distinctArchiveBlobs.Count -lt 2) {
  throw "FAIL: Retained 3.0.0 receipts did not cover at least 2 distinct build IDs ($($distinctBuildIds.Count)) and archive blobs ($($distinctArchiveBlobs.Count))."
}
```

Confirm after rollback:
- Pipeline definition (`id`, `configuration.path`, `configuration.repository.id`,
  and schedule) matches `baseline-220-pipeline-definition.json`.
- Graph `appRoleAssignment` IDs and Azure RBAC assignments match baseline.
- Restored `2.2.0` pipeline ran on `$rollbackCommit`, loaded `Maester/2.2.0`,
  published NUnit test results + `TestResults` artifact + `latest/latest.html`
  + new `archive/*.html.gz`, and all prior `3.0.0` archive blobs remain intact.

---

## 6. Evidenced consent and resource cleanup (verifying pre-existing grants survive)

1. Run `azd down -e $EnvName --force --purge`.
2. Run the post-cleanup comparison against `baseline-inventory.json` to prove
   every environment-owned resource/grant is absent **and every pre-existing
   grant/object recorded in `baseline-inventory.json` survived untouched**:

```powershell
$baseline = Get-Content -LiteralPath (Join-Path $LabDir 'baseline-inventory.json') -Raw | ConvertFrom-Json
$rgExists = (az group exists --name $ResourceGroup -o tsv).Trim()
if ($rgExists -ieq 'true') { throw "FAIL: Disposable resource group '$ResourceGroup' still exists." }

$afterRbac = az role assignment list --subscription $Subscription --all --output json | ConvertFrom-Json
$afterRbacIds = @($afterRbac.id)
$missingPreExistingRbac = @($baseline.AzureRbac | Where-Object { $_.id -notin $afterRbacIds })
if ($missingPreExistingRbac.Count -gt 0) {
  throw "FAIL: Cleanup removed pre-existing Azure RBAC assignment(s): $(($missingPreExistingRbac.id) -join ', ')"
}

# Verify every pre-existing principal's Graph appRoleAssignments and directoryRoleAssignments survived untouched
foreach ($basePrincipal in @($baseline.Principals)) {
  if (-not $basePrincipal.ServicePrincipalObjectId) { continue }
  $spId = $basePrincipal.ServicePrincipalObjectId
  $afterGraphRoles = (Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$spId/appRoleAssignments" -Headers $graphHeaders).value
  $afterGraphRoleIds = @($afterGraphRoles.id)
  $missingGraphRoles = @($basePrincipal.GraphAppRoleAssignments | Where-Object { $_.id -notin $afterGraphRoleIds })
  if ($missingGraphRoles.Count -gt 0) {
    throw "FAIL: Cleanup removed pre-existing Graph appRoleAssignment(s) on '$($basePrincipal.DisplayName)': $(($missingGraphRoles.id) -join ', ')"
  }
  $afterDirRoles = (Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments?`$filter=principalId eq '$spId'" -Headers $graphHeaders).value
  $afterDirRoleIds = @($afterDirRoles.id)
  $missingDirRoles = @($basePrincipal.DirectoryRoleAssignments | Where-Object { $_.id -notin $afterDirRoleIds })
  if ($missingDirRoles.Count -gt 0) {
    throw "FAIL: Cleanup removed pre-existing directory role assignment(s) on '$($basePrincipal.DisplayName)': $(($missingDirRoles.id) -join ', ')"
  }
}

$baselineEndpointNames = @($baseline.AdoEndpoints.name)
$afterEndpoints = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/serviceendpoint/endpoints?api-version=7.1" -Headers $adoHeaders).value
if ($AdoScName -notin $baselineEndpointNames -and @($afterEndpoints | Where-Object name -IEQ $AdoScName).Count -gt 0) {
  throw "FAIL: Environment-created lab service connection '$AdoScName' still exists."
}
if ($AdoScName -in $baselineEndpointNames -and @($afterEndpoints | Where-Object name -IEQ $AdoScName).Count -eq 0) {
  throw "FAIL: Pre-existing service connection '$AdoScName' was unexpectedly deleted."
}

$baselinePipelineNames = @($baseline.AdoPipelines.name)
$afterPipelines = (Invoke-RestMethod -Uri "https://dev.azure.com/$AdoOrg/$projEnc/_apis/pipelines?api-version=7.1" -Headers $adoHeaders).value
if ($AdoPipeline -notin $baselinePipelineNames -and @($afterPipelines | Where-Object name -IEQ $AdoPipeline).Count -gt 0) {
  throw "FAIL: Environment-created lab pipeline '$AdoPipeline' still exists."
}
if ($AdoPipeline -in $baselinePipelineNames -and @($afterPipelines | Where-Object name -IEQ $AdoPipeline).Count -eq 0) {
  throw "FAIL: Pre-existing pipeline '$AdoPipeline' was unexpectedly deleted."
}

$afterApps = (Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=startswith(displayName,'$appPrefix')&`$select=id,appId,displayName" -Headers $graphHeaders).value
$baselineAppIds = @($baseline.Principals.AppId)
$strayApps = @($afterApps | Where-Object { $_.appId -notin $baselineAppIds })
if ($strayApps.Count -gt 0) {
  throw "FAIL: Lab workload app registration(s) still exist: $(($strayApps.appId) -join ', ')"
}
Write-Host 'Post-cleanup verification passed: environment-owned lab resources removed and pre-existing grants/resources survived untouched.'
```
