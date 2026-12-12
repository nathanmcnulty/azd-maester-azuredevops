Describe 'Azure DevOps ownership through the azd scripts' {
  BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    $script:preDown = Join-Path $repoRoot 'scripts/Run-AzdPreDown.ps1'
    $script:setup = Join-Path $repoRoot 'scripts/Setup-PostDeploy.ps1'
    $script:originalModulePath = $env:PSModulePath
    $script:originalEnvironment = $env:AZURE_ENV_NAME
    $script:originalFailureAction = $env:MAESTER_STEP_FAILURE_ACTION
    $script:originalLocation = Get-Location
    $env:AZURE_ENV_NAME = 'testenv'
    $env:MAESTER_STEP_FAILURE_ACTION = 'stop'
    Import-Module (Join-Path $repoRoot 'scripts/AdoConsentGate.psm1') -Force

    # Fake the modules that the real setup and predown scripts import. All I/O
    # underneath those entrypoints is intercepted by the test commands below.
    $moduleRoot = Join-Path $TestDrive 'modules'
    foreach ($name in 'Az.Accounts', 'ADOPS', 'ExchangeOnlineManagement') {
      $dir = New-Item -ItemType Directory -Path (Join-Path $moduleRoot $name) -Force
      $body = switch ($name) {
        'Az.Accounts' {
          @'
function Get-AzContext {
  [CmdletBinding()] param()
  @{ Subscription = @{ Id = $global:AdoHook.Env.AZURE_SUBSCRIPTION_ID }; Tenant = @{ Id = $global:AdoHook.Env.AZURE_TENANT_ID } }
}
function Connect-AzAccount { param($AccessToken, $AccountId, $Tenant, $Subscription, [switch]$SkipContextPopulation) }
function Invoke-AzRestMethod {
  param($Method, $Path, $Payload)
  $state = $global:AdoHook
  $state.Calls.Add("$Method $Path")
  if ($Path -like '*/storageAccounts/teststore[?]*') {
    return @{ StatusCode = 200; Content = ($state.Storage | ConvertTo-Json -Depth 5 -Compress) }
  }
  if ($Method -eq 'GET' -and $Path -like '*/roleAssignments[?]*') {
    if (($state.DenyReader -and $Path.StartsWith("$($state.Scope)/providers/Microsoft.Authorization/")) -or
        $Path.StartsWith("$($state.DeniedOptionalScope)/providers/Microsoft.Authorization/")) {
      return @{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed"}}' }
    }
    return @{ StatusCode = 200; Content = (@{ value = $state.AzureAssignments } | ConvertTo-Json -Depth 5 -Compress) }
  }
  if ($Method -eq 'PUT' -and $Path -like '*/roleAssignments/*') {
    $id = $Path.Split('?')[0]
    $state.CreatedAzure.Add($id)
    $content = if ($state.UnknownAzure) { '{}' } else { @{ id = $id } | ConvertTo-Json -Compress }
    return @{ StatusCode = 201; Content = $content }
  }
  throw "Unexpected ARM request: $Method $Path"
}
'@
        }
        'ADOPS' {
          @'
function Connect-ADOPS { param($Organization, $OAuthToken, [switch]$SkipVerification) }
function Get-ADOPSProject { param($Name, $Organization) [pscustomobject]@{ id = $global:AdoHook.ProjectId; visibility = 'private' } }
function Get-ADOPSRepository {
  [CmdletBinding()] param($Project, $Repository, $Organization)
  if (-not $global:AdoHook.MissingRepository) {
    [pscustomobject]@{ id = 'reused-repo'; remoteUrl = 'https://dev.azure.com/org/project/_git/maester' }
  }
}
function Invoke-ADOPSRestMethod { param($Method, $Uri) [pscustomobject]@{ value = @() } }
function Get-ADOPSPipeline {
  [CmdletBinding()] param($Project, $Name, $Organization)
  if ($global:AdoHook.Pipelines.ContainsKey($Name)) {
    [pscustomobject]@{ id = $global:AdoHook.Pipelines[$Name]; name = $Name }
  }
}
function New-ADOPSPipeline {
  param($Project, $Name, $Repository, $YamlPath, $Organization)
  $global:AdoHook.Calls.Add("CREATE pipeline $Name")
  [pscustomobject]@{ id = 28; name = $Name }
}
function New-ADOPSRepository {
  param($Name, $Project, $Organization)
  $global:AdoHook.Calls.Add('CREATE repository')
  [pscustomobject]@{ id = $global:AdoHook.RepositoryId }
}
function New-ADOPSServiceConnection {
  param($Organization, $Project, $ConnectionName, $TenantId, $SubscriptionName, $SubscriptionId,
        [switch]$WorkloadIdentityFederation, $CreationMode, $AzureScope, $Description)
  $global:AdoHook.Calls.Add('CREATE endpoint')
  [pscustomobject]@{
    id = $global:AdoHook.EndpointId
    authorization = [pscustomobject]@{
      parameters = [pscustomobject]@{
        workloadIdentityFederationIssuer = 'https://issuer.invalid'
        workloadIdentityFederationSubject = 'sc://org/project/maester'
      }
    }
  }
}
function Set-ADOPSServiceConnection {
  param($Organization, $Project, $ServiceEndpointId, $ConnectionName, $TenantId, $SubscriptionName, $SubscriptionId,
    $ServicePrincipalId, $WorkloadIdentityFederationIssuer, $WorkloadIdentityFederationSubject, $Description)
  $global:AdoHook.Calls.Add('UPDATE endpoint')
}
'@
        }
        'ExchangeOnlineManagement' {
          @'
function Connect-ExchangeOnline { param($AccessToken, $Organization, $ShowBanner, $DisableWAM) }
function Get-ServicePrincipal {
  [CmdletBinding()] param($Identity)
  $global:AdoHook.Calls.Add("READ Exchange mapping $Identity")
  # Exchange can return the other mappings for a miss.
  $global:AdoHook.Mappings
}
function New-ServicePrincipal {
  [CmdletBinding()] param($AppId, $ObjectId, $DisplayName)
  $state = $global:AdoHook
  $mapping = [pscustomobject]@{ Guid = $state.CreatedMappingId; AppId = $AppId; ObjectId = $ObjectId; DisplayName = $DisplayName }
  $state.Mappings += $mapping
  $mapping
}
function Get-ManagementRoleAssignment {
  [CmdletBinding()] param($RoleAssignee)
  $global:AdoHook.Calls.Add("READ Exchange roles $RoleAssignee")
  if ($RoleAssignee -eq $global:AdoHook.SharedMappingPrincipal) { @{ Guid = $global:AdoHook.ReusedRole } }
  if ($RoleAssignee -eq $global:AdoHook.WorkloadPrincipal.id -and $global:AdoHook.CreatedExchangeRole) { $global:AdoHook.CreatedExchangeRole }
}
function New-ManagementRoleAssignment {
  [CmdletBinding()] param($Role, $App)
  $state = $global:AdoHook
  if ($App -ne $state.WorkloadPrincipal.id) { throw 'Assignment targeted the wrong Exchange principal.' }
  $state.CreatedExchangeRole = [pscustomobject]@{ Guid = $state.CreatedExchangeRoleId; Role = $Role }
  $state.CreatedExchangeRole
}
function Remove-ManagementRoleAssignment {
  [CmdletBinding(SupportsShouldProcess)] param($Identity)
  $global:AdoHook.Calls.Add("DELETE Exchange role $Identity")
  if ($Identity -eq $global:AdoHook.CreatedExchangeRoleId) { $global:AdoHook.CreatedExchangeRole = $null }
}
function Remove-ServicePrincipal {
  [CmdletBinding(SupportsShouldProcess)] param($Identity)
  $global:AdoHook.Calls.Add("DELETE Exchange mapping $Identity")
}
'@
        }
      }
      Set-Content -LiteralPath (Join-Path $dir "$name.psm1") -Value $body
    }
    $env:PSModulePath = $moduleRoot + [IO.Path]::PathSeparator + $env:PSModulePath

    function global:azd {
      $state = $global:AdoHook
      $global:LASTEXITCODE = 0
      if (($args[0..1] -join ' ') -eq 'env get-values' -and $args -contains 'json') {
        return ($state.Env | ConvertTo-Json -Depth 8 -Compress)
      }
      if (($args[0..1] -join ' ') -eq 'env set') {
        $state.Env[$args[4]] = $args[5]
        $state.Calls.Add("SAVE $($args[4])")
        return
      }
      throw "Unexpected azd command: $args"
    }

    function global:az {
      $state = $global:AdoHook
      $global:LASTEXITCODE = 0
      switch ($args[0..1] -join ' ') {
        'account list' {
          return (@{ id = $state.Env.AZURE_SUBSCRIPTION_ID; tenantId = $state.Env.AZURE_TENANT_ID; name = 'Mock subscription' } | ConvertTo-Json -Compress)
        }
        'account show' { return 'operator@example.invalid' }
        'account get-access-token' {
          if ($args -contains 'json') { return '{"accessToken":"mock-token"}' }
          if ($args -notcontains 'none') { return 'mock-token' }
          return
        }
        'role assignment' {
          if ($args[2] -eq 'delete') { $state.Calls.Add("DELETE Azure role $($args[4])"); return }
        }
        'storage blob' {
          if ($args[2] -eq 'download') {
            $path = $args[[array]::IndexOf($args, '--file') + 1]
            $blob = $args[[array]::IndexOf($args, '--name') + 1]
            $state.Downloads.Add([pscustomobject]@{ Path = $path; Blob = $blob; Existed = Test-Path -LiteralPath $path })
            [IO.File]::WriteAllText($path, $blob)
            $global:LASTEXITCODE = $state.DownloadExitCode
            return
          }
        }
      }
      $state.Calls.Add("UNEXPECTED az $args")
      throw "Unexpected az command: $args"
    }

    function global:Invoke-RestMethod {
      param($Method, $Uri, $Headers, $Body, $ContentType, [switch]$SkipHttpErrorCheck, $StatusCodeVariable, $ResponseHeadersVariable)
      $state = $global:AdoHook
      $state.Calls.Add("$Method $Uri")
      $status = 200
      $result = switch -Wildcard ($Uri) {
        'https://dev.azure.com/*/_apis/serviceendpoint/endpoints?endpointNames=*' {
          $status = $state.EndpointStatus
          ,$state.EndpointBody
          break
        }
        'https://dev.azure.com/*/_apis/projects/*' { [pscustomobject]@{ id = $state.ProjectId }; break }
        'https://dev.azure.com/*/_apis/pipelines/pipelinePermissions/*' {
          [pscustomobject]@{ allPipelines = @{ authorized = $false }; pipelines = @(@{ id = 17; authorized = $true }) }
          break
        }
        'https://dev.azure.com/*/_apis/pipelines/17?*' {
          [pscustomobject]@{ configuration = @{ type = 'yaml'; path = '/azure-pipelines.yml'; repository = @{ type = 'azureReposGit'; id = 'reused-repo' } } }
          break
        }
        'https://dev.azure.com/*/_apis/build/definitions/*' {
          $status = $state.PipelineDeleteStatus
          break
        }
        'https://dev.azure.com/*/_apis/git/repositories/*' { $status = 204; break }
        'https://dev.azure.com/*/_apis/serviceendpoint/endpoints/*' {
          if ($Method -eq 'DELETE') { $status = 204 }
          elseif ($Method -eq 'GET') { $status = 404 }
          else { throw "Unexpected service endpoint request $Method $Uri" }
          break
        }
        'https://management.azure.com/*/providers/Microsoft.Authorization/locks?*' {
          [pscustomobject]@{ value = @() }
          break
        }
        'https://graph.microsoft.com/v1.0/organization?*' {
          [pscustomobject]@{ value = @([pscustomobject]@{ verifiedDomains = @() }) }
          break
        }
        'https://graph.microsoft.com/v1.0/applications[?]*' {
          [pscustomobject]@{ value = @($state.WorkloadApp) }
          break
        }
        'https://graph.microsoft.com/v1.0/servicePrincipals[?]*' {
          if ($Uri -like '*00000003-0000-0000-c000-000000000000*') {
            [pscustomobject]@{ value = @($state.GraphPrincipal) }
          }
          elseif ($Uri -like '*00000002-0000-0ff1-ce00-000000000000*') {
            [pscustomobject]@{ value = @($state.ExchangePrincipal) }
          }
          else {
            [pscustomobject]@{ value = @($state.WorkloadPrincipal) }
          }
          break
        }
        'https://graph.microsoft.com/v1.0/servicePrincipals/*/appRoleAssignments*' {
          if ($Method -eq 'POST') {
            $state.GraphPosts++
            if ($state.GraphPosts -eq $state.UnknownGraphPost) { [pscustomobject]@{}; break }
            $assignment = $Body | ConvertFrom-Json
            $assignment | Add-Member -NotePropertyName id -NotePropertyValue "new-graph-$($state.GraphPosts)"
            $state.GraphAssignments.Add($assignment)
            $assignment
          }
          elseif ($Method -eq 'GET') {
            [pscustomobject]@{ value = $state.GraphAssignments.ToArray() }
          }
          break
        }
        'https://graph.microsoft.com/v1.0/applications/*/federatedIdentityCredentials?*' {
          [pscustomobject]@{ value = @([pscustomobject]@{ id = 'reused-fic'; issuer = 'https://issuer.invalid'; subject = 'sc://org/project/maester' }) }
          break
        }
        'https://graph.microsoft.com/v1.0/me?*' { [pscustomobject]@{ id = $state.OperatorId }; break }
        default {
          if ($Method -eq 'DELETE' -and $Uri -like 'https://graph.microsoft.com/*') { break }
          $state.Calls.Add("UNEXPECTED $Method $Uri")
          throw "Unexpected REST request: $Method $Uri"
        }
      }
      if ($StatusCodeVariable) {
        Set-Variable $StatusCodeVariable -Value $status -Scope 1
        # The fake is defined globally, including when the caller is a module.
        Set-Variable $StatusCodeVariable -Value $status -Scope Global
      }
      if ($ResponseHeadersVariable) { Set-Variable $ResponseHeadersVariable -Value $state.EndpointHeaders -Scope 1 }
      return ,$result
    }
  }

  AfterAll {
    Get-Module | Where-Object { $_.Path -like "$TestDrive/*" } | Remove-Module -ErrorAction SilentlyContinue
    Remove-Module ADOPS, Az.Accounts, ExchangeOnlineManagement -ErrorAction SilentlyContinue
    Remove-Item Function:\azd, Function:\az, Function:\Invoke-RestMethod -ErrorAction SilentlyContinue
    Remove-Variable AdoHook -Scope Global -ErrorAction SilentlyContinue
    Remove-Variable responseStatus -Scope Global -ErrorAction SilentlyContinue
    $env:PSModulePath = $originalModulePath
    $env:AZURE_ENV_NAME = $originalEnvironment
    $env:MAESTER_STEP_FAILURE_ACTION = $originalFailureAction
    Set-Location $originalLocation
  }

  BeforeEach {
    $scope = '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/test-rg'
    $global:AdoHook = @{
      Calls = [Collections.Generic.List[string]]::new()
      CreatedAzure = [Collections.Generic.List[string]]::new()
      Env = @{
        AZURE_ENV_NAME = 'testenv'
        AZURE_SUBSCRIPTION_ID = '11111111-1111-4111-8111-111111111111'
        AZURE_TENANT_ID = '22222222-2222-4222-8222-222222222222'
        AZURE_RESOURCE_GROUP = 'test-rg'
        STORAGE_ACCOUNT_NAME = 'teststore'
        WEB_APP_ENABLED = 'false'
      }
      Scope = $scope
      Storage = @{
        id = "$scope/providers/Microsoft.Storage/storageAccounts/teststore"
        name = 'teststore'
        type = 'Microsoft.Storage/storageAccounts'
        tags = @{ workload = 'maester'; solution = 'azure-devops'; environment = 'testenv'; managedBy = 'azd' }
      }
      EndpointStatus = 200
      EndpointHeaders = @{}
      EndpointBody = '{"count":0,"value":[]}'
      EndpointId = '33333333-3333-4333-8333-333333333333'
      ProjectId = '00000000-0000-4000-8000-000000000003'
      RepositoryId = '00000000-0000-4000-8000-000000000004'
      MissingRepository = $false
      Pipelines = @{}
      PipelineDeleteStatus = 204
      AzureAssignments = @()
      OperatorId = '44444444-4444-4444-8444-444444444444'
      WorkloadApp = [pscustomobject]@{
        id = '55555555-5555-4555-8555-555555555555'
        appId = '66666666-6666-4666-8666-666666666666'
        displayName = 'sc-app-maester-testenv'
      }
      WorkloadPrincipal = [pscustomobject]@{
        id = '77777777-7777-4777-8777-777777777777'
        appId = '66666666-6666-4666-8666-666666666666'
        displayName = 'sc-app-maester-testenv'
      }
      ReusedRole = '88888888-8888-4888-8888-888888888888'
      SharedMappingPrincipal = '99999999-9999-4999-8999-999999999999'
      DenyReader = $true
      DeniedOptionalScope = '/unused-scope'
      UnknownAzure = $false
      UnknownGraphPost = 0
      GraphPosts = 0
      DownloadExitCode = 0
      Downloads = [Collections.Generic.List[object]]::new()
      GraphAssignments = [Collections.Generic.List[object]]::new()
      GraphPrincipal = [pscustomobject]@{
        id = '00000000-0000-4000-8000-000000000002'
        appId = '00000003-0000-0000-c000-000000000000'
        appRoles = @(Get-MaesterExpectedGraphRoleNames -PermissionProfile Minimal | ForEach-Object {
            [pscustomobject]@{ id = [guid]::NewGuid().ToString(); value = $_; isEnabled = $true; allowedMemberTypes = @('Application') }
          })
      }
      ExchangePrincipal = [pscustomobject]@{
        id = '00000000-0000-4000-8000-000000000005'
        appId = '00000002-0000-0ff1-ce00-000000000000'
      }
      CreatedMappingId = '00000000-0000-4000-8000-000000000006'
      CreatedExchangeRoleId = '00000000-0000-4000-8000-000000000007'
      CreatedExchangeRole = $null
      Mappings = @()
    }
    $script:setupParams = @{
      SubscriptionId = $global:AdoHook.Env.AZURE_SUBSCRIPTION_ID
      TenantId = $global:AdoHook.Env.AZURE_TENANT_ID
      EnvironmentName = 'testenv'
      ResourceGroupName = 'test-rg'
      AdoOrganization = 'org'
      AdoProject = 'project'
      AdoRepositoryName = 'maester'
      AdoPipelineName = 'maester'
      AdoServiceConnectionName = 'maester'
      PushPipelineFiles = $false
      ValidatePipelineRun = $false
    }
  }

  It 'stops setup on <label> endpoint inventory before writes' -TestCases @(
    @{ label = 'denied'; status = 403; body = '{"value":[]}'; expected = '*wif.endpointLookupFailed*' }
    @{ label = 'missing value'; status = 200; body = '{}'; expected = '*wif.endpointLookupMalformed*' }
    @{ label = 'null value'; status = 200; body = '{"value":null}'; expected = '*wif.endpointLookupMalformed*' }
    @{ label = 'non-array value'; status = 200; body = '{"value":{"name":"elsewhere"}}'; expected = '*wif.endpointLookupMalformed*' }
    @{ label = 'top-level singleton array'; status = 200; body = @([pscustomobject]@{ value = @() }); expected = '*wif.endpointLookupMalformed*' }
    @{ label = 'non-integer count'; status = 200; body = '{"count":false,"value":[]}'; expected = '*wif.endpointLookupMalformed*' }
    @{ label = 'inconsistent count'; status = 200; body = '{"count":1,"value":[]}'; expected = '*wif.endpointLookupMalformed*' }
    @{ label = 'malformed entry'; status = 200; body = '{"value":[{"id":"33333333-3333-4333-8333-333333333333"}]}'; expected = '*wif.endpointLookupMalformed*' }
    @{ label = 'partial response'; status = 200; body = '{"value":[]}'; continuation = 'more'; expected = '*wif.endpointLookupMalformed*' }
  ) {
    param($status, $body, $expected, $continuation)
    $global:AdoHook.EndpointStatus = $status
    $global:AdoHook.EndpointBody = $body
    if ($continuation) { $global:AdoHook.EndpointHeaders['x-ms-continuationtoken'] = $continuation }
    { & $setup @setupParams } | Should -Throw $expected
    @($global:AdoHook.Calls | Where-Object { $_ -match '^(CREATE|UPDATE|SAVE|PUT|POST|PATCH|DELETE)' }).Count | Should -Be 0
  }

  It 'rejects retargeted setup and binds predown to the original Azure DevOps project' {
    $state = $global:AdoHook
    $state.Env.AZDO_ORGANIZATION = 'org'
    $state.Env.AZDO_PROJECT = 'project'
    $state.Env.AZDO_OWNERSHIP_TARGET = "original/$($state.ProjectId)"
    $state.Env.AZDO_PIPELINE_CREATED = 'true'
    $state.Env.AZDO_PIPELINE_ID = '17'
    { & $setup @setupParams } | Should -Throw '*ownership.adoTargetChanged*'
    @($state.Calls | Where-Object { $_ -match '^(CREATE|UPDATE|SAVE|PUT|POST|PATCH|DELETE)' }).Count | Should -Be 0
    $state.Calls.Clear()
    & $preDown
    $state.Calls | Should -Contain "DELETE https://dev.azure.com/original/$($state.ProjectId)/_apis/build/definitions/17?api-version=7.1"
    @($state.Calls | Where-Object { $_ -like 'DELETE https://dev.azure.com/org/*' }).Count | Should -Be 0
  }

  It 'continues legacy repository cleanup when the pipeline DELETE returns <status>' -TestCases @(
    @{ status = 404 }
    @{ status = 403 }
  ) {
    param($status)
    $state = $global:AdoHook
    $state.PipelineDeleteStatus = $status
    $state.Env.AZDO_PIPELINE_CREATED = 'true'
    $state.Env.AZDO_PIPELINE_ID = '17'
    $state.Env.AZDO_ORGANIZATION = 'reconfigured'
    $state.Env.AZDO_PROJECT = 'otherproject'
    $state.Env.AZDO_PIPELINE_URL = 'https://dev.azure.com/org/project/_build?definitionId=17'
    $state.Env.AZDO_REPOSITORY_CREATED = 'true'
    $state.Env.AZDO_REPOSITORY_ID = $state.RepositoryId
    $state.Env.AZDO_REPOSITORY_URL = 'https://org@dev.azure.com/org/project/_git/maester'
    & $preDown
    $state.Calls | Should -Contain 'DELETE https://dev.azure.com/org/project/_apis/build/definitions/17?api-version=7.1'
    $state.Calls | Should -Contain "DELETE https://dev.azure.com/org/project/_apis/git/repositories/$($state.RepositoryId)?api-version=7.1-preview.1"
  }

  It 'reuses the original pipeline on a no-op setup and rejects a different pipeline before writes' {
    $state = $global:AdoHook
    $state.Env.AZDO_OWNERSHIP_TARGET = "org/$($state.ProjectId)"
    $state.Env.AZDO_PIPELINE_CREATED = 'true'
    $state.Env.AZDO_PIPELINE_ID = '17'
    $state.Env.AZDO_PIPELINE_NAME = 'maester'
    $state.Pipelines['maester'] = 17
    $state.EndpointBody = @{ value = @(@{
          id = $state.EndpointId; name = 'maester'; type = 'azurerm'
          data = @{ subscriptionId = $state.Env.AZURE_SUBSCRIPTION_ID; scope = $state.Scope }
          authorization = @{ scheme = 'WorkloadIdentityFederation'; parameters = @{
              tenantid = $state.Env.AZURE_TENANT_ID; serviceprincipalid = $state.WorkloadApp.appId
              workloadIdentityFederationIssuer = 'https://issuer.invalid'
              workloadIdentityFederationSubject = 'sc://org/project/maester'
            } }
        }) } | ConvertTo-Json -Depth 8 -Compress
    $state.DenyReader = $false
    $state.AzureAssignments = @(
      @{ properties = @{ principalId = $state.OperatorId; roleDefinitionId = '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1' } }
      @{ properties = @{ principalId = $state.WorkloadPrincipal.id; roleDefinitionId = 'acdd72a7-3385-48ef-bd42-f606fba81ae7' } }
      @{ properties = @{ principalId = $state.WorkloadPrincipal.id; roleDefinitionId = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe' } }
    )
    foreach ($role in $state.GraphPrincipal.appRoles) {
      $state.GraphAssignments.Add([pscustomobject]@{
          principalId = $state.WorkloadPrincipal.id; resourceId = $state.GraphPrincipal.id
          appRoleId = $role.id; id = "reused-$($role.id)"
        })
    }
    # Keep the setup summary produced by the real entrypoint inside TestDrive.
    foreach ($path in 'scripts', 'pipelines', 'runtime-packages.lock.json') {
      Copy-Item -Path (Join-Path $repoRoot $path) -Destination $TestDrive -Recurse
    }
    $testSetup = Join-Path $TestDrive 'scripts/Setup-PostDeploy.ps1'
    & $testSetup @setupParams -PermissionProfile Minimal
    Test-Path (Join-Path $TestDrive 'outputs/testenv-setup-summary.md') | Should -BeTrue
    @($state.Calls | Where-Object { $_ -match '^(CREATE|UPDATE|PUT|POST|PATCH|DELETE)' }).Count | Should -Be 0
    $state.Env.AZDO_PIPELINE_ID | Should -BeExactly '17'
    $state.Env.AZDO_PIPELINE_CREATED | Should -BeExactly 'true'

    $state.Calls.Clear()
    $setupParams.AdoPipelineName = 'different'
    { & $testSetup @setupParams -PermissionProfile Minimal } | Should -Throw '*ownership.adoPipelineTargetChanged*'
    $state.Pipelines['different'] = 28
    { & $testSetup @setupParams -PermissionProfile Minimal } | Should -Throw '*ownership.adoPipelineTargetChanged*'
    @($state.Calls | Where-Object { $_ -match '^(CREATE|UPDATE|SAVE|PUT|POST|PATCH|DELETE)' }).Count | Should -Be 0
    $state.Env.AZDO_PIPELINE_ID | Should -BeExactly '17'
    $state.Env.AZDO_PIPELINE_CREATED | Should -BeExactly 'true'
    $state.Env.AZDO_PIPELINE_NAME | Should -BeExactly 'maester'
    $state.Calls.Clear()
    & $preDown
    @($state.Calls | Where-Object { $_ -like 'DELETE */_apis/build/definitions/*' }) |
      Should -Be "DELETE https://dev.azure.com/org/$($state.ProjectId)/_apis/build/definitions/17?api-version=7.1"
  }

  It 'records a newly created repository ID before validating the clone URL' {
    $state = $global:AdoHook
    $state.MissingRepository = $true
    { & $setup @setupParams -CreateRepositoryIfMissing $true } | Should -Throw '*Could not determine clone URL*'
    $state.Env.AZDO_REPOSITORY_ID | Should -BeExactly $state.RepositoryId
    $state.Env.AZDO_REPOSITORY_CREATED | Should -Be 'true'
    $state.Calls.Clear()
    & $preDown
    $state.Calls | Should -Contain "DELETE https://dev.azure.com/org/$($state.ProjectId)/_apis/git/repositories/$($state.RepositoryId)?api-version=7.1-preview.1"
  }

  It 'persists the operator grant before an interrupted setup and removes it and the owned endpoint through predown' {
    { & $setup @setupParams } | Should -Throw '*rbac.roleAssignmentReadFailed*'
    $state = $global:AdoHook
    $state.CreatedAzure.Count | Should -Be 1
    $state.Env.AZDO_BASE_ROLE_ASSIGNMENT_IDS | Should -BeExactly $state.CreatedAzure[0]
    $state.Env.AZDO_SERVICE_CONNECTION_CREATED | Should -Be 'true'
    $state.Env.INCLUDE_WEB_APP = 'true'
    $state.Env.EASY_AUTH_ENTRA_APP_OBJECT_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
    $state.Env.EASY_AUTH_ENTRA_APP_CREATED = 'false'
    $state.Calls.Clear()

    & $preDown

    $state.Calls | Should -Contain "DELETE Azure role $($state.CreatedAzure[0])"
    ($state.Calls -join [Environment]::NewLine) | Should -Match "DELETE .*endpoints/$($state.EndpointId)\?"
    @($state.Calls | Where-Object { $_ -match '^DELETE .*applications/|^SAVE' }).Count | Should -Be 0
    @($state.Calls | Where-Object { $_ -like 'UNEXPECTED*' }).Count | Should -Be 0
  }

  It 'holds an unknown Azure creation result and never writes a guessed role assignment ID' {
    $state = $global:AdoHook
    $state.UnknownAzure = $true
    { & $setup @setupParams } | Should -Throw '*receipt.unknownCreation*'
    $state.CreatedAzure.Count | Should -Be 1
    $state.Env.ContainsKey('AZDO_BASE_ROLE_ASSIGNMENT_IDS') | Should -BeFalse
    $state.Calls.Clear()
    & $preDown
    @($state.Calls | Where-Object { $_ -like 'DELETE Azure role*' }).Count | Should -Be 0
  }

  It 'retains only the returned Graph receipt if a later grant result is unknown' {
    $state = $global:AdoHook
    $state.DenyReader = $false
    $state.UnknownGraphPost = 2
    $state.GraphAssignments.Add([pscustomobject]@{
        principalId = $state.WorkloadPrincipal.id
        resourceId = $state.GraphPrincipal.id
        appRoleId = $state.GraphPrincipal.appRoles[0].id
        id = 'reused-graph'
      })
    { & $setup @setupParams -PermissionProfile Minimal -ApproveGraphGrantChanges } | Should -Throw '*receipt.unknownCreation*'
    $state.GraphPosts | Should -Be 2
    $state.Env.AZDO_CREATED_APP_ROLE_ASSIGNMENTS | Should -BeExactly "$($state.WorkloadPrincipal.id)/new-graph-1"
    $state.Calls.Clear()
    & $preDown
    $state.Calls | Should -Contain "DELETE https://graph.microsoft.com/v1.0/servicePrincipals/$($state.WorkloadPrincipal.id)/appRoleAssignments/new-graph-1"
    @($state.Calls | Where-Object { $_ -match 'DELETE .*reused-graph|DELETE .*applications/' }).Count | Should -Be 0
  }

  It 'does not PUT optional Azure Reader after the inventory returns 403' {
    $state = $global:AdoHook
    $state.DenyReader = $false
    $state.DeniedOptionalScope = '/providers/Microsoft.Management/managementGroups/team'
    foreach ($role in $state.GraphPrincipal.appRoles) {
      $state.GraphAssignments.Add([pscustomobject]@{
          principalId = $state.WorkloadPrincipal.id
          resourceId = $state.GraphPrincipal.id
          appRoleId = $role.id
          id = "reused-$($role.id)"
        })
    }
    { & $setup @setupParams -PermissionProfile Minimal -IncludeAzure -AzureScopes $state.DeniedOptionalScope } |
      Should -Throw '*rbac.roleAssignmentReadFailed*'
    $state.Calls | Should -Contain "GET $($state.DeniedOptionalScope)/providers/Microsoft.Authorization/roleAssignments?`$filter=atScope()&api-version=2022-04-01"
    @($state.Calls | Where-Object { $_ -like "PUT $($state.DeniedOptionalScope)/*" }).Count | Should -Be 0
  }

  It 'records all three Exchange creation IDs before interruption and removes them independently' {
    $state = $global:AdoHook
    $state.DenyReader = $false
    $state.DeniedOptionalScope = '/providers/Microsoft.Management/managementGroups/team'
    foreach ($role in $state.GraphPrincipal.appRoles) {
      $state.GraphAssignments.Add([pscustomobject]@{
          principalId = $state.WorkloadPrincipal.id
          resourceId = $state.GraphPrincipal.id
          appRoleId = $role.id
          id = "reused-$($role.id)"
        })
    }
    { & $setup @setupParams -PermissionProfile Minimal -IncludeExchange -ApproveGraphGrantChanges -IncludeAzure -AzureScopes $state.DeniedOptionalScope } |
      Should -Throw '*rbac.roleAssignmentReadFailed*'
    $state.Env.AZDO_CREATED_APP_ROLE_ASSIGNMENTS | Should -BeExactly "$($state.WorkloadPrincipal.id)/new-graph-1"
    $state.Env.EXO_CREATED_SP_MAPPING_IDS | Should -BeExactly $state.CreatedMappingId
    $state.Env.EXO_CREATED_RBAC_ASSIGNMENT_IDS | Should -BeExactly $state.CreatedExchangeRoleId
    $state.Calls.Clear()
    & $preDown
    $state.Calls | Should -Contain "DELETE https://graph.microsoft.com/v1.0/servicePrincipals/$($state.WorkloadPrincipal.id)/appRoleAssignments/new-graph-1"
    $state.Calls | Should -Contain "DELETE Exchange role $($state.CreatedExchangeRoleId)"
    $state.Calls | Should -Contain "DELETE Exchange mapping $($state.CreatedMappingId)"
  }

  It 'deletes only the owned Easy Auth app and exact grant receipts in a group with reused resources' {
    $state = $global:AdoHook
    $ownedEasyAuth = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
    $reusedEasyAuth = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
    $ownedRole = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc'
    $ownedMapping = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd'
    $mappingWithReusedRole = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee'
    $replacement = 'ffffffff-ffff-4fff-8fff-ffffffffffff'
    $oldMapping = '00000000-0000-4000-8000-000000000001'
    $state.Mappings = @(
      [pscustomobject]@{ Guid = $ownedMapping; ObjectId = $state.WorkloadPrincipal.id }
      [pscustomobject]@{ Guid = $mappingWithReusedRole; ObjectId = $state.SharedMappingPrincipal }
      [pscustomobject]@{ Guid = $replacement; ObjectId = $state.OperatorId }
    )
    $state.Env.INCLUDE_WEB_APP = 'true'
    $state.Env.EASY_AUTH_ENTRA_APP_CREATED = 'true'
    $state.Env.EASY_AUTH_ENTRA_APP_OBJECT_ID = $ownedEasyAuth
    $state.Env.EASY_AUTH_ENTRA_APP_CLIENT_ID = $reusedEasyAuth
    $state.Env.EASY_AUTH_CREATED_OAUTH2_GRANT_IDS = 'owned-viewer-grant'
    $state.Env.AZDO_WORKLOAD_APP_CREATED = 'false'
    $state.Env.AZDO_WORKLOAD_APP_OBJECT_ID = $state.WorkloadApp.id
    $state.Env.AZDO_WORKLOAD_SERVICE_PRINCIPAL_OBJECT_ID = $state.WorkloadPrincipal.id
    $state.Env.AZDO_CREATED_APP_ROLE_ASSIGNMENTS = "$($state.WorkloadPrincipal.id)/owned-graph;$($state.WorkloadPrincipal.id)/owned-exo"
    $state.Env.AZDO_GRAPH_ROLE_ASSIGNMENT_IDS = 'old-inventory-not-a-receipt'
    $state.Env.EXO_CREATED_RBAC_ASSIGNMENT_IDS = $ownedRole
    $state.Env.EXO_CREATED_SP_MAPPING_IDS = "$ownedMapping;$mappingWithReusedRole;$oldMapping"

    & $preDown

    $expectedDeletes = @(
      "DELETE https://graph.microsoft.com/v1.0/applications/$ownedEasyAuth"
      "DELETE https://graph.microsoft.com/v1.0/servicePrincipals/$($state.WorkloadPrincipal.id)/appRoleAssignments/owned-graph"
      "DELETE https://graph.microsoft.com/v1.0/servicePrincipals/$($state.WorkloadPrincipal.id)/appRoleAssignments/owned-exo"
      'DELETE https://graph.microsoft.com/v1.0/oauth2PermissionGrants/owned-viewer-grant'
      "DELETE Exchange role $ownedRole"
      "DELETE Exchange mapping $ownedMapping"
    )
    $actualDeletes = @($state.Calls | Where-Object { $_ -like 'DELETE*' })
    $actualDeletes.Count | Should -Be $expectedDeletes.Count
    foreach ($call in $expectedDeletes) { $actualDeletes | Should -Contain $call }
    @($state.Calls | Where-Object { $_ -match '^UNEXPECTED|^SAVE|GET .*/sites' }).Count | Should -Be 0
  }

  It 'validates two fresh rollback downloads and stops on a failing download even when the bytes match' {
    $doc = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'docs/maester-300-lab-acceptance.md')
    $archiveCode = [regex]::Match($doc, '(?ms)^\$verifiedArchiveBlobs = .*?^\x60\x60\x60').Value
    $archiveCode | Should -Not -BeNullOrEmpty
    $verifyArchives = [scriptblock]::Create($archiveCode.TrimEnd([char]96))
    $LabDir = $TestDrive
    $receipts300Dir = $TestDrive
    $storageName = 'teststore'
    $runId = 123
    $run2Id = 124
    foreach ($buildId in $runId, $run2Id) {
      $blob = "report-$buildId.html.gz"
      $stalePath = Join-Path $LabDir "retained-300-$buildId-$blob"
      [IO.File]::WriteAllText($stalePath, $blob)
      @{
        BuildId = $buildId
        Publication = @{ ArchiveBlob = $blob }
        Assessment = @{ ArchiveGzipSha256 = (Get-FileHash -LiteralPath $stalePath).Hash.ToLowerInvariant() }
      } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $receipts300Dir "receipt-300-$buildId.json")
    }

    & $verifyArchives
    $state = $global:AdoHook
    $state.Downloads.Count | Should -Be 2
    $state.Downloads[0].Blob | Should -Be 'report-123.html.gz'
    $state.Downloads[1].Blob | Should -Be 'report-124.html.gz'
    $state.DownloadExitCode = 1
    { & $verifyArchives } | Should -Throw '*Fresh download*failed*'
    $state.Downloads.Count | Should -Be 3
    @($state.Downloads | Where-Object Existed).Count | Should -Be 0
    @($state.Downloads.Path | Sort-Object -Unique).Count | Should -Be 3
  }
}
