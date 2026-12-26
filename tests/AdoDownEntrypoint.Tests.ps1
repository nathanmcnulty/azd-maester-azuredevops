# Execute the unchanged production azd wrappers, shared orchestration, journal,
# infrastructure validation and finite cleanup handlers. Only provider/auth
# boundaries and the wrapper's checkout root are redirected to offline fixtures.
BeforeAll {
  $script:consumerRoot = Split-Path $PSScriptRoot -Parent
  $script:consumerScripts = Join-Path $script:consumerRoot 'scripts'
  $script:vendor = Join-Path $script:consumerScripts 'vendor/Azd.MaesterHooks'
  Import-Module (Join-Path $script:vendor 'Maester-OwnershipJournal.psm1')
  Import-Module (Join-Path $script:vendor 'Maester-InfrastructureOwnership.psm1')
  Import-Module (Join-Path $script:vendor 'Maester-PreDownCleanup.psm1')
  $script:cleanupArmTransport = & (Get-Module Maester-PreDownCleanup) {
    (Get-Command Invoke-MaesterCleanupArmRequest).ScriptBlock
  }
  Import-Module (Join-Path $script:vendor 'Maester-PreProvision.psm1')
  $script:originalAzd = (Get-Command azd -CommandType Function -ErrorAction SilentlyContinue)?.ScriptBlock
  function global:azd { throw 'Unexpected azd call outside the offline cleanup fixture.' }

  function Invoke-OfflineAdoDown {
    param([ValidateSet('PreDown','PostDown')][string]$Phase, [hashtable]$Options = @{})
    $f = $global:AdoDownFixture
    & (Join-Path $script:consumerScripts "Run-Azd$Phase.ps1") -EnvironmentName 'down-test' -TenantId $f.Binding.tenantId -SubscriptionId $f.Binding.subscriptionId -ResourceGroupName 'rg-down-test' @Options
  }
  function Get-OfflineDownJournal {
    $f = $global:AdoDownFixture
    $s = Open-MaesterOwnershipJournal -ProjectRoot $f.Root -Binding $f.Binding -RequireExisting
    try { Get-MaesterOwnershipJournal -Session $s } finally { $s.Dispose() }
  }
  function Add-OfflineDownRecord {
    param($Session, [string]$Kind, [hashtable]$Expected, [hashtable]$ExactIds, [string]$Ownership = 'Created', [hashtable]$Before, [hashtable]$After, [string]$Parent, [string]$Key, [string]$SupersedesOperationId)
    $args = @{ Session = $Session; Key = $(if ($Key) { $Key } else { "$Kind`:$([guid]::NewGuid())" }); Kind = $Kind; PlanHash = ('a' * 64); Ownership = $Ownership; Expected = $Expected }
    if ($Before) { $args.Before = $Before }; if ($After) { $args.After = $After }; if ($Parent) { $args.CoveredByOperationId = $Parent }
    if ($SupersedesOperationId) { $args.SupersedesOperationId = $SupersedesOperationId }
    $record = Start-MaesterOwnedOperation @args
    Complete-MaesterOwnedOperation -Session $Session -OperationId $record.operationId -ExactIds $ExactIds | Out-Null
    $record.operationId
  }
  function Invoke-OfflineProvisionHooks {
    $f = $global:AdoDownFixture
    $env:AZURE_ENV_NAME = 'down-test'
    function az {
      if (($args -join ' ') -cne "account get-access-token --subscription $($f.Binding.subscriptionId) --resource 499b84ac-1321-427f-aa17-267ca6975798 --query accessToken -o tsv") {
        throw 'Unexpected Azure CLI request from the offline provision hooks.'
      }
      $global:LASTEXITCODE = 0
      'synthetic-ado-token'
    }
    function azd {
      if (($args -join ' ') -cne 'env get-values --output json -e down-test') {
        throw 'Unexpected azd request from the offline provision hooks.'
      }
      $global:LASTEXITCODE = 0
      $f.Environment | ConvertTo-Json -Depth 12 -Compress
    }
    # Retain the already loaded modules' provider doubles. The optional setup
    # deliberately stops at input validation, before it can use Az.Accounts.
    function Import-Module {
      [CmdletBinding()]
      param([Parameter(Position = 0)][string]$Name, [switch]$Force)
      if ($Name -eq 'Az.Accounts' -or $Name -match '[/\\]Maester-(PreProvision|InfrastructureOwnership)[.]psm1$') { return }
      Microsoft.PowerShell.Core\Import-Module -Name $Name -Force:$Force -Global -ErrorAction Stop
    }
    Mock azd -ModuleName Maester-PreProvision { 'azd version 1.23.5' }
    Mock Test-InteractiveWizard -ModuleName Maester-PreProvision { $true }
    Mock Import-Module -ModuleName Maester-PreProvision {} -ParameterFilter { $Name -like '*Maester-SetupHelpers.psm1' }
    Mock Test-ModuleAvailable -ModuleName Maester-PreProvision { $true }
    Mock Invoke-MaesterUpWizard -ModuleName Maester-PreProvision {
      $fixture = $global:AdoDownFixture
      if ($EnvironmentName -cne 'down-test' -or (Get-Location).Path -cne $fixture.Root) {
        throw 'Unexpected wizard destination.'
      }
    }
    Mock Invoke-RestMethod {
      @{ id = $global:AdoDownFixture.Project }
    } -ParameterFilter { $Method -eq 'GET' -and "$Uri" -ceq 'https://dev.azure.com/org/_apis/projects/project?api-version=7.1' }
    Mock Invoke-RestMethod {
      @{ value = @(@{ id = $global:AdoDownFixture.Repo; name = 'repo' }) }
    } -ParameterFilter { $Method -eq 'GET' -and "$Uri" -ceq 'https://dev.azure.com/org/project/_apis/git/repositories?api-version=7.1-preview.1' }
    $f.Environment.PERMISSION_PROFILE = 'Extended'
    $f.Environment.AZDO_ORGANIZATION = 'org'
    $f.Environment.AZDO_PROJECT = 'project'
    $f.Environment.AZDO_REPOSITORY = 'repo'

    & (Join-Path $script:consumerScripts 'Run-AzdPreProvision.ps1') -TenantId $f.Binding.tenantId -SubscriptionId $f.Binding.subscriptionId
    Should -Invoke Invoke-MaesterUpWizard -ModuleName Maester-PreProvision -Times 1 -Exactly
    $receiptPath = Join-Path $f.Root '.azure/down-test/maester-infrastructure-ownership.json'
    $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
    $receipt.state | Should -BeExactly 'Created'
    $receipt.createStatus | Should -Be 201
    $receipt.externalSetupStarted | Should -BeFalse
    $f.Environment.MAESTER_INFRASTRUCTURE_OWNERSHIP_ID = $receipt.ownershipId
    $f.Environment.MAESTER_OWNED_RESOURCE_IDS = ConvertTo-Json -InputObject @($f.ResourceId, $f.LockId) -Compress
    $f.Environment.MAESTER_OWNED_LOCK_IDS = ConvertTo-Json -InputObject @($f.LockId) -Compress
    $f.LockPresent = $true

    # Real optional setup stops at its first missing selector, after postprovision records the deployment.
    { & (Join-Path $script:consumerScripts 'Run-AzdPostProvision.ps1') -EnvironmentName 'down-test' -TenantId $f.Binding.tenantId -SubscriptionId $f.Binding.subscriptionId -ResourceGroupName 'rg-down-test' } |
        Should -Throw '*AdoPipelineName*'
    $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
    $receipt.binding.environmentName | Should -BeExactly 'down-test'
    $receipt.state | Should -BeExactly 'Ready'
    $receipt.lockIds | Should -Be @($f.LockId)
    $receipt.externalSetupStarted | Should -BeFalse
  }
  function Initialize-OfflineDownReceipts {
    param([switch]$Adopted, [switch]$SharedMutation, [switch]$Draft, [switch]$PipelineScopedPermissions, [switch]$StagedPublications, [switch]$ThroughProvisionHooks)
    $f = $global:AdoDownFixture
    $f.PipelineScopedPermissions = [bool]$PipelineScopedPermissions
    $infraArgs = @{ ProjectRoot = $f.Root; EnvironmentName = 'down-test'; SolutionName = 'azure-devops'; TenantId = $f.Binding.tenantId; SubscriptionId = $f.Binding.subscriptionId; ResourceGroupName = 'rg-down-test' }
    if ($ThroughProvisionHooks) {
      Invoke-OfflineProvisionHooks
    } else {
      Initialize-MaesterInfrastructureOwnership @infraArgs | Out-Null
      $f.Environment.MAESTER_INFRASTRUCTURE_OWNERSHIP_ID = $f.Group.tags['maester-ownership-id']
      $f.Environment.MAESTER_INFRASTRUCTURE_OWNERSHIP_ID | Should -Match '^[a-f0-9-]{36}$'
      Complete-MaesterInfrastructureOwnership @infraArgs | Out-Null
    }
    Register-MaesterExternalSetupStarted @infraArgs | Out-Null
    $session = Open-MaesterOwnershipJournal -ProjectRoot $f.Root -Binding $f.Binding
    try {
      if (-not $Adopted) {
        $repo = Add-OfflineDownRecord $session AdoRepository @{ organizationId = $f.Org; projectId = $f.Project; repositoryName = 'repo' } @{ repositoryId = $f.Repo }
        $endpoint = Add-OfflineDownRecord $session AdoServiceConnection @{ organizationId = $f.Org; projectId = $f.Project; serviceConnectionName = 'connection'; tenantId = $f.Binding.tenantId; subscriptionId = $f.Binding.subscriptionId; scope = $f.Binding.resourceGroupId; isShared = $false } @{ serviceConnectionId = $f.Endpoint }
        $null = Add-OfflineDownRecord $session EntraApplication @{ purpose = 'Runtime'; displayName = 'runtime-app'; creatorPrincipalId = $f.Creator } @{ applicationObjectId = $f.App; appId = $f.Client } -After @{ redirectUris = @(); identifierUris = @(); groupMembershipClaims = 'None'; enableIdTokenIssuance = $false; enableAccessTokenIssuance = $false; signInAudience = 'AzureADMyOrg' }
        if ($Draft) {
          $f.Draft = $true
          foreach ($kind in @('Principal','Federation','Pipeline')) { $f.Present[$kind] = $false }
        } else {
        $null = Add-OfflineDownRecord $session EntraServicePrincipal @{ appId = $f.Client; creatorPrincipalId = $f.Creator } @{ servicePrincipalId = $f.Principal }
        $null = Add-OfflineDownRecord $session AdoServiceConnectionBinding @{ organizationId = $f.Org; projectId = $f.Project; serviceConnectionId = $f.Endpoint; applicationObjectId = $f.App; appId = $f.Client } @{ serviceConnectionId = $f.Endpoint } -Ownership Mutation -Parent $endpoint -Before @{ appId = ''; scope = $f.Binding.resourceGroupId; isDraft = $true; isReady = $true; issuer = $f.Issuer; subject = $f.Subject } -After @{ appId = $f.Client; scope = $f.Binding.resourceGroupId; isDraft = $false; isReady = $true; issuer = $f.Issuer; subject = $f.Subject }
        $publicationBefore = ''
        $preparation = ''
        if ($StagedPublications) {
          $publicationBefore = 'c' * 40
          $preparation = Add-OfflineDownRecord $session AdoRepositoryPublication @{ organizationId = $f.Org; projectId = $f.Project; repositoryId = $f.Repo; branch = 'refs/heads/main' } @{ repositoryId = $f.Repo; commitId = $publicationBefore } -Key "PreparationPublication:$($f.Repo):refs/heads/main" -Ownership Mutation -Parent $repo -Before @{ commitId = ''; files = @('azure-pipelines.yml') } -After @{ commitId = $publicationBefore; files = @('azure-pipelines.yml') }
        }
        $null = Add-OfflineDownRecord $session AdoPipeline @{ organizationId = $f.Org; projectId = $f.Project; repositoryId = $f.Repo; pipelineName = 'pipeline'; yamlPath = '/azure-pipelines.yml'; branch = 'refs/heads/main'; serviceConnectionId = $f.Endpoint } @{ pipelineId = '12'; pipelineRevision = '3' }
        foreach ($target in @(@{ type = 'endpoint'; id = $f.Endpoint; parent = $endpoint }, @{ type = 'repository'; id = "$($f.Project).$($f.Repo)"; parent = $repo })) {
          $expected = @{ organizationId = $f.Org; projectId = $f.Project; resourceType = $target.type; resourceId = $target.id }
          $after = @{ allPipelinesAuthorized = $true; pipelineIds = @() }
          if ($PipelineScopedPermissions) {
            $expected.pipelineId = '12'
            $after = @{ allPipelinesAuthorized = $false; pipelineIds = @('12') }
          }
          $null = Add-OfflineDownRecord $session AdoPipelineAuthorization $expected @{ resourceId = $target.id } -Ownership Mutation -Parent $target.parent -Before @{ allPipelinesAuthorized = $false; pipelineIds = @() } -After $after
        }
        $null = Add-OfflineDownRecord $session AdoRepositoryPublication @{ organizationId = $f.Org; projectId = $f.Project; repositoryId = $f.Repo; branch = 'refs/heads/main' } @{ repositoryId = $f.Repo; commitId = ('a' * 40) } -Key "Publication:$($f.Repo):refs/heads/main" -Ownership Mutation -Parent $repo -SupersedesOperationId $preparation -Before @{ commitId = $publicationBefore; files = @('azure-pipelines.yml') } -After @{ commitId = ('a' * 40); files = @('azure-pipelines.yml') }
        }
      }
      if (-not $Draft) { $null = Add-OfflineDownRecord $session FederatedIdentityCredential @{ applicationObjectId = $f.App; issuer = $f.Issuer; subject = $f.Subject; audiences = @('api://AzureADTokenExchange') } @{ federatedCredentialId = $f.Fic } }
      if ($SharedMutation) {
        $op = Add-OfflineDownRecord $session AdoPipelineAuthorization @{ organizationId = $f.Org; projectId = $f.Project; resourceType = 'endpoint'; resourceId = $f.Endpoint } @{ resourceId = $f.Endpoint } -Ownership Mutation -Before @{ allPipelinesAuthorized = $false; pipelineIds = @() } -After @{ allPipelinesAuthorized = $true; pipelineIds = @() }
      }
    } finally { $session.Dispose() }
    $f.Deletes.Clear(); $f.Reads.Clear()
  }
}
AfterAll {
  if ($null -ne $script:originalAzd) {
    Set-Item -LiteralPath function:global:azd -Value $script:originalAzd
  } else {
    Remove-Item -LiteralPath Function:\azd
  }
}

Describe 'Actual Azure DevOps down wrappers with stateful offline providers' {
  BeforeEach {
    $root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    Copy-Item -LiteralPath (Join-Path $script:consumerRoot 'infra') -Destination $root -Recurse
    $tenant = '11111111-1111-4111-8111-111111111111'; $subscription = '22222222-2222-4222-8222-222222222222'
    $group = "/subscriptions/$subscription/resourceGroups/rg-down-test"
    $global:AdoDownFixture = @{
      Root = $root; ScriptsRoot = $script:consumerScripts; Org = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; Project = '33333333-3333-4333-8333-333333333333'
      Repo = '44444444-4444-4444-8444-444444444444'; Endpoint = '55555555-5555-4555-8555-555555555555'
      Client = '66666666-6666-4666-8666-666666666666'; App = '77777777-7777-4777-8777-777777777777'; Principal = '88888888-8888-4888-8888-888888888888'
      Fic = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'; Creator = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc'
      Issuer = 'https://vstoken.dev.azure.com/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; Subject = 'sc://org/project/connection'
      Binding = @{ environmentName = 'down-test'; solutionName = 'azure-devops'; tenantId = $tenant; subscriptionId = $subscription; resourceGroupId = $group; setupClientId = '99999999-9999-4999-8999-999999999999'; organizationName = 'org'; organizationId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; projectName = 'project'; projectId = '33333333-3333-4333-8333-333333333333'; adoOrganizationUrl = 'https://dev.azure.com/org'; adoProjectId = '33333333-3333-4333-8333-333333333333' }
      Environment = @{ AZURE_ENV_NAME = 'down-test'; AZURE_TENANT_ID = $tenant; AZURE_SUBSCRIPTION_ID = $subscription; AZURE_RESOURCE_GROUP = 'rg-down-test'; AZURE_LOCATION = 'westeurope'; MAESTER_OWNED_RESOURCE_IDS = ('["' + "$group/providers/Microsoft.Storage/storageAccounts/storage" + '"]'); MAESTER_OWNED_LOCK_IDS = '[]' }
      ResourceId = "$group/providers/Microsoft.Storage/storageAccounts/storage"; LockId = "$group/providers/Microsoft.Authorization/locks/offline-retention"
      LockPresent = $false; LockDeletes = [Collections.Generic.List[string]]::new()
      Group = $null; ArmPresent = $false; Present = @{ Repository = $true; Endpoint = $true; Application = $true; Principal = $true; Federation = $true; Pipeline = $true; SetupClient = $true }
      Deletes = [Collections.Generic.List[string]]::new(); Reads = [Collections.Generic.List[string]]::new(); FailDeleteKind = ''; ForeignPipeline = $false; UnrelatedProjectPipeline = $false; ChangedRepo = $false; GraphSessions = 0; Draft = $false
      PipelineScopedPermissions = $false; EndpointAuthorizedPipelineIds = @('12'); RepositoryAuthorizedPipelineIds = @('12'); RetainDeletedPipelinePermissions = $false; CurrentCommit = ('a' * 40)
      PipelineDeleteStatus = 204; DelayPipelineAbsence = $false; RetryPauses = 0
      PipelineRevision = 3
    }
    $script:downProviderDoubles = @{}
    $script:savedAmbient = @{}
    foreach ($name in @('AZURE_ENV_NAME','AZURE_TENANT_ID','AZURE_SUBSCRIPTION_ID','AZURE_RESOURCE_GROUP','AZDO_ORGANIZATION','AZDO_PROJECT','AZDO_REPOSITORY','AZDO_PIPELINE_NAME','CI','AZD_NON_INTERACTIVE')) { $script:savedAmbient[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $null) }
    Mock Split-Path { $global:AdoDownFixture.Root } -ParameterFilter { $Parent -and [string]$Path -ceq $global:AdoDownFixture.ScriptsRoot }
    Mock Write-Host {}
    Mock Write-Host -ModuleName Maester-PreDownCleanup {}
    Mock Get-MaesterInfrastructureEnvironment -ModuleName Maester-InfrastructureOwnership { $global:AdoDownFixture.Environment }
    Mock Set-MaesterInfrastructureResourceGroup -ModuleName Maester-InfrastructureOwnership {}
    Mock Get-AzCliSubscriptionContext -ModuleName Maester-InfrastructureOwnership { @{ id = $SubscriptionId; tenantId = $TenantId; state = 'Enabled' } }
    Mock Get-AzCliSubscriptionContext -ModuleName Maester-PreDownCleanup { @{ id = $SubscriptionId; tenantId = $TenantId; state = 'Enabled' } }
    $script:downProviderDoubles['Invoke-MaesterInfrastructureArm'] = {
      param($Context, $Method, $Path, $Body)
      $f = $global:AdoDownFixture
      if ($Method -eq 'PUT') { $f.Group = @{ id = $Context.binding.resourceGroupId; tags = $Body.tags; properties = @{ provisioningState = 'Succeeded' } }; $f.ArmPresent = $true; return @{ StatusCode = 201; Value = $f.Group } }
      if ($Path -ceq "$($f.LockId)?api-version=2016-09-01") {
        if ($Method -eq 'DELETE') {
          if (-not $f.LockPresent -or -not $f.ArmPresent) { throw 'Unexpected deletion of an unobserved lock.' }
          $f.LockDeletes.Add($f.LockId)
          $f.LockPresent = $false
          return @{ StatusCode = 204; Value = $null }
        }
        if ($Method -ne 'GET') { throw 'Unexpected scoped lock mutation.' }
        if (-not $f.LockPresent) { return @{ StatusCode = 404; Value = $null } }
        return @{ StatusCode = 200; Value = @{ id = $f.LockId; properties = @{ level = 'CanNotDelete' } } }
      }
      if ($Method -ne 'GET') { throw 'Unexpected infrastructure mutation.' }
      if ($Path -like '*/resources?*') { return @{ StatusCode = 200; Value = @{ value = @(@{ id = $f.ResourceId }) } } }
      if ($Path -like '*/Microsoft.Authorization/locks?*') {
        return @{ StatusCode = 200; Value = @{ value = @(if ($f.LockPresent) { @{ id = $f.LockId; properties = @{ level = 'CanNotDelete' } } }) } }
      }
      if ($f.ArmPresent) { return @{ StatusCode = 200; Value = $f.Group } }
      @{ StatusCode = 404; Value = @{ error = @{ code = 'ResourceGroupNotFound' } } }
    }
    Mock Invoke-MaesterInfrastructureArm -ModuleName Maester-InfrastructureOwnership $script:downProviderDoubles['Invoke-MaesterInfrastructureArm']
    $script:downProviderDoubles['Invoke-MaesterCleanupArmRequest'] = {
      param($Binding, $Method, $ResourceId, $ApiVersion, $Query, [switch]$ReadAbsenceProof)
      $f = $global:AdoDownFixture
      if ($ReadAbsenceProof -and $f.ContainsKey('RawArm404')) {
        return & $f.CleanupArmTransport -Binding $Binding -Method $Method -ResourceId $ResourceId -ApiVersion $ApiVersion -Query $Query -ReadAbsenceProof:$ReadAbsenceProof
      }
      $f.Reads.Add("ARM:$ResourceId")
      if ($Method -ne 'GET') { throw 'Unexpected ARM cleanup mutation.' }
      if ($ResourceId -ceq "/subscriptions/$($f.Binding.subscriptionId)/providers/Microsoft.Authorization/roleAssignments" -and
          $Query -ceq "&`$filter=principalId%20eq%20%27$($f.Principal)%27") { return @{ StatusCode = 200; Value = @{ value = @() } } }
      if ($ResourceId -cne $f.Binding.resourceGroupId) { throw "Unexpected cleanup ARM target $ResourceId" }
      if ($f.ArmPresent) { return @{ StatusCode = 200; Value = $f.Group } }
      $response = if ($f.ContainsKey('CleanupArm404')) { $f.CleanupArm404 } else { @{ error = @{ code = 'ResourceGroupNotFound' } } }
      if ($ReadAbsenceProof) { return @{ StatusCode = 404; RawBody = (ConvertTo-Json -InputObject $response -Depth 8 -Compress) } }
      @{ StatusCode = 404; Value = $response }
    }
    Mock Invoke-MaesterCleanupArmRequest -ModuleName Maester-PreDownCleanup $script:downProviderDoubles['Invoke-MaesterCleanupArmRequest']
    $script:downProviderDoubles['Initialize-MaesterCleanupGraph'] = {
      $f = $global:AdoDownFixture; $f.GraphSessions++
      @{ clientIds = @($f.Binding.setupClientId); objectIds = @() }
    }
    Mock Initialize-MaesterCleanupGraph -ModuleName Maester-PreDownCleanup $script:downProviderDoubles['Initialize-MaesterCleanupGraph']
    Mock Test-MaesterCleanupCanPrompt -ModuleName Maester-PreDownCleanup { $true }
    Mock Read-Host -ModuleName Maester-PreDownCleanup { '' }
    Mock Start-Sleep -ModuleName Maester-PreDownCleanup {
      $f = $global:AdoDownFixture
      if (-not $f.DelayPipelineAbsence) { throw 'Unexpected retry delay; offline deletes should read absent immediately.' }
      $f.RetryPauses++
    }
    $script:downProviderDoubles['Invoke-MaesterCleanupGraphRequest'] = {
      param($Binding, $Method, $Path)
      $f = $global:AdoDownFixture; $f.Reads.Add("Graph:$Method`:$Path")
      $kind = if ($Path -like "*/federatedIdentityCredentials/$($f.Fic)*") { 'Federation' } elseif ($Path -like "/v1.0/applications/$($f.App)*" -and $Path -notlike '*/owners?*' -and $Path -notlike '*/federatedIdentityCredentials') { 'Application' } elseif ($Path -like "/v1.0/servicePrincipals/$($f.Principal)*" -and $Path -notmatch '/(owners|memberOf|ownedObjects|appRoleAssignments|appRoleAssignedTo)(\?|$)') { 'Principal' } else { '' }
      if ($kind) {
        if ($Method -eq 'DELETE') { $f.Deletes.Add($kind); if ($f.FailDeleteKind -eq $kind) { throw "Synthetic $kind delete failure" }; $f.Present[$kind] = $false; return @{ StatusCode = 204; Value = $null } }
        if (-not $f.Present[$kind]) { return @{ StatusCode = 404; Value = $null } }
        $value = switch ($kind) {
          Federation { @{ id = $f.Fic; issuer = $f.Issuer; subject = $f.Subject; audiences = @('api://AzureADTokenExchange') } }
          Application { @{ id = $f.App; appId = $f.Client; displayName = 'runtime-app'; passwordCredentials = @(); keyCredentials = @(); signInAudience = 'AzureADMyOrg'; groupMembershipClaims = $null; web = @{ redirectUris = @(); implicitGrantSettings = @{ enableIdTokenIssuance = $false; enableAccessTokenIssuance = $false } }; identifierUris = @() } }
          Principal { @{ id = $f.Principal; appId = $f.Client; appOwnerOrganizationId = $f.Binding.tenantId; passwordCredentials = @(); keyCredentials = @() } }
        }
        return @{ StatusCode = 200; Value = $value }
      }
      if ($Method -ne 'GET') { throw "Unexpected Graph mutation $Path" }
      $values = @()
      if ($Path -like '*/owners?*') { $values = @(@{ id = $f.Creator }) }
      elseif ($Path -like '*/federatedIdentityCredentials') { if ($f.Present.Federation) { $values = @(@{ id = $f.Fic }) } }
      elseif ($Path -match '^/v1[.]0/servicePrincipals[?]') { if ($f.Present.Principal) { $values = @(@{ id = $f.Principal; appId = $f.Client }) } }
      elseif ($Path -notmatch '/(memberOf|ownedObjects|appRoleAssignments|appRoleAssignedTo|oauth2PermissionGrants|roleAssignments)(\?|$)') { throw "Unexpected Graph inventory $Path" }
      @{ StatusCode = 200; Value = @{ value = $values } }
    }
    Mock Invoke-MaesterCleanupGraphRequest -ModuleName Maester-PreDownCleanup $script:downProviderDoubles['Invoke-MaesterCleanupGraphRequest']
    $script:downProviderDoubles['Invoke-MaesterCleanupAdoRequest'] = {
      param($Binding, $Method, $Path)
      $f = $global:AdoDownFixture; $f.Reads.Add("ADO:$Method`:$Path")
      if ($Binding.adoOrganizationUrl -cne 'https://dev.azure.com/org') { throw 'Wrong ADO organization transport binding.' }
      if ($Path -like '/_apis/connectionData?*') { return @{ StatusCode = 200; Value = @{ instanceId = $f.Org } } }
      if ($Path -like '/_apis/projects/*') { return @{ StatusCode = 200; Value = @{ id = $f.Project } } }
      $kind = if ($Path -match '/build/definitions/12\?') { 'Pipeline' } elseif ($Path -match '/serviceendpoint/endpoints/[^/]+\?') { 'Endpoint' } elseif ($Path -match '/git/repositories/[^/]+\?') { 'Repository' } else { '' }
      if ($kind) {
        if ($kind -ceq 'Pipeline' -and $Path -cne "/$($f.Project)/_apis/build/definitions/12?api-version=7.1") {
          throw "Unexpected pipeline definition route $Path"
        }
        if ($Method -eq 'DELETE') {
          $f.Deletes.Add($kind)
          if ($f.FailDeleteKind -eq $kind) { throw "Synthetic $kind delete failure" }
          if ($kind -cne 'Pipeline' -or -not $f.DelayPipelineAbsence) { $f.Present[$kind] = $false }
          # Model both provider outcomes explicitly: permission inventories can
          # omit the removed pipeline or retain a stale entry that must block.
          if ($kind -eq 'Pipeline' -and -not $f.RetainDeletedPipelinePermissions) {
            $f.EndpointAuthorizedPipelineIds = @($f.EndpointAuthorizedPipelineIds | Where-Object { $_ -cne '12' })
            $f.RepositoryAuthorizedPipelineIds = @($f.RepositoryAuthorizedPipelineIds | Where-Object { $_ -cne '12' })
          }
          return @{ StatusCode = $(if ($kind -ceq 'Pipeline') { $f.PipelineDeleteStatus } else { 204 }); Value = $null }
        }
        if (-not $f.Present[$kind]) { return @{ StatusCode = 404; Value = $null } }
        $value = switch ($kind) {
          Pipeline { @{ id = 12; name = 'pipeline'; revision = $f.PipelineRevision; project = @{ id = $f.Project }; repository = @{ id = $f.Repo; defaultBranch = 'refs/heads/main' }; process = @{ yamlFilename = '/azure-pipelines.yml' } } }
          Repository { @{ id = $f.Repo; name = 'repo'; project = @{ id = $f.Project } } }
          Endpoint { @{ id = $f.Endpoint; name = 'connection'; type = 'AzureRM'; url = 'https://management.azure.com/'; isShared = $false; isReady = $true; data = @{ subscriptionId = $f.Binding.subscriptionId; isDraft = $f.Draft }; authorization = @{ scheme = 'WorkloadIdentityFederation'; parameters = @{ tenantid = $f.Binding.tenantId; serviceprincipalid = $(if ($f.Draft) { '' } else { $f.Client }); scope = $f.Binding.resourceGroupId; workloadIdentityFederationIssuer = $f.Issuer; workloadIdentityFederationSubject = $f.Subject } }; serviceEndpointProjectReferences = @(@{ projectReference = @{ id = $f.Project } }) } }
        }
        return @{ StatusCode = 200; Value = $value }
      }
      if ($Method -ne 'GET') { throw "Unexpected ADO mutation $Path" }
      if ($Path -like '*/pipelinepermissions/*') {
        if ($Path -notmatch '/pipelinepermissions/(?<type>endpoint|repository)/(?<id>[0-9a-f.-]+)\?') { throw "Unexpected permission inventory path $Path" }
        $type = $Matches.type
        $id = $Matches.id
        $expectedId = if ($type -ceq 'endpoint') { $f.Endpoint } else { "$($f.Project).$($f.Repo)" }
        if ($id -cne $expectedId) { throw 'Unexpected permission inventory target.' }
        $pipelines = @()
        if ($f.PipelineScopedPermissions) {
          $ids = if ($Path -like '*/pipelinepermissions/endpoint/*') { $f.EndpointAuthorizedPipelineIds } else { $f.RepositoryAuthorizedPipelineIds }
          $pipelines = @($ids | ForEach-Object { @{ id = [int]$_; authorized = $true } })
        }
        return @{ StatusCode = 200; Value = @{ resource = @{ type = $type; id = $expectedId }; allPipelines = @{ authorized = (-not $f.Draft -and -not $f.PipelineScopedPermissions) }; pipelines = $pipelines } }
      }
      $values = @()
      if ($Path -like '*/refs?*') { if (-not $f.Draft) { $values = @(@{ name = 'refs/heads/main'; objectId = $(if ($f.ChangedRepo) { 'b' * 40 } else { $f.CurrentCommit }) }) } }
      elseif ($Path -like '*/build/definitions?*') {
        if ($f.Present.Pipeline) { $values += @{ id = 12 } }
        if ($f.ForeignPipeline -or ($f.UnrelatedProjectPipeline -and $Path -notlike '*repositoryId=*')) { $values += @{ id = 77 } }
      }
      elseif ($Path -notlike '*/pullrequests?*') { throw "Unexpected ADO inventory $Path" }
      @{ StatusCode = 200; Value = @{ value = $values } }
    }
    Mock Invoke-MaesterCleanupAdoRequest -ModuleName Maester-PreDownCleanup $script:downProviderDoubles['Invoke-MaesterCleanupAdoRequest']
    Mock Invoke-RestMethod { throw 'Network tripwire.' }
    Mock Invoke-WebRequest { throw 'Network tripwire.' }
  }
  AfterEach {
    foreach ($name in $script:savedAmbient.Keys) { [Environment]::SetEnvironmentVariable($name, $script:savedAmbient[$name]) }
    Remove-Variable AdoDownFixture -Scope Global
  }

  It 'runs real predown read-only, then exact approved postdown deletes only owned objects and is idempotent' {
    Initialize-OfflineDownReceipts
    $f = $global:AdoDownFixture
    $before = Get-OfflineDownJournal | ConvertTo-Json -Depth 30
    (Invoke-OfflineAdoDown PreDown @{ PlanOnly = $true; InteractiveConsent = $true }).ExternalDeletionAttempted | Should -BeFalse
    $f.Deletes.Count | Should -Be 0
    $f.GraphSessions | Should -Be 0
    (Get-OfflineDownJournal | ConvertTo-Json -Depth 30) | Should -BeExactly $before
    $f.ArmPresent = $false
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $plan.Entries.Count | Should -Be 10
    (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash }).Completed | Should -BeTrue
    $f.Deletes | Should -Be @('Federation','Pipeline','Endpoint','Repository','Principal','Application')
    $f.Present.SetupClient | Should -BeTrue
    @((Get-OfflineDownJournal).records | Where-Object state -ne deleted).Count | Should -Be 0
    (Invoke-OfflineAdoDown PostDown).Completed | Should -BeTrue
    $f.Deletes.Count | Should -Be 6
  }
  It 'rejects a first exact pipeline GET 404 before any external mutation' {
    Initialize-OfflineDownReceipts -PipelineScopedPermissions
    $f = $global:AdoDownFixture
    $f.ArmPresent = $false
    $f.Present.Pipeline = $false
    $f.EndpointAuthorizedPipelineIds = @()
    $f.RepositoryAuthorizedPipelineIds = @()
    $before = Get-OfflineDownJournal | ConvertTo-Json -Depth 30
    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw '*HTTP 404 without durable DELETE acknowledgement*'
    (Get-OfflineDownJournal | ConvertTo-Json -Depth 30) | Should -BeExactly $before
    $f.Deletes.Count | Should -Be 0
  }
  It 'blocks an owned pipeline with a stale exact revision before any teardown write' {
    Initialize-OfflineDownReceipts -PipelineScopedPermissions
    $f = $global:AdoDownFixture
    $f.PipelineRevision = 4
    { Invoke-OfflineAdoDown PreDown @{ PlanOnly = $true } } | Should -Throw '*pipeline revision*'
    $f.ArmPresent = $false
    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw '*pipeline revision*'
    $f.Deletes.Count | Should -Be 0
    $f.LockDeletes.Count | Should -Be 0
  }
  It 'retains unacknowledged deletion intent when the pipeline DELETE returns HTTP 404' {
    Initialize-OfflineDownReceipts -PipelineScopedPermissions
    $f = $global:AdoDownFixture
    $f.ArmPresent = $false
    $f.PipelineDeleteStatus = 404
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash } } | Should -Throw '*DELETE returned HTTP 404 without acknowledgement*'
    $pipeline = (Get-OfflineDownJournal).records.Where({ $_.kind -ceq 'AdoPipeline' })[0]
    $pipeline.state | Should -BeExactly 'deleting'
    $pipeline.Contains('deleteStatusCode') | Should -BeFalse
    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw '*deletion intent without durable DELETE acknowledgement*'
    $f.Deletes | Should -Be @('Federation','Pipeline')
  }
  It 'persists typed HTTP <_> and retries the exact absence verification without another DELETE' -ForEach @(200, 204) {
    Initialize-OfflineDownReceipts -PipelineScopedPermissions
    $f = $global:AdoDownFixture
    $f.ArmPresent = $false
    $f.PipelineDeleteStatus = $_
    $f.DelayPipelineAbsence = $true
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash } } | Should -Throw '*not confirmed absent within the bounded verification window*'
    $pipeline = (Get-OfflineDownJournal).records.Where({ $_.kind -ceq 'AdoPipeline' })[0]
    $pipeline.state | Should -BeExactly 'deleting'
    $pipeline.deleteStatusCode | Should -Be $_
    ($pipeline.deleteStatusCode -is [int] -or $pipeline.deleteStatusCode -is [long]) | Should -BeTrue
    $f.RetryPauses | Should -Be 5
    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw '*acknowledged Azure DevOps pipeline DELETE*not yet verified absent*'
    $f.Deletes | Should -Be @('Federation','Pipeline')
    $f.Present.Pipeline = $false
    $f.DelayPipelineAbsence = $false
    $retry = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $retry.PlanHash | Should -Not -BeExactly $plan.PlanHash
    $retry.Entries.Where({ $_.kind -ceq 'AdoPipeline' })[0].action | Should -BeExactly 'AlreadyAbsent'
    (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $retry.PlanHash }).Completed | Should -BeTrue
    $pipeline = (Get-OfflineDownJournal).records.Where({ $_.kind -ceq 'AdoPipeline' })[0]
    $pipeline.state | Should -BeExactly 'deleted'
    $pipeline.deleteStatusCode | Should -Be $_
    $f.Deletes | Should -Be @('Federation','Pipeline','Endpoint','Repository','Principal','Application')
    (Invoke-OfflineAdoDown PostDown).DeletedOperationCount | Should -Be 0
  }
  It 'runs real create and postprovision, unlocks only the exact owned lock, and retries partial postdown' {
    $f = $global:AdoDownFixture
    Initialize-OfflineDownReceipts -ThroughProvisionHooks -PipelineScopedPermissions
    $preview = Invoke-OfflineAdoDown PreDown @{ PlanOnly = $true }
    $preview.SafeToDelete | Should -BeFalse
    $preview.PresentOwnedLockIds | Should -Be @($f.LockId)
    { Invoke-OfflineAdoDown PreDown @{ ApprovedUnlockPlanHash = ('0' * 64) } } | Should -Throw '*stale*'
    $f.LockDeletes.Count | Should -Be 0
    (Invoke-OfflineAdoDown PreDown @{ ApprovedUnlockPlanHash = $preview.UnlockPlanHash }).SafeToDelete | Should -BeTrue
    $f.LockDeletes | Should -Be @($f.LockId)

    # The subsequent azd deletion is cancelled. The exact lock is gone, Azure and external objects remain.
    $f.ArmPresent | Should -BeTrue
    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw '*still exists*'
    $f.GraphSessions | Should -Be 0
    $f.Deletes.Count | Should -Be 0
    (Invoke-OfflineAdoDown PreDown).SafeToDelete | Should -BeTrue
    $f.LockDeletes.Count | Should -Be 1

    # A later azd deletion succeeds. Fail one external delete and require a fresh exact plan.
    $f.ArmPresent = $false
    $first = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $f.FailDeleteKind = 'Endpoint'
    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $first.PlanHash } } | Should -Throw '*external cleanup is incomplete*'
    (Get-OfflineDownJournal).records.Where({ $_.kind -eq 'AdoServiceConnection' }).state | Should -BeExactly 'deleting'
    $f.FailDeleteKind = ''
    $retry = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $retry.PlanHash | Should -Not -BeExactly $first.PlanHash
    (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $retry.PlanHash }).Completed | Should -BeTrue
    $f.Deletes | Should -Be @('Federation','Pipeline','Endpoint','Endpoint','Repository','Principal','Application')
    $f.Present.SetupClient | Should -BeTrue
    @((Get-OfflineDownJournal).records | Where-Object state -ne deleted).Count | Should -Be 0
    (Invoke-OfflineAdoDown PostDown).Completed | Should -BeTrue
    $f.Deletes.Count | Should -Be 7
  }
  It 'stops an interactive predown request in CI before lock or cleanup changes' {
    Initialize-OfflineDownReceipts
    $f = $global:AdoDownFixture
    $readsBefore = $f.Reads.Count
    $savedCi = [Environment]::GetEnvironmentVariable('CI')
    try {
      [Environment]::SetEnvironmentVariable('CI', 'true')
      { Invoke-OfflineAdoDown PreDown @{ InteractiveConsent = $true } } | Should -Throw '*this process cannot prompt*Down stopped before changing owned locks or Azure resources*'
    } finally { [Environment]::SetEnvironmentVariable('CI', $savedCi) }
    $f.Deletes.Count | Should -Be 0
    $f.GraphSessions | Should -Be 0
    $f.Reads.Count | Should -Be $readsBefore
  }
  It 'refuses direct postdown while Azure still exists before Graph authentication or delete' {
    Initialize-OfflineDownReceipts
    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = ('a' * 64) } } | Should -Throw '*still exists*'
    $global:AdoDownFixture.Deletes.Count | Should -Be 0
    $global:AdoDownFixture.GraphSessions | Should -Be 0
  }
  It 'cleans an interrupted first bootstrap stage with an unchanged unbound ready draft endpoint' {
    Initialize-OfflineDownReceipts -Draft
    $f = $global:AdoDownFixture; $f.ArmPresent = $false
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $plan.Entries.Count | Should -Be 3
    (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash }).Completed | Should -BeTrue
    $f.Deletes | Should -Be @('Endpoint','Repository','Application')
    $f.Present.SetupClient | Should -BeTrue
  }
  It 'blocks both actual wrappers when an external-setup marker survives a missing setup journal' {
    Initialize-OfflineDownReceipts -Adopted
    $f = $global:AdoDownFixture
    Remove-Item -LiteralPath (Join-Path $f.Root '.azure/down-test/maester-setup-ownership.json')
    { Invoke-OfflineAdoDown PreDown } | Should -Throw '*ownership journal is missing*'
    $f.ArmPresent = $false
    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw '*ownership journal is missing*'
    $f.Deletes.Count | Should -Be 0
    $f.GraphSessions | Should -Be 0
  }
  It 'preserves all remote state for omitted approval, default-No cancellation and stale approval' {
    Initialize-OfflineDownReceipts
    $f = $global:AdoDownFixture; $f.ArmPresent = $false
    { Invoke-OfflineAdoDown PostDown } | Should -Throw '*Explicit cleanup approval*'
    { Invoke-OfflineAdoDown PostDown @{ InteractiveConsent = $true; AllowInteractiveGraphLogin = $true } } | Should -Throw '*not approved*'
    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = ('0' * 64) } } | Should -Throw '*hash is stale*'
    $f.Deletes.Count | Should -Be 0
    @((Get-OfflineDownJournal).records | Where-Object state -ne applied).Count | Should -Be 0
  }
  It 'preserves adopted parents and their existing all-pipeline permission while deleting only a new owned FIC' {
    Initialize-OfflineDownReceipts -Adopted -ThroughProvisionHooks
    $f = $global:AdoDownFixture
    $preview = Invoke-OfflineAdoDown PreDown @{ PlanOnly = $true }
    (Invoke-OfflineAdoDown PreDown @{ ApprovedUnlockPlanHash = $preview.UnlockPlanHash }).SafeToDelete | Should -BeTrue
    $f.LockDeletes | Should -Be @($f.LockId)
    $f.ArmPresent = $false
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash }).Completed | Should -BeTrue
    $f.Deletes | Should -Be @('Federation')
    foreach ($kind in @('Repository','Endpoint','Application','Principal','Pipeline','SetupClient')) { $f.Present[$kind] | Should -BeTrue }
  }
  It 'blocks adopted shared authorization mutations instead of silently claiming restoration' {
    Initialize-OfflineDownReceipts -Adopted -SharedMutation
    { Invoke-OfflineAdoDown PreDown } | Should -Throw '*shared mutation*'
    $global:AdoDownFixture.ArmPresent = $false
    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = ('a' * 64) } } | Should -Throw '*shared mutation*'
    $global:AdoDownFixture.Deletes.Count | Should -Be 0
  }
  It 'connects the real publisher to adopted inverse and down with <_>' -ForEach @('acknowledged','lost acknowledgement','wrong readback','unavailable readback','wrong ref','ambiguous readback','seeded loss') {
    $outcome = $_
    Mock Split-Path { [IO.Path]::GetDirectoryName([string]$Path) } -ParameterFilter { $Parent -and [string]$Path -like '*maester-ado-*' }
    Initialize-OfflineDownReceipts -Adopted
    $f = $global:AdoDownFixture
    $f.ArmPresent = $false
    $remote = Join-Path $f.Root 'publisher.git'
    $exe = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    & $exe init --bare --quiet -b main $remote
    $LASTEXITCODE | Should -Be 0
    $prior = ''
    if ($outcome -eq 'seeded loss') {
      $work = Join-Path $f.Root 'seed'
      & $exe init -q -b main $work
      Set-Content (Join-Path $work 'azure-pipelines.yml') 'previous'
      & $exe -C $work add -A
      & $exe -C $work -c user.name=fixture -c user.email=fixture@local commit -q -m initial
      & $exe -C $work push --quiet $remote main
      $LASTEXITCODE | Should -Be 0
      $prior = & $exe -C $remote rev-parse refs/heads/main
    }
    $calls = [Collections.Generic.List[string]]::new()
    function git {
      if ('clone' -in $args -or 'ls-remote' -in $args) {
        if ($args[-2] -cne "https://dev.azure.com/org/$($f.Project)/_git/$($f.Repo)") { throw 'Unexpected Git target.' }
        $args[-2] = $remote
      }
      if ('push' -in $args) { $calls.Add('push') }
      if ('ls-remote' -in $args) {
        $calls.Add('read')
        if ($outcome -eq 'wrong readback') { $global:LASTEXITCODE=0; return (('b' * 40) + "`trefs/heads/main") }
        if ($outcome -eq 'unavailable readback') { $global:LASTEXITCODE=128; return }
      }
      $output = & $exe -c protocol.allow=never -c protocol.file.allow=always @args
      if ('ls-remote' -in $args -and $outcome -eq 'wrong ref') { return ($output -creplace '/main$', '/Main') }
      if ('ls-remote' -in $args -and $outcome -eq 'ambiguous readback') { return @($output, $output) }
      $output
      if ('push' -in $args -and $outcome -in 'lost acknowledgement','seeded loss' -and $LASTEXITCODE -eq 0) { $global:LASTEXITCODE=1 }
    }
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:consumerScripts 'Setup-PostDeploy.ps1'),[ref]$null,[ref]$null)
    foreach ($name in 'Assert-AdoPublicationResolved','Push-RepositoryFiles','Remove-DirectoryQuiet') {
      $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $name},$true)
      $fn | Should -Not -BeNullOrEmpty
      . ([scriptblock]::Create($fn.Extent.Text))
    }
    Import-Module (Join-Path $script:consumerScripts 'publication/Maester-AdoPublicationReversion.psm1')
    $session = Open-MaesterOwnershipJournal -ProjectRoot $f.Root -Binding $f.Binding -RequireExisting
    try {
      $target = @{organizationId=$f.Org; projectId=$f.Project; repositoryId=$f.Repo; branch='refs/heads/main'}
      $publish = @{
        RepositoryUrl='https://dev.azure.com/org/project/_git/repo'; Branch='main'; BearerToken='synthetic'; OwnershipSession=$session
        Files=@(@{Path='azure-pipelines.yml';Content='fixture'})
        PublicationOwnership=@{Kind='AdoRepositoryPublication';Key='Publication:repo:main';Ownership='Mutation';PlanHash='a' * 64;Expected=$target}
      }
      if ($outcome -eq 'acknowledged') {
        $result = Push-RepositoryFiles @publish
        $result.Pushed | Should -BeTrue
      } else {
        { Push-RepositoryFiles @publish -ExpectedBranchObjectId $prior } | Should -Throw '*unresolved*'
      }
      $tip = & $exe -C $remote rev-parse refs/heads/main
      $record = (Get-MaesterOwnershipJournal $session).records | Where-Object kind -eq AdoRepositoryPublication
      $record.after.commitId | Should -BeExactly $tip
      if ($prior) {
        $record.before.commitId | Should -BeExactly $prior
        $record.before.files[0].blobId | Should -BeExactly (& $exe -C $remote rev-parse "${prior}:azure-pipelines.yml")
      }
      $op = @{ Session=$session; OperationId=$record.operationId; Remote=$remote; OfflineFixture=$true }
      if ($outcome -eq 'acknowledged') {
        $calls | Should -Be @('push','read')
        $record.state | Should -BeExactly 'applied'
        $record.exactIds.commitId | Should -BeExactly $tip
        $plan = Invoke-MaesterAdoPublicationReversion @op
        $inverse = Invoke-MaesterAdoPublicationReversion @op -Apply -ExpectedTip $tip -ApprovedPlanHash $plan.planHash
        $inverse.state | Should -BeExactly 'Reverted'
        (& $exe -C $remote rev-parse 'refs/heads/main^') | Should -BeExactly $tip
        (& $exe -C $remote ls-tree --name-only refs/heads/main) | Should -BeNullOrEmpty
      } else {
        $record.state | Should -BeExactly 'pending'
        $record.exactIds.Count | Should -Be 0
        $digest = (Get-FileHash $session.JournalPath).Hash
        { Push-RepositoryFiles @publish -ExpectedBranchObjectId $tip } | Should -Throw '*prior publication outcome is unresolved*'
        @($calls | Where-Object { $_ -eq 'push' }).Count | Should -Be 1
        (Get-MaesterAdoPublicationObservation @op).state | Should -BeExactly 'VerifiedIntendedTip'
        { Invoke-MaesterAdoPublicationReversion @op } | Should -Throw '*acknowledged*'
        (Get-FileHash $session.JournalPath).Hash | Should -BeExactly $digest
      }
    } finally { $session.Dispose() }
    if ($outcome -eq 'acknowledged') {
      $down = Invoke-OfflineAdoDown PostDown @{ PlanOnly=$true }
      (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash=$down.PlanHash }).Completed | Should -BeTrue
      $f.Deletes | Should -Be @('Federation')
    } else {
      foreach ($phase in 'PreDown','PostDown') {
        { Invoke-OfflineAdoDown $phase @{ PlanOnly=$true } } | Should -Throw '*pending*'
      }
      $f.Deletes.Count | Should -Be 0
      $f.LockDeletes.Count | Should -Be 0
    }
    $f.Present.Repository | Should -BeTrue
    $f.Present.Endpoint | Should -BeTrue
  }

  It 'rechecks an uncertain adopted publication inverse before down when later work is <Work>' -ForEach @(
    @{ Work = 'unrelated'; BlocksDown = $false }
    @{ Work = 'published content reintroduced'; BlocksDown = $true }
    @{ Work = 'published path changed then restored'; BlocksDown = $true }
    @{ Work = 'an unrelated merge'; BlocksDown = $false }
    @{ Work = 'merge-only reintroduction and restoration'; BlocksDown = $true }
  ) {
    Initialize-OfflineDownReceipts -Adopted
    $f = $global:AdoDownFixture
    $f.ArmPresent = $false
    $work = (New-Item -ItemType Directory (Join-Path $f.Root 'work')).FullName
    $remote = Join-Path $f.Root 'remote.git'
    function Invoke-PublicationFixtureGit {
      $output = & git -C $work -c user.name=fixture -c user.email=fixture@local @args
      if ($LASTEXITCODE -ne 0) { throw "Fixture Git failed: $($args[0])." }
      $output
    }
    Invoke-PublicationFixtureGit init --bare --quiet -b main $remote
    Invoke-PublicationFixtureGit init --quiet -b main
    $publishedPath = Join-Path $work 'azure-pipelines.yml'
    Set-Content $publishedPath 'synthetic publication'
    Invoke-PublicationFixtureGit add azure-pipelines.yml
    Invoke-PublicationFixtureGit commit --quiet -m publication
    $published = Invoke-PublicationFixtureGit rev-parse HEAD
    Invoke-PublicationFixtureGit push --quiet $remote main
    $modulePath = Join-Path $script:consumerScripts 'publication/Maester-AdoPublicationReversion.psm1'
    Import-Module $modulePath
    $session = Open-MaesterOwnershipJournal -ProjectRoot $f.Root -Binding $f.Binding -RequireExisting
    try {
      $snapshot = @{ commitId = ''; files = @('azure-pipelines.yml') }
      $after = @{ commitId = $published; files = @('azure-pipelines.yml') }
      $expected = @{ organizationId = $f.Org; projectId = $f.Project; repositoryId = $f.Repo; branch = 'refs/heads/main' }
      $operation = Add-OfflineDownRecord $session AdoRepositoryPublication $expected @{ repositoryId = $f.Repo; commitId = $published } -Ownership Mutation -Before $snapshot -After $after
      $revert = @{ OperationId = $operation; Remote = $remote; OfflineFixture = $true }
      $plan = Invoke-MaesterAdoPublicationReversion @revert -Session $session
      $revert.Apply = $true
      $revert.ExpectedTip = $published
      $revert.ApprovedPlanHash = $plan.planHash
      $f.FailPublicationCheckpoint = $true
      Mock Set-MaesterOwnedOperationState -ModuleName Maester-AdoPublicationReversion {
        if ($State -ceq 'deleted' -and $global:AdoDownFixture.FailPublicationCheckpoint) {
          $global:AdoDownFixture.FailPublicationCheckpoint = $false
          throw 'simulated lost terminal checkpoint'
        }
        $command = (Get-Module Maester-OwnershipJournal).ExportedCommands['Set-MaesterOwnedOperationState']
        & $command -Session $Session -OperationId $OperationId -State $State
      }
      { Invoke-MaesterAdoPublicationReversion @revert -Session $session } | Should -Throw '*simulated lost terminal checkpoint*'
    } finally { $session.Dispose() }

    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw '*shared mutation*'
    $f.Deletes.Count | Should -Be 0
    Invoke-PublicationFixtureGit pull --quiet --ff-only $remote main
    $inverse = Invoke-PublicationFixtureGit rev-parse HEAD
    $inverse | Should -Not -BeExactly $published
    Set-Content (Join-Path $work 'notes.txt') 'unrelated later work'
    if ($BlocksDown -and $Work -cne 'merge-only reintroduction and restoration') {
      Set-Content $publishedPath 'synthetic publication'
    }
    Invoke-PublicationFixtureGit add -A
    Invoke-PublicationFixtureGit commit --quiet -m 'later work'
    if ($Work -ceq 'published path changed then restored') {
      Invoke-PublicationFixtureGit rm --quiet azure-pipelines.yml
      Invoke-PublicationFixtureGit commit --quiet -m 'restore inverse bytes'
    }
    if ($Work -ceq 'an unrelated merge' -or $Work -ceq 'merge-only reintroduction and restoration') {
      if ($BlocksDown) {
        # The side commit inherits publication content; only the merge restores it.
        Invoke-PublicationFixtureGit switch --quiet -c from-publication $published
        Set-Content (Join-Path $work 'side-before.txt') 'unrelated side work before inverse'
        Invoke-PublicationFixtureGit add side-before.txt
        Invoke-PublicationFixtureGit commit --quiet -m 'side work from publication'
        Invoke-PublicationFixtureGit switch --quiet main
        Invoke-PublicationFixtureGit merge --quiet --no-commit --no-ff from-publication
        Invoke-PublicationFixtureGit checkout from-publication -- azure-pipelines.yml
        Invoke-PublicationFixtureGit commit --quiet -m 'merge retaining publication file'
      }
      Invoke-PublicationFixtureGit switch --quiet -c from-inverse $inverse
      Set-Content (Join-Path $work 'side-after.txt') 'unrelated side work after inverse'
      Invoke-PublicationFixtureGit add side-after.txt
      Invoke-PublicationFixtureGit commit --quiet -m 'side work from inverse'
      Invoke-PublicationFixtureGit switch --quiet main
      Invoke-PublicationFixtureGit merge --quiet --no-commit --no-ff from-inverse
      if ($BlocksDown) { Invoke-PublicationFixtureGit rm --quiet azure-pipelines.yml }
      Invoke-PublicationFixtureGit commit --quiet -m 'merge retaining inverse file state'
      Test-Path -LiteralPath $publishedPath | Should -BeFalse
    }
    Invoke-PublicationFixtureGit push --quiet $remote main
    $tip = Invoke-PublicationFixtureGit rev-parse HEAD
    $session = Open-MaesterOwnershipJournal -ProjectRoot $f.Root -Binding $f.Binding -RequireExisting
    try {
      if ($BlocksDown) {
        { Invoke-MaesterAdoPublicationReversion @revert -Session $session } | Should -Throw '*current ref changed a publication path after the recorded inverse*'
      } else {
        $result = Invoke-MaesterAdoPublicationReversion @revert -Session $session
        $result.currentTip | Should -BeExactly $tip
        $result.revertedCommit | Should -BeExactly $inverse
        (Invoke-MaesterAdoPublicationReversion @revert -Session $session).revertedCommit | Should -BeExactly $inverse
      }
    } finally { $session.Dispose() }

    (Invoke-PublicationFixtureGit ls-remote $remote refs/heads/main).Split("`t")[0] | Should -BeExactly $tip
    $state = ((Get-OfflineDownJournal).records | Where-Object operationId -CEQ $operation).state
    if ($BlocksDown) {
      $state | Should -BeExactly 'deleting'
      { Invoke-OfflineAdoDown PreDown @{ PlanOnly = $true } } | Should -Throw '*shared mutation*'
      { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw '*shared mutation*'
      $f.Deletes.Count | Should -Be 0
    } else {
      $state | Should -BeExactly 'deleted'
      $downPlan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
      (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $downPlan.PlanHash }).Completed | Should -BeTrue
      $f.Deletes | Should -Be @('Federation')
    }
    $f.Present.Repository | Should -BeTrue
    $f.Present.Endpoint | Should -BeTrue
    $f.Present.Pipeline | Should -BeTrue
  }
  It 'cleans exact owned pipeline permissions on owned parents despite unrelated project pipelines' {
    Initialize-OfflineDownReceipts -PipelineScopedPermissions
    $f = $global:AdoDownFixture; $f.UnrelatedProjectPipeline = $true
    (Invoke-OfflineAdoDown PreDown).ExternalDeletionAttempted | Should -BeFalse
    $f.Deletes.Count | Should -Be 0
    $f.ArmPresent = $false
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $permissions = @((Get-OfflineDownJournal).records | Where-Object kind -eq AdoPipelineAuthorization)
    $permissions.Count | Should -Be 2
    foreach ($permission in $permissions) {
      $permission.expected.pipelineId | Should -BeExactly '12'
      $permission.after.allPipelinesAuthorized | Should -BeFalse
      $permission.after.pipelineIds | Should -Be @('12')
    }
    (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash }).Completed | Should -BeTrue
    $f.Deletes | Should -Be @('Federation','Pipeline','Endpoint','Repository','Principal','Application')
    $f.UnrelatedProjectPipeline | Should -BeTrue
    @($f.Reads | Where-Object { $_ -like 'ADO:GET:*/build/definitions?api-version=*' }).Count | Should -Be 0
    @((Get-OfflineDownJournal).records | Where-Object state -ne deleted).Count | Should -Be 0
  }
  It 'blocks foreign authorized pipeline IDs on an owned <_> before deleting anything' -ForEach @('endpoint','repository') {
    Initialize-OfflineDownReceipts -PipelineScopedPermissions
    $f = $global:AdoDownFixture; $f.ArmPresent = $false; $f.UnrelatedProjectPipeline = $true
    if ($_ -eq 'endpoint') { $f.EndpointAuthorizedPipelineIds += '77' } else { $f.RepositoryAuthorizedPipelineIds += '77' }
    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw "*unrecorded $_-authorized pipeline '77'*"
    $f.Deletes.Count | Should -Be 0
    @((Get-OfflineDownJournal).records | Where-Object state -ne applied).Count | Should -Be 0
  }
  It 'retains owned parents and permission receipts if a deleted pipeline remains in permission inventories' {
    Initialize-OfflineDownReceipts -PipelineScopedPermissions
    $f = $global:AdoDownFixture; $f.ArmPresent = $false; $f.RetainDeletedPipelinePermissions = $true
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash } } | Should -Throw "*unrecorded endpoint-authorized pipeline '12'*"
    $f.Deletes | Should -Be @('Federation','Pipeline')
    $f.Present.Endpoint | Should -BeTrue
    $f.Present.Repository | Should -BeTrue
    $records = (Get-OfflineDownJournal).records
    ($records | Where-Object kind -eq AdoPipeline).state | Should -BeExactly deleted
    @($records | Where-Object { $_.kind -eq 'AdoPipelineAuthorization' -and $_.state -eq 'applied' }).Count | Should -Be 2
  }
  It 'retains preparation and final publication receipts and cleans their owned repository at the terminal commit' {
    Initialize-OfflineDownReceipts -PipelineScopedPermissions -StagedPublications
    $f = $global:AdoDownFixture; $f.ArmPresent = $false
    $publications = @((Get-OfflineDownJournal).records | Where-Object kind -eq AdoRepositoryPublication)
    $publications.Count | Should -Be 2
    $preparation = $publications | Where-Object key -like 'PreparationPublication:*'
    $scheduled = $publications | Where-Object key -like 'Publication:*'
    $preparation.after.commitId | Should -BeExactly ('c' * 40)
    $preparation.exactIds.commitId | Should -BeExactly ('c' * 40)
    $scheduled.before.commitId | Should -BeExactly $preparation.after.commitId
    $scheduled.after.commitId | Should -BeExactly ('a' * 40)
    $scheduled.exactIds.commitId | Should -BeExactly ('a' * 40)
    $scheduled.supersedesOperationId | Should -BeExactly $preparation.operationId
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    @($plan.Entries | Where-Object kind -eq AdoRepositoryPublication).Count | Should -Be 2
    @((Get-OfflineDownJournal).records | Where-Object { $_.kind -eq 'AdoRepositoryPublication' -and $_.state -eq 'applied' }).Count | Should -Be 2
    (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash }).Completed | Should -BeTrue
    $f.Deletes | Should -Be @('Federation','Pipeline','Endpoint','Repository','Principal','Application')
    @((Get-OfflineDownJournal).records | Where-Object { $_.kind -eq 'AdoRepositoryPublication' -and $_.state -eq 'deleted' }).Count | Should -Be 2
  }
  It 'preserves an owned repository when its linked publication branch is at a <_> commit' -ForEach @('foreign','superseded') {
    Initialize-OfflineDownReceipts -PipelineScopedPermissions -StagedPublications
    $f = $global:AdoDownFixture; $f.ArmPresent = $false
    $f.CurrentCommit = if ($_ -eq 'foreign') { 'b' * 40 } else { 'c' * 40 }
    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw '*preserving user work*'
    $f.Deletes.Count | Should -Be 0
    $f.Present.Repository | Should -BeTrue
    @((Get-OfflineDownJournal).records | Where-Object { $_.kind -eq 'AdoRepositoryPublication' -and $_.state -eq 'applied' }).Count | Should -Be 2
  }
  It 'returns exit 1 with a retained checkpoint and exit 0 after a fresh approved retry of registered postdown' {
    Initialize-OfflineDownReceipts
    $f = $global:AdoDownFixture
    $f.ArmPresent = $false
    Copy-Item -LiteralPath $script:consumerScripts -Destination $f.Root -Recurse
    $registeredHook = [regex]::Match(
      (Get-Content -LiteralPath (Join-Path $script:consumerRoot 'azure.yaml') -Raw),
      '(?m)^  postdown:\r?\n    shell: pwsh\r?\n    run: (?<command>[^\r\n]+)\r?\n    interactive: true\r?\n    continueOnError: false\r?$')
    $registeredHook.Success | Should -BeTrue
    $registeredHook.Groups['command'].Value | Should -BeExactly './scripts/Run-AzdPostDown.ps1 -InteractiveConsent'
    $statePath = Join-Path $f.Root 'offline-postdown-state.xml'
    $doublesPath = Join-Path $f.Root 'offline-postdown-doubles.xml'
    $definitions = @{}
    foreach ($entry in $script:downProviderDoubles.GetEnumerator()) { $definitions[$entry.Key] = $entry.Value.ToString() }
    $definitions | Export-Clixml -LiteralPath $doublesPath

    function Invoke-PostDownProcessFixture {
      param([string]$ApprovedPlanHash, [switch]$PlanOnly)

      $f | Export-Clixml -Depth 20 -LiteralPath $statePath
      $childArguments = @('-NoProfile', '-NonInteractive', '-File', (Join-Path $PSScriptRoot 'fixtures/Invoke-AdoPostDownProcessFixture.ps1'),
        '-ProjectRoot', $f.Root, '-RegisteredCommand', $registeredHook.Groups['command'].Value)
      if ($PlanOnly) { $childArguments += '-PlanOnly' }
      else { $childArguments += @('-ApprovedPlanHash', $ApprovedPlanHash) }
      $output = @(& (Join-Path $PSHOME ('pwsh' + $(if ($IsWindows) { '.exe' }))) @childArguments 2>&1)
      $code = $LASTEXITCODE
      $saved = Import-Clixml -LiteralPath $statePath
      foreach ($key in 'Present','Deletes','Reads','GraphSessions','EndpointAuthorizedPipelineIds','RepositoryAuthorizedPipelineIds') {
        $f[$key] = $saved[$key]
      }
      [pscustomobject]@{ Code = $code; Output = ($output -join "`n") }
    }

    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $f.FailDeleteKind = 'Endpoint'
    $failed = Invoke-PostDownProcessFixture -ApprovedPlanHash $plan.PlanHash
    $failed.Code | Should -Be 1 -Because $failed.Output
    $failed.Output | Should -Match 'external cleanup is incomplete'
    $failed.Output | Should -Match 'Synthetic\s+Endpoint\s+delete\s+failure'
    $records = (Get-OfflineDownJournal).records
    $pipeline = $records | Where-Object kind -eq AdoPipeline
    $pipeline.state | Should -BeExactly deleted
    $pipeline.deleteStatusCode | Should -Be 204
    ($records | Where-Object kind -eq AdoServiceConnection).state | Should -BeExactly deleting
    $f.Deletes | Should -Be @('Federation','Pipeline','Endpoint')

    $f.FailDeleteKind = ''
    $preview = Invoke-PostDownProcessFixture -PlanOnly
    $preview.Code | Should -Be 0 -Because $preview.Output
    $f.Deletes | Should -Be @('Federation','Pipeline','Endpoint')
    $retryHash = ([regex]::Match($preview.Output, '(?m)^OFFLINE_PLAN_HASH=([a-f0-9]{64})\r?$')).Groups[1].Value
    $retryHash | Should -Match '^[a-f0-9]{64}$'
    $retryHash | Should -Not -BeExactly $plan.PlanHash
    $retry = Invoke-PostDownProcessFixture -ApprovedPlanHash $retryHash
    $retry.Code | Should -Be 0 -Because $retry.Output
    $retry.Output | Should -Match 'OFFLINE_COMPLETED=True'
    @($f.Deletes | Where-Object { $_ -ceq 'Pipeline' }).Count | Should -Be 1
    @($f.Deletes | Where-Object { $_ -ceq 'Federation' }).Count | Should -Be 1
    @($f.Deletes | Where-Object { $_ -ceq 'Endpoint' }).Count | Should -Be 2
    @((Get-OfflineDownJournal).records | Where-Object state -ne deleted).Count | Should -Be 0
    $deleteCount = $f.Deletes.Count
    $repeat = Invoke-PostDownProcessFixture -ApprovedPlanHash $retryHash
    $repeat.Code | Should -Be 0 -Because $repeat.Output
    $repeat.Output | Should -Match 'OFFLINE_COMPLETED=True'
    $f.Deletes.Count | Should -Be $deleteCount
  }
  It 'refuses ambiguous ARM 404 before downstream PostDown cleanup: <Case>' -ForEach @(
    @{ Case = 'empty'; Response = $null }
    @{ Case = 'wrong code'; Response = @{ error = @{ code = 'NotFound' } } }
    @{ Case = 'wrong target'; Response = @{ error = @{ code = 'ResourceGroupNotFound'; target = '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/other' } } }
  ) {
    Initialize-OfflineDownReceipts
    $f = $global:AdoDownFixture
    $f.ArmPresent = $false
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $f.GraphSessions = 0
    $f.Reads.Clear()
    $f.CleanupArm404 = $Response
    $journal = (Get-OfflineDownJournal) | ConvertTo-Json -Depth 100 -Compress

    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash } } |
      Should -Throw '*its exact absence could not be verified*'
    $f.GraphSessions | Should -Be 0
    $f.Reads | Should -Be @("ARM:$($f.Binding.resourceGroupId)")
    $f.Deletes | Should -HaveCount 0
    ((Get-OfflineDownJournal) | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $journal
  }

  It 'validates ARM wire evidence before PostDown external cleanup: <Case>' -ForEach @(
    @{ Case = 'empty'; Content = '' }
    @{ Case = 'duplicate code'; Content = '{"error":{"code":"ResourceGroupNotFound","code":"ResourceGroupNotFound"}}' }
    @{ Case = 'metadata with a foreign target'; Content = '{"error":{"code":"ResourceGroupNotFound","Keys":["code"],"target":"elsewhere"}}' }
    @{ Case = 'exact typed absence'; Content = '{"error":{"code":"ResourceGroupNotFound","message":"Synthetic group is absent."}}' }
  ) {
    Initialize-OfflineDownReceipts
    $f = $global:AdoDownFixture
    $f.ArmPresent = $false
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $f.GraphSessions = 0
    $f.Reads.Clear()
    $f.RawArm404 = $Content
    $f.CleanupArmTransport = $script:cleanupArmTransport
    $journal = (Get-OfflineDownJournal) | ConvertTo-Json -Depth 100 -Compress

    Mock Get-AzCliAccessToken -ModuleName Maester-PreDownCleanup { 'fixture-arm-token' }
    Mock Invoke-WebRequest -ModuleName Maester-PreDownCleanup {
      $fixture = $global:AdoDownFixture
      $expectedUri = "https://management.azure.com$($fixture.Binding.resourceGroupId)?api-version=2021-04-01"
      if ([string]$Uri -cne $expectedUri -or $Method -cne 'GET' -or $MaximumRedirection -ne 0) {
        throw 'Unexpected ARM absence evidence request.'
      }
      @{ StatusCode = 404; Headers = @{}; Content = $fixture.RawArm404 }
    }

    if ($Case -ceq 'exact typed absence') {
      (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash }).Completed | Should -BeTrue
      Should -Invoke Invoke-WebRequest -ModuleName Maester-PreDownCleanup -Times 2
      $f.Deletes | Should -Be @('Federation','Pipeline','Endpoint','Repository','Principal','Application')
      @((Get-OfflineDownJournal).records | Where-Object state -ne deleted) | Should -HaveCount 0
      return
    }
    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash } } |
      Should -Throw '*its exact absence could not be verified*'
    Should -Invoke Invoke-WebRequest -ModuleName Maester-PreDownCleanup -Times 1 -Exactly
    $f.GraphSessions | Should -Be 0
    $f.Reads | Should -HaveCount 0
    $f.Deletes | Should -HaveCount 0
    ((Get-OfflineDownJournal) | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $journal
  }

  It 'retains partial cleanup receipts and retries only remaining exact objects with a fresh approval' {
    Initialize-OfflineDownReceipts
    $f = $global:AdoDownFixture; $f.ArmPresent = $false
    $plan = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $f.FailDeleteKind = 'Endpoint'
    { Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $plan.PlanHash } } | Should -Throw '*external cleanup is incomplete*'
    $records = (Get-OfflineDownJournal).records
    ($records | Where-Object kind -eq FederatedIdentityCredential).state | Should -BeExactly deleted
    ($records | Where-Object kind -eq AdoPipeline).state | Should -BeExactly deleted
    ($records | Where-Object kind -eq AdoServiceConnection).state | Should -BeExactly deleting
    $f.FailDeleteKind = ''
    $retry = Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true }
    $retry.PlanHash | Should -Not -BeExactly $plan.PlanHash
    (Invoke-OfflineAdoDown PostDown @{ ApprovedPlanHash = $retry.PlanHash }).Completed | Should -BeTrue
    @($f.Deletes | Where-Object { $_ -eq 'Federation' }).Count | Should -Be 1
    @($f.Deletes | Where-Object { $_ -eq 'Pipeline' }).Count | Should -Be 1
    @((Get-OfflineDownJournal).records | Where-Object state -ne deleted).Count | Should -Be 0
  }
  It 'preserves foreign project pipeline dependencies or concurrent repository commits: <_>' -ForEach @('pipeline','repository') {
    Initialize-OfflineDownReceipts
    $f = $global:AdoDownFixture; $f.ArmPresent = $false
    if ($_ -eq 'pipeline') { $f.ForeignPipeline = $true } else { $f.ChangedRepo = $true }
    $expected = if ($_ -eq 'pipeline') { '*unrecorded*' } else { '*preserving user work*' }
    { Invoke-OfflineAdoDown PostDown @{ PlanOnly = $true } } | Should -Throw $expected
    $f.Deletes.Count | Should -Be 0
  }
}
