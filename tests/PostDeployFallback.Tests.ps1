BeforeAll {
  $repoRoot = Split-Path $PSScriptRoot -Parent
  $setupPath = Join-Path $repoRoot 'scripts/Setup-PostDeploy.ps1'
  Import-Module (Join-Path $repoRoot 'scripts/vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -Force
  Import-Module (Join-Path $repoRoot 'scripts/AdoConsentGate.psm1') -Force
  Import-Module (Join-Path $repoRoot 'scripts/AdoOwnershipGuard.psm1') -Force
  Import-Module (Join-Path $repoRoot 'scripts/Maester.AssessmentEvidence.psm1') -Force

  $tokens = $null
  $parseErrors = $null
  $setupAst = [Management.Automation.Language.Parser]::ParseFile(
    $setupPath,
    [ref]$tokens,
    [ref]$parseErrors
  )
  $parseErrors | Should -BeNullOrEmpty

  foreach ($functionName in @(
      'Get-OptionalPropertyValue',
      'Set-AdoPipelineResourceAuthorization',
      'Test-AdoServiceConnectionAuthorizedForPipelines',
      'Set-AdoRepositoryAuthorizedForPipelines',
      'Assert-AdoPipelineBinding',
      'Resolve-AdoResourceOwnership',
      'Assert-ReusedAdoServiceConnectionBoundary',
      'Assert-WorkloadPrivilegeGrantGate',
      'Test-AzureRoleAssignment',
      'Push-RepositoryFiles',
      'Remove-DirectoryQuiet')) {
    $definition = $setupAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
      }, $true) | Select-Object -First 1
    $definition | Should -Not -BeNullOrEmpty
    . ([scriptblock]::Create($definition.Extent.Text))
  }
}

Describe 'Azure DevOps repository staging path' {
  BeforeEach {
    $script:originalTemp = $env:TEMP
    $script:globalLastExitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    $script:hadGlobalLastExitCode = $null -ne $script:globalLastExitCode
    if ($script:hadGlobalLastExitCode) {
      $script:originalGlobalLastExitCode = $script:globalLastExitCode.Value
    }
    $script:cloneDestination = $null
    $script:failClone = $false
    Remove-Item Env:TEMP -ErrorAction SilentlyContinue

    function git {
      if ($args -contains 'clone') {
        $script:cloneDestination = [string]$args[-1]
        if ($script:failClone) {
          $global:LASTEXITCODE = 1
          return
        }
      }
      elseif ($args -contains 'rev-parse') {
        $global:LASTEXITCODE = 0
        return ('a' * 40)
      }
      $global:LASTEXITCODE = 0
    }
  }

  AfterEach {
    if ($null -eq $script:originalTemp) {
      Remove-Item Env:TEMP -ErrorAction SilentlyContinue
    }
    else {
      $env:TEMP = $script:originalTemp
    }
    Remove-Item Function:\git -ErrorAction SilentlyContinue
    if ($script:hadGlobalLastExitCode) {
      $global:LASTEXITCODE = $script:originalGlobalLastExitCode
    }
    else {
      Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    }
  }

  It 'uses the platform temporary directory when TEMP is absent, returns CommitSha, and cleans a no-change clone' {
    $result = Push-RepositoryFiles `
      -RepositoryUrl 'https://example.invalid/repository' `
      -Branch 'main' `
      -BearerToken 'fixture-token' `
      -Files @([pscustomobject]@{ Path = 'azure-pipelines.yml'; Content = 'fixture' })

    $result.Pushed | Should -BeFalse
    $result.Changed | Should -BeFalse
    $result.CommitSha | Should -Be ('a' * 40)
    $script:cloneDestination | Should -Not -BeNullOrEmpty
    $script:cloneDestination | Should -BeLike "$([IO.Path]::GetTempPath())*"
    Test-Path -LiteralPath $script:cloneDestination | Should -BeFalse
  }

  It 'preserves exact runner and lockfile bytes without adding a trailing newline' {
    $runnerPath = Join-Path $repoRoot 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    $expectedBytes = [IO.File]::ReadAllBytes($runnerPath)
    $expectedSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($expectedBytes)).ToLowerInvariant()
    $script:writtenSha = $null
    $script:writtenLength = -1

    function git {
      if ($args -contains 'clone') {
        $script:cloneDestination = [string]$args[-1]
      }
      elseif ($args -contains 'add') {
        $writtenPath = Join-Path $script:cloneDestination 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
        $writtenBytes = [IO.File]::ReadAllBytes($writtenPath)
        $script:writtenLength = $writtenBytes.Length
        $script:writtenSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($writtenBytes)).ToLowerInvariant()
      }
      elseif ($args -contains 'rev-parse') {
        $global:LASTEXITCODE = 0
        return ('a' * 40)
      }
      $global:LASTEXITCODE = 0
    }

    $null = Push-RepositoryFiles `
      -RepositoryUrl 'https://example.invalid/repository' `
      -Branch 'main' `
      -BearerToken 'fixture-token' `
      -Files @([pscustomobject]@{ Path = 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'; Bytes = $expectedBytes })

    $script:writtenLength | Should -Be $expectedBytes.Length
    $script:writtenSha | Should -Be $expectedSha
  }

  It 'preserves the clone failure and cleans its staging directory when TEMP is absent' {
    $script:failClone = $true

    {
      Push-RepositoryFiles `
        -RepositoryUrl 'https://example.invalid/repository' `
        -Branch 'main' `
        -BearerToken 'fixture-token' `
        -Files @([pscustomobject]@{ Path = 'azure-pipelines.yml'; Content = 'fixture' })
    } | Should -Throw "git clone failed for 'https://example.invalid/repository'."

    $script:cloneDestination | Should -Not -BeNullOrEmpty
    Test-Path -LiteralPath $script:cloneDestination | Should -BeFalse
  }
}

Describe 'Real Git push and core.autocrlf=true checkout byte preservation' {
  It 'preserves all four evidence-hashed files across production Push-RepositoryFiles and a fresh core.autocrlf=true checkout' {
    $bareDir = Join-Path $TestDrive ("bare-" + [guid]::NewGuid().ToString('N') + '.git')
    $checkoutDir = Join-Path $TestDrive ("checkout-" + [guid]::NewGuid().ToString('N'))
    & git init --bare -b main $bareDir | Out-Null
    $LASTEXITCODE | Should -Be 0

    $expectedSource = Get-MaesterEvidenceSource -ScriptsRoot (Join-Path $repoRoot 'scripts') -LockPath (Join-Path $repoRoot 'runtime-packages.lock.json')
    $gitAttributesContent = @(
      'scripts/Invoke-MaesterAzureDevOpsRun.ps1 -text'
      'scripts/Maester.AssessmentEvidence.psm1 -text'
      'scripts/Install-LockedModules.ps1 -text'
      'runtime-packages.lock.json -text'
    ) -join "`n"
    $gitAttributesContent += "`n"

    $filesToPush = @(
      [pscustomobject]@{ Path = '.gitattributes'; Bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($gitAttributesContent) },
      [pscustomobject]@{ Path = 'azure-pipelines.yml'; Bytes = [System.Text.UTF8Encoding]::new($false).GetBytes("trigger: none`n") },
      [pscustomobject]@{ Path = 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'; Bytes = [IO.File]::ReadAllBytes((Join-Path $repoRoot 'scripts/Invoke-MaesterAzureDevOpsRun.ps1')) },
      [pscustomobject]@{ Path = 'scripts/Maester.AssessmentEvidence.psm1'; Bytes = [IO.File]::ReadAllBytes((Join-Path $repoRoot 'scripts/Maester.AssessmentEvidence.psm1')) },
      [pscustomobject]@{ Path = 'scripts/Install-LockedModules.ps1'; Bytes = [IO.File]::ReadAllBytes((Join-Path $repoRoot 'scripts/Install-LockedModules.ps1')) },
      [pscustomobject]@{ Path = 'runtime-packages.lock.json'; Bytes = [IO.File]::ReadAllBytes((Join-Path $repoRoot 'runtime-packages.lock.json')) }
    )

    $pushResult = Push-RepositoryFiles -RepositoryUrl $bareDir -Branch 'main' -BearerToken 'local-test' -Files $filesToPush
    $pushResult.Pushed | Should -BeTrue
    $pushResult.CommitSha | Should -Match '^[0-9a-f]{40}$'

    & git -c core.autocrlf=true clone --branch main $bareDir $checkoutDir | Out-Null
    $LASTEXITCODE | Should -Be 0

    $checkedSource = Get-MaesterEvidenceSource -ScriptsRoot (Join-Path $checkoutDir 'scripts') -LockPath (Join-Path $checkoutDir 'runtime-packages.lock.json')
    $checkedSource.RunnerSha256 | Should -Be $expectedSource.RunnerSha256
    $checkedSource.GateSha256 | Should -Be $expectedSource.GateSha256
    $checkedSource.InstallerSha256 | Should -Be $expectedSource.InstallerSha256
    $checkedSource.PackageLockSha256 | Should -Be $expectedSource.PackageLockSha256

    # Rollback regression under core.autocrlf=true: restore earlier baseline commit and verify ^{tree} equality before push
    $baselineCommit = $pushResult.CommitSha
    $baselineTreeOid = (& git -C $checkoutDir rev-parse "$baselineCommit^{tree}").Trim()
    $upgradePush = Push-RepositoryFiles -RepositoryUrl $bareDir -Branch 'main' -BearerToken 'local-test' -Files @(
      [pscustomobject]@{ Path = 'azure-pipelines.yml'; Bytes = [System.Text.UTF8Encoding]::new($false).GetBytes("trigger: none`n# 3.0.0`n") }
    )
    $upgradePush.Pushed | Should -BeTrue

    $rollbackDir = Join-Path $TestDrive ("rollback-" + [guid]::NewGuid().ToString('N'))
    & git -c core.autocrlf=true clone --branch main $bareDir $rollbackDir | Out-Null
    & git -C $rollbackDir -c core.autocrlf=false rm -rf --quiet . | Out-Null
    & git -C $rollbackDir -c core.autocrlf=false checkout $baselineCommit -- . | Out-Null
    & git -C $rollbackDir -c core.autocrlf=false -c user.name='rb' -c user.email='rb@local' commit -m 'revert: restore baseline' | Out-Null
    $rollbackCommit = (& git -C $rollbackDir rev-parse HEAD).Trim()
    $rollbackTreeOid = (& git -C $rollbackDir rev-parse "$rollbackCommit^{tree}").Trim()
    $rollbackTreeOid | Should -Be $baselineTreeOid
  }
}

Describe 'Reused WIF endpoint boundary, stable-ID ownership, and cleanup preservation' {
  BeforeEach {
    $script:adoReadCalls = [Collections.Generic.List[object]]::new()
    $script:reusedPermStatus = 200
    $script:reusedPermBody = $null
    $script:reusedPermState = @{ allPipelines = @{ authorized = $false }; pipelines = @() }

    function global:Invoke-AdoRestMethod {
      param([string]$Method, [string]$Uri, [string]$TenantId, [string]$Payload)
      $script:adoReadCalls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri })
      $body = if ($null -ne $script:reusedPermBody) { $script:reusedPermBody } else { ($script:reusedPermState | ConvertTo-Json -Depth 6) }
      return [pscustomobject]@{ StatusCode = $script:reusedPermStatus; Content = $body }
    }
  }

  AfterEach {
    Remove-Item Function:\Invoke-AdoRestMethod -ErrorAction SilentlyContinue
  }

  It 'verifies reused WIF positive HTTP success, complete type/scheme/explicit RG scope, and entitlements before any mutation' {
    $validSc = [pscustomobject]@{
      id   = 'sc-1'
      name = 'shared-sc'
      type = 'azurerm'
      data = [pscustomobject]@{ subscriptionId = 'sub-1' }
      authorization = [pscustomobject]@{
        scheme     = 'WorkloadIdentityFederation'
        parameters = [pscustomobject]@{
          tenantid                          = 'tenant-1'
          serviceprincipalid                = 'app-1'
          scope                             = '/subscriptions/sub-1/resourceGroups/rg-1'
          workloadIdentityFederationIssuer  = 'https://vstoken.dev.azure.com/org'
          workloadIdentityFederationSubject = 'sc://org/proj/shared-sc'
        }
      }
    }

    $script:reusedPermState = @{ allPipelines = @{ authorized = $false }; pipelines = @(@{ id = 42; authorized = $true }) }
    $verified = Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $validSc -Organization 'org' -Project 'proj' `
      -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' -AllowedPipelineId 42
    $verified.ServicePrincipalId | Should -Be 'app-1'
    @($script:adoReadCalls | Where-Object Method -NE 'GET').Count | Should -Be 0

    # Unresolved pipeline ID (0) and missing explicit target pipeline authorization must fail closed
    { Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $validSc -Organization 'org' -Project 'proj' -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' -AllowedPipelineId 0 } |
      Should -Throw '*wif.reusedEndpointPipelineUnresolved*'
    $script:reusedPermState = @{ allPipelines = @{ authorized = $false }; pipelines = @() }
    { Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $validSc -Organization 'org' -Project 'proj' -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' -AllowedPipelineId 42 } |
      Should -Throw '*wif.reusedEndpointPipelineNotAuthorized*'
    $script:reusedPermState = @{ allPipelines = @{ authorized = $false }; pipelines = @(@{ id = 42; authorized = $true }) }

    # Missing type, missing scheme, and subscription-only/omitted scope must all fail closed
    $missingType = [pscustomobject]@{ id = 'sc-1'; name = 'shared-sc'; data = $validSc.data; authorization = $validSc.authorization }
    { Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $missingType -Organization 'org' -Project 'proj' -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' } |
      Should -Throw '*wif.reusedEndpointTypeMismatch*'

    $missingScheme = [pscustomobject]@{ id = 'sc-1'; name = 'shared-sc'; type = 'azurerm'; data = $validSc.data; authorization = [pscustomobject]@{ parameters = $validSc.authorization.parameters } }
    { Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $missingScheme -Organization 'org' -Project 'proj' -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' } |
      Should -Throw '*wif.reusedEndpointSchemeMismatch*'

    $subOnlyParams = [pscustomobject]@{
      tenantid                          = 'tenant-1'
      serviceprincipalid                = 'app-1'
      scope                             = '/subscriptions/sub-1'
      workloadIdentityFederationIssuer  = 'https://vstoken.dev.azure.com/org'
      workloadIdentityFederationSubject = 'sc://org/proj/shared-sc'
    }
    $subOnlySc = [pscustomobject]@{ id = 'sc-1'; name = 'shared-sc'; type = 'azurerm'; data = $validSc.data; authorization = [pscustomobject]@{ scheme = 'WorkloadIdentityFederation'; parameters = $subOnlyParams } }
    { Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $subOnlySc -Organization 'org' -Project 'proj' -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' } |
      Should -Throw '*wif.reusedEndpointScopeMismatch*'

    # HTTP 403, empty body, and malformed payload must all fail closed
    $script:reusedPermStatus = 403
    { Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $validSc -Organization 'org' -Project 'proj' -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' -AllowedPipelineId 42 } |
      Should -Throw '*wif.reusedEndpointPermissionsHttpError*'

    $script:reusedPermStatus = 200
    $script:reusedPermBody = ''
    { Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $validSc -Organization 'org' -Project 'proj' -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' -AllowedPipelineId 42 } |
      Should -Throw '*wif.reusedEndpointPermissionsEmpty*'

    $script:reusedPermBody = '{not-json'
    { Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $validSc -Organization 'org' -Project 'proj' -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' -AllowedPipelineId 42 } |
      Should -Throw '*wif.reusedEndpointPermissionsMalformed*'

    $script:reusedPermBody = $null
    $script:reusedPermState = @{ allPipelines = @{ authorized = $false }; pipelines = @(@{ id = 99; authorized = $true }) }
    { Assert-ReusedAdoServiceConnectionBoundary -ServiceConnection $validSc -Organization 'org' -Project 'proj' -ExpectedTenantId 'tenant-1' -ExpectedSubscriptionId 'sub-1' -ExpectedScope '/subscriptions/sub-1/resourceGroups/rg-1' -AllowedPipelineId 42 } |
      Should -Throw '*wif.reusedEndpointSharedEntitlement*'
    @($script:adoReadCalls | Where-Object Method -NE 'GET').Count | Should -Be 0

    # Verify Setup-PostDeploy runs reused WIF check BEFORE New-ADOPSRepository
    $setupText = Get-Content -LiteralPath $setupPath -Raw
    $wifCheckIdx = $setupText.IndexOf('Assert-ReusedAdoServiceConnectionBoundary')
    $wifCallIdx = $setupText.LastIndexOf('Assert-ReusedAdoServiceConnectionBoundary')
    $newRepoIdx = $setupText.IndexOf('New-ADOPSRepository')
    $wifCallIdx | Should -BeGreaterThan $wifCheckIdx
    $newRepoIdx | Should -BeGreaterThan $wifCallIdx
  }

  It 'blocks PATCH on unowned endpoints/repos, binds stable-ID ownership, protects reused apps and Exchange grants, and stops cleanup on unreadable env' {
    # Unowned repo/endpoint missing pipeline authorization must fail without PATCH
    $script:reusedPermStatus = 200
    $script:reusedPermBody = $null
    $script:reusedPermState = @{ allPipelines = @{ authorized = $false }; pipelines = @() }
    { Set-AdoRepositoryAuthorizedForPipelines -Organization 'org' -Project 'proj' -ProjectId 'p1' -RepositoryId 'r1' -RepositoryName 'unowned-repo' -PipelineId 42 -OwnedResource $false } |
      Should -Throw '*ownership.unownedResourceMutationBlocked*'
    @($script:adoReadCalls | Where-Object Method -EQ 'PATCH').Count | Should -Be 0

    Resolve-AdoResourceOwnership -PreviouslyCreatedByEnvironment $true -PreviousResourceId 'repo-1' -CurrentResourceId 'repo-1' | Should -BeTrue
    Resolve-AdoResourceOwnership -PreviouslyCreatedByEnvironment $true -PreviousResourceId 'repo-1' -CurrentResourceId 'repo-2' | Should -BeFalse
    Resolve-AdoResourceOwnership -PreviouslyCreatedByEnvironment $true -PreviousResourceId 'repo-1' -CurrentResourceId 'repo-1' -ReusedFallback $true | Should -BeFalse
    Resolve-AdoResourceOwnership -PreviouslyCreatedByEnvironment $false -PreviousResourceId '' -CurrentResourceId 'repo-new' -CreatedNow $true | Should -BeTrue

    $reusedEnv = @{
      AZDO_REPOSITORY_CREATED                  = 'false'
      AZDO_REPOSITORY_ID                       = 'repo-shared'
      AZDO_REPOSITORY                          = 'shared-repo'
      AZDO_PIPELINE_CREATED                    = 'false'
      AZDO_PIPELINE_ID                         = '12'
      AZDO_PIPELINE_NAME                       = 'shared-pipe'
      AZDO_SERVICE_CONNECTION_CREATED          = 'false'
      AZDO_SERVICE_CONNECTION_ID               = 'sc-shared'
      AZDO_SERVICE_CONNECTION_NAME             = 'shared-sc'
      AZDO_WORKLOAD_APP_CREATED                = 'false'
      AZDO_WORKLOAD_APP_OBJECT_ID              = 'app-obj-reused'
      AZDO_WORKLOAD_APP_ID                     = 'app-id-reused'
      AZDO_WORKLOAD_SERVICE_PRINCIPAL_OBJECT_ID = 'sp-reused'
      AZDO_WORKLOAD_IDENTITY_DISPLAY_NAME      = 'sc-app-reused'
      EXO_APPROLE_ASSIGNMENT_IDS               = '[]'
    }
    $filter = Resolve-AdoCleanupOwnershipFilter -EnvironmentValues $reusedEnv
    $filter.DeleteRepository | Should -BeFalse
    $filter.DeletePipeline | Should -BeFalse
    $filter.DeleteServiceConnection | Should -BeFalse
    $filter.DeleteWorkloadApplication | Should -BeFalse
    $filter.AllowExchangeGrantCleanup | Should -BeFalse
    $filter.KeysToMask | Should -Contain 'AZDO_PIPELINE_ID'
    $filter.KeysToMask | Should -Contain 'AZDO_SERVICE_CONNECTION_ID'
    $filter.KeysToMask | Should -Contain 'AZDO_REPOSITORY_ID'
    $filter.KeysToMask | Should -Contain 'AZDO_WORKLOAD_APP_OBJECT_ID'
    $filter.KeysToMask | Should -Contain 'AZDO_WORKLOAD_APP_ID'
    $filter.KeysToMask | Should -Contain 'AZDO_WORKLOAD_SERVICE_PRINCIPAL_OBJECT_ID'

    # Trace actual Run-AzdPreDown.ps1 entrypoint when azd env is unreadable: must stop before vendored cleanup
    function global:azd {
      $global:LASTEXITCODE = 1
      return @()
    }
    try {
      { & (Join-Path $repoRoot 'scripts/Run-AzdPreDown.ps1') } | Should -Throw '*ownership.unreadableEnvironment*'
    }
    finally {
      Remove-Item Function:\azd -ErrorAction SilentlyContinue
    }

    # Trace actual Run-AzdPreDown.ps1 entrypoint when reused Easy Auth app or unowned Exchange RBAC would face vendored discovery
    function global:azd {
      $global:LASTEXITCODE = 0
      return @(
        'INCLUDE_WEB_APP="true"',
        'EASY_AUTH_ENTRA_APP_CREATED="false"',
        'EASY_AUTH_ENTRA_APP_OBJECT_ID="easyauth-reused"'
      )
    }
    try {
      { & (Join-Path $repoRoot 'scripts/Run-AzdPreDown.ps1') } | Should -Throw '*ownership.reusedEasyAuthAppDiscoveryBlocked*'
    }
    finally {
      Remove-Item Function:\azd -ErrorAction SilentlyContinue
    }

    function global:azd {
      $global:LASTEXITCODE = 0
      return @(
        'EXO_APPROLE_ASSIGNMENT_IDS=["exo-1"]',
        'EXO_RBAC_CREATED="false"',
        'EXO_SP_MAPPING_CREATED="false"'
      )
    }
    try {
      { & (Join-Path $repoRoot 'scripts/Run-AzdPreDown.ps1') } | Should -Throw '*ownership.unownedExchangeRbacDiscoveryBlocked*'
    }
    finally {
      Remove-Item Function:\azd -ErrorAction SilentlyContinue
    }

    # RBAC read 403 must never trigger PUT
    $script:azCalls = [Collections.Generic.List[object]]::new()
    function global:Invoke-AzRestMethod {
      param([string]$Method, [string]$Path, [string]$Payload)
      $script:azCalls.Add([pscustomobject]@{ Method = $Method; Path = $Path })
      return [pscustomobject]@{ StatusCode = 403; Content = '{"error":"AuthorizationFailed"}' }
    }
    try {
      { Test-AzureRoleAssignment -Scope '/subscriptions/sub-1/resourceGroups/rg-1' -PrincipalObjectId 'sp-1' -RoleDefinitionGuid 'acdd72a7-3385-48ef-bd42-f606fba81ae7' -SubscriptionId 'sub-1' } |
        Should -Throw '*rbac.roleAssignmentReadFailed*'
      @($script:azCalls | Where-Object Method -EQ 'PUT').Count | Should -Be 0
    }
    finally {
      Remove-Item Function:\Invoke-AzRestMethod -ErrorAction SilentlyContinue
    }

    $ownedEnv = @{
      AZDO_REPOSITORY_CREATED                  = 'true'
      AZDO_REPOSITORY_ID                       = 'repo-owned'
      AZDO_PIPELINE_CREATED                    = 'true'
      AZDO_PIPELINE_ID                         = '42'
      AZDO_SERVICE_CONNECTION_CREATED          = 'true'
      AZDO_SERVICE_CONNECTION_ID               = 'sc-owned'
      AZDO_WORKLOAD_APP_CREATED                = 'true'
      AZDO_WORKLOAD_APP_OBJECT_ID              = 'app-obj-owned'
      EXO_APPROLE_ASSIGNMENT_IDS               = '["exo-assign-1"]'
      EXO_RBAC_CREATED                         = 'true'
      EXO_SP_MAPPING_CREATED                   = 'true'
      INCLUDE_WEB_APP                          = 'true'
      EASY_AUTH_ENTRA_APP_CREATED              = 'true'
      EASY_AUTH_ENTRA_APP_OBJECT_ID            = 'easyauth-owned'
    }
    $ownedFilter = Resolve-AdoCleanupOwnershipFilter -EnvironmentValues $ownedEnv
    $ownedFilter.DeleteRepository | Should -BeTrue
    $ownedFilter.DeletePipeline | Should -BeTrue
    $ownedFilter.DeleteServiceConnection | Should -BeTrue
    $ownedFilter.DeleteWorkloadApplication | Should -BeTrue
    $ownedFilter.DeleteEasyAuthApplication | Should -BeTrue
    $ownedFilter.AllowExchangeGrantCleanup | Should -BeTrue
    $ownedFilter.BlockingReasons.Count | Should -Be 0
    $ownedFilter.KeysToMask.Count | Should -Be 0
  }

  It 'preflights Exchange.ManageAsApp and Teams directory role grants before POST in no-Graph-write mode' {
    Assert-WorkloadPrivilegeGrantGate -PrivilegeName 'Exchange.ManageAsApp' -PrincipalObjectId 'sp-1' -AlreadyAssigned $true -SkipGraphGrantChanges $true -ApproveGraphGrantChanges $false | Should -Be 'AlreadyAssigned'
    { Assert-WorkloadPrivilegeGrantGate -PrivilegeName 'Exchange.ManageAsApp' -PrincipalObjectId 'sp-1' -AlreadyAssigned $false -SkipGraphGrantChanges $true -ApproveGraphGrantChanges $false } |
      Should -Throw '*consent.grantChangesRequiredWhileSkipped*'
    { Assert-WorkloadPrivilegeGrantGate -PrivilegeName 'Teams directory role' -PrincipalObjectId 'sp-1' -AlreadyAssigned $false -SkipGraphGrantChanges $true -ApproveGraphGrantChanges $false } |
      Should -Throw '*consent.grantChangesRequiredWhileSkipped*'
    { Assert-WorkloadPrivilegeGrantGate -PrivilegeName 'Teams directory role' -PrincipalObjectId 'sp-1' -AlreadyAssigned $false -SkipGraphGrantChanges $false -ApproveGraphGrantChanges $false } |
      Should -Throw '*consent.explicitApprovalRequired*'
    Assert-WorkloadPrivilegeGrantGate -PrivilegeName 'Exchange.ManageAsApp' -PrincipalObjectId 'sp-1' -AlreadyAssigned $false -SkipGraphGrantChanges $false -ApproveGraphGrantChanges $true | Should -Be 'ApplyApprovedGrantChanges'
  }
}

Describe 'Pipeline-scoped WIF endpoint and repository authorization' {
  BeforeEach {
    $script:adoCalls = [Collections.Generic.List[object]]::new()
    $script:currentPermState = @{ allPipelines = @{ authorized = $false }; pipelines = @() }

    function global:Invoke-AdoRestMethod {
      param([string]$Method, [string]$Uri, [string]$TenantId, [string]$Payload)
      $script:adoCalls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Payload = $Payload })
      if ($Method -eq 'PATCH') {
        $patch = $Payload | ConvertFrom-Json
        $script:currentPermState = @{
          allPipelines = @{ authorized = [bool]$patch.allPipelines.authorized }
          pipelines    = @($patch.pipelines)
        }
        return [pscustomobject]@{ StatusCode = 200; Content = ($script:currentPermState | ConvertTo-Json -Depth 6) }
      }
      return [pscustomobject]@{ StatusCode = 200; Content = ($script:currentPermState | ConvertTo-Json -Depth 6) }
    }
  }

  AfterEach {
    Remove-Item Function:\Invoke-AdoRestMethod -ErrorAction SilentlyContinue
  }

  It 'authorizes only the exact generated pipeline ID with allPipelines=false and verifies readback' {
    $ok = Test-AdoServiceConnectionAuthorizedForPipelines `
      -Organization 'org' -Project 'proj' -ServiceConnectionId 'sc-1' `
      -ServiceConnectionName 'maester-sc' -PipelineId 42 -OwnedResource $true
    $ok | Should -BeTrue
    $patchCall = @($script:adoCalls | Where-Object Method -EQ 'PATCH')
    $patchCall.Count | Should -Be 1
    $body = $patchCall[0].Payload | ConvertFrom-Json
    $body.allPipelines.authorized | Should -BeFalse
    @($body.pipelines).Count | Should -Be 1
    $body.pipelines[0].id | Should -Be 42
    $body.pipelines[0].authorized | Should -BeTrue
  }

  It 'reconciles owned allPipelines=true back to false while rejecting unowned allPipelines=true and protecting reused endpoints' {
    $script:currentPermState = @{ allPipelines = @{ authorized = $true }; pipelines = @() }
    { Set-AdoRepositoryAuthorizedForPipelines -Organization 'org' -Project 'proj' -ProjectId 'p1' -RepositoryId 'r1' -RepositoryName 'shared-repo' -PipelineId 42 -OwnedResource $false } |
      Should -Throw '*authorizes all project pipelines*'

    # Reused (unowned) service connection with another authorized pipeline must fail closed without revoking it
    $script:currentPermState = @{ allPipelines = @{ authorized = $false }; pipelines = @(@{ id = 99; authorized = $true }) }
    { Test-AdoServiceConnectionAuthorizedForPipelines -Organization 'org' -Project 'proj' -ServiceConnectionId 'sc-1' -ServiceConnectionName 'shared-sc' -PipelineId 42 -OwnedResource $false } |
      Should -Throw '*authorizes unexpected pipeline(s)*'

    # Owned newly created repository restricts to single pipeline and revokes unexpected pipelines
    $script:currentPermState = @{ allPipelines = @{ authorized = $true }; pipelines = @(@{ id = 99; authorized = $true }) }
    Set-AdoRepositoryAuthorizedForPipelines -Organization 'org' -Project 'proj' -ProjectId 'p1' -RepositoryId 'r1' -RepositoryName 'owned-repo' -PipelineId 42 -OwnedResource $true
    $script:currentPermState.allPipelines.authorized | Should -BeFalse
    @($script:currentPermState.pipelines | Where-Object { $_.authorized -and [int]$_.id -eq 99 }).Count | Should -Be 0
    @($script:currentPermState.pipelines | Where-Object { $_.authorized -and [int]$_.id -eq 42 }).Count | Should -Be 1

    $script:currentPermState = @{ allPipelines = @{ authorized = $true }; pipelines = @(@{ id = 99; authorized = $true }) }
    $ok = Test-AdoServiceConnectionAuthorizedForPipelines -Organization 'org' -Project 'proj' -ServiceConnectionId 'sc-1' -ServiceConnectionName 'maester-sc' -PipelineId 42 -OwnedResource $true
    $ok | Should -BeTrue
    $script:currentPermState.allPipelines.authorized | Should -BeFalse
  }
}

Describe 'Pre-write consent and scoped mail gate (AdoConsentGate)' {
  It 'blocks mail unless explicit MAIL_SENDER, APPROVE_MAIL_SEND_GRANT, and proven effective sender scope are supplied' {
    (Assert-MaesterMailConfiguration -MailRecipient '' -MailSender '' -ApproveMailSendGrant $false).Enabled | Should -BeFalse
    { Assert-MaesterMailConfiguration -MailRecipient 'secops@contoso.com' -MailSender '' -ApproveMailSendGrant $true } |
      Should -Throw '*consent.mailSenderScopeRequired*'
    { Assert-MaesterMailConfiguration -MailRecipient 'secops@contoso.com' -MailSender 'maester@contoso.com' -ApproveMailSendGrant $false } |
      Should -Throw '*consent.mailSendScopeApprovalRequired*'
    { Assert-MaesterMailConfiguration -MailRecipient 'secops@contoso.com' -MailSender 'maester@contoso.com' -ApproveMailSendGrant $true } |
      Should -Throw '*consent.mailSenderScopeNotProven*'
    $ok = Assert-MaesterMailConfiguration -MailRecipient 'secops@contoso.com' -MailSender 'maester@contoso.com' -ApproveMailSendGrant $true -VerifiedEffectiveSenderScope $true -SenderScopeEvidence 'ApplicationAccessPolicy verified for maester@contoso.com'
    $ok.Enabled | Should -BeTrue
    $ok.MailSender | Should -Be 'maester@contoso.com'
  }

  It 'gates missing Graph grants before writes and supports narrow -SkipGraphGrantChanges mode' {
    $graphSp = [pscustomobject]@{
      id       = 'graph-sp-id'
      appId    = '00000003-0000-0000-c000-000000000000'
      appRoles = @(
        'Directory.Read.All', 'DirectoryRecommendations.Read.All', 'IdentityRiskEvent.Read.All',
        'Policy.Read.All', 'Policy.Read.ConditionalAccess', 'RoleManagement.Read.All',
        'Reports.Read.All', 'UserAuthenticationMethod.Read.All', 'Mail.Send'
      ) | ForEach-Object { [pscustomobject]@{ id = "id-$_"; value = $_; isEnabled = $true; allowedMemberTypes = @('Application') } }
    }

    $missingPlan = Resolve-MaesterGraphGrantPlan -PrincipalObjectId 'sp-1' -GraphServicePrincipal $graphSp -CurrentAssignments @() -PermissionProfile 'Minimal' -IncludeMailSend $false
    $missingPlan.RequiresGrantChanges | Should -BeTrue
    { Assert-MaesterConsentGate -GrantPlan $missingPlan -ApproveGraphGrantChanges $false -SkipGraphGrantChanges $false } |
      Should -Throw '*consent.explicitApprovalRequired*'
    { Assert-MaesterConsentGate -GrantPlan $missingPlan -ApproveGraphGrantChanges $false -SkipGraphGrantChanges $true } |
      Should -Throw '*consent.grantChangesRequiredWhileSkipped*'
    (Assert-MaesterConsentGate -GrantPlan $missingPlan -ApproveGraphGrantChanges $true -SkipGraphGrantChanges $false).Action |
      Should -Be 'ApplyApprovedGrantChanges'

    $satisfiedAssignments = @($graphSp.appRoles | Where-Object value -NE 'Mail.Send' | ForEach-Object {
        [pscustomobject]@{ id = "assign-$($_.value)"; principalId = 'sp-1'; resourceId = 'graph-sp-id'; appRoleId = $_.id }
      })
    $narrowPlan = Resolve-MaesterGraphGrantPlan -PrincipalObjectId 'sp-1' -GraphServicePrincipal $graphSp -CurrentAssignments $satisfiedAssignments -PermissionProfile 'Minimal' -IncludeMailSend $false
    (Assert-MaesterConsentGate -GrantPlan $narrowPlan -ApproveGraphGrantChanges $false -SkipGraphGrantChanges $true).Action |
      Should -Be 'NoGrantChangesRequired'
  }
}
