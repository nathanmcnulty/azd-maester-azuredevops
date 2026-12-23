BeforeAll {
  $scripts = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts'
  $vendor = Join-Path $scripts 'vendor/Azd.MaesterHooks'
  Import-Module (Join-Path $vendor 'Maester-InfrastructureOwnership.psm1') -Force
  Import-Module (Join-Path $vendor 'Maester-PreProvision.psm1') -Force
  Import-Module (Join-Path $vendor 'Maester-SetupHelpers.psm1')
  $script:entrypoint = Join-Path $scripts 'Run-AzdPreProvision.ps1'
  $script:sourceScripts = $scripts
  $script:sharedOwnership = (Get-Command Invoke-MaesterPreProvision -Module Maester-PreProvision).Parameters.ContainsKey('BeforeOwnership')
  $script:originalAzd = (Get-Command azd -CommandType Function -ErrorAction SilentlyContinue)?.ScriptBlock
  function global:azd { throw 'Unexpected azd call outside the offline fixture.' }

  function Invoke-AdoPreProvisionFixture {
    param([string]$EnvironmentName = 'preflight-test', [switch]$PreUp)
    $fixture = $global:AdoPreProvisionFixture
    function azd {
      $f = $global:AdoPreProvisionFixture
      $command = $args -join ' '
      if ($command -ceq 'version') { $global:LASTEXITCODE = 0; return 'azd version 1.23.5' }
      if ($command -cnotin @('env get-values -e preflight-test --output json', 'env get-values --output json -e preflight-test', 'env get-values --output json')) {
        throw "Unexpected azd request: $command"
      }
      if ((Get-Location).Path -cne $f.Root) { throw 'azd read did not use the consumer checkout.' }
      $global:LASTEXITCODE = 0
      if ($f.RawPreflight -and $command -ceq 'env get-values --output json -e preflight-test') { return $f.RawPreflight }
      $values = @{} + $f.Values
      if ($command -ceq 'env get-values --output json') { $values.AZURE_ENV_NAME = $f.CurrentEnvironmentName }
      $values | ConvertTo-Json -Compress
    }
    function az {
      $f = $global:AdoPreProvisionFixture
      if (($args -join ' ') -cne "account get-access-token --subscription $($f.SubscriptionId) --resource 499b84ac-1321-427f-aa17-267ca6975798 --query accessToken -o tsv") {
        throw 'Unexpected Azure CLI request.'
      }
      $global:LASTEXITCODE = 0
      $f.Events.Add('ado-token')
      'offline-fixture'
    }
    # The actual imported modules remain loaded with their provider doubles.
    function Import-Module {
      [CmdletBinding()]
      param([Parameter(Position = 0)][string]$Name, [switch]$Force)
      if ($Name -notmatch 'Maester-(PreProvision|InfrastructureOwnership|SetupHelpers)[.]psm1$') {
        throw "Unexpected entrypoint import: $Name"
      }
    }
    if ($PreUp) {
      & (Join-Path $script:sourceScripts 'Run-AzdPreUp.ps1') -EnvironmentName $EnvironmentName
    } else {
      & $script:entrypoint -EnvironmentName $EnvironmentName -TenantId $fixture.TenantId -SubscriptionId $fixture.SubscriptionId
    }
  }
}

AfterAll {
  if ($null -ne $script:originalAzd) {
    Set-Item -LiteralPath function:global:azd -Value $script:originalAzd
  } else {
    Remove-Item -LiteralPath function:global:azd
  }
}

Describe 'Actual Azure DevOps preprovision entrypoint target binding' {
  BeforeEach {
    $root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    Copy-Item -LiteralPath (Join-Path (Split-Path $script:sourceScripts -Parent) 'infra') -Destination $root -Recurse
    $tenant = '11111111-1111-4111-8111-111111111111'
    $subscription = '22222222-2222-4222-8222-222222222222'
    $global:AdoPreProvisionFixture = @{
      Root = $root
      ScriptsRoot = $script:sourceScripts
      TenantId = $tenant
      SubscriptionId = $subscription
      GroupId = "/subscriptions/$subscription/resourceGroups/rg-preflight-test"
      Values = @{
        AZURE_ENV_NAME = 'preflight-test'
        AZURE_TENANT_ID = $tenant
        AZURE_SUBSCRIPTION_ID = $subscription
        AZURE_RESOURCE_GROUP = 'rg-preflight-test'
        AZURE_LOCATION = 'westeurope'
        AZDO_ORGANIZATION = 'offline'
        AZDO_PROJECT = 'fixture'
        AZDO_REPOSITORY = 'repo'
      }
      Events = [Collections.Generic.List[string]]::new()
      DenyProject = $false
      RepositoryExists = $true
      PermissionResponse = $null
      RawPreflight = ''
      CurrentEnvironmentName = 'preflight-test'
    }
    $script:ambient = @{}
    foreach ($name in @('AZURE_ENV_NAME','AZURE_TENANT_ID','AZURE_SUBSCRIPTION_ID','AZURE_RESOURCE_GROUP','AZURE_LOCATION')) {
      $script:ambient[$name] = [Environment]::GetEnvironmentVariable($name)
      [Environment]::SetEnvironmentVariable($name, $null)
    }
    Mock Split-Path { $global:AdoPreProvisionFixture.Root } -ParameterFilter { $Parent -and $Path -ceq $global:AdoPreProvisionFixture.ScriptsRoot }
    Mock Import-Module -ModuleName Maester-PreProvision {} -ParameterFilter { $Name -like '*Maester-SetupHelpers.psm1' }
    Mock azd -ModuleName Maester-PreProvision { 'azd version 1.23.5' }
    Mock Test-ModuleAvailable -ModuleName Maester-PreProvision { $true }
    Mock Get-AzCliSubscriptionContext -ModuleName Maester-PreProvision { @{ id = $SubscriptionId; tenantId = $TenantId; state = 'Enabled' } }
    Mock Get-AzCliSubscriptionContext -ModuleName Maester-InfrastructureOwnership { @{ id = $SubscriptionId; tenantId = $TenantId; state = 'Enabled' } }
    Mock Invoke-MaesterUpWizard -ModuleName Maester-PreProvision {
      $f = $global:AdoPreProvisionFixture
      if ((Get-Location).Path -cne $f.Root) { throw 'Wizard did not use the consumer checkout.' }
      if ($EnvironmentName -cne 'preflight-test' -and $env:AZURE_ENV_NAME -cne 'preflight-test') {
        throw 'Wizard did not receive the selected environment.'
      }
      if ($MaesterVersion -cne '2.2.0') { throw 'Wizard did not receive the locked runtime contract.' }
      $f.Values.PERMISSION_PROFILE = $ExpectedPermissionProfile
      $f.Events.Add('wizard')
    }
    Mock Invoke-MaesterUpWizard -ModuleName Maester-PreProvision {
      $f = $global:AdoPreProvisionFixture
      if ((Get-Location).Path -cne $f.Root -or $EnvironmentName -cne 'preflight-test') { throw 'Configuration wizard received a different target.' }
      if ($MaesterVersion -cne '2.2.0') { throw 'Configuration did not receive the locked runtime contract.' }
      $f.Values.PERMISSION_PROFILE = $ExpectedPermissionProfile
      $f.Events.Add('configure-wizard')
    } -ParameterFilter { -not $UseSavedConfiguration }
    if ($script:sharedOwnership) {
      Mock Test-InteractiveWizard -ModuleName Maester-PreProvision { $true }
    }
    Mock Set-MaesterInfrastructureResourceGroup -ModuleName Maester-InfrastructureOwnership {}
    Mock Get-MaesterInfrastructureEnvironment -ModuleName Maester-InfrastructureOwnership {
      param($EnvironmentName, $ProjectRoot)
      $f = $global:AdoPreProvisionFixture
      if ($EnvironmentName -cne 'preflight-test' -or $ProjectRoot -cne $f.Root) { throw 'Unexpected infrastructure environment target.' }
      @{} + $f.Values
    }
    Mock Invoke-MaesterInfrastructureArm -ModuleName Maester-InfrastructureOwnership {
      param($Context, $Method, $Path, $Body)
      $f = $global:AdoPreProvisionFixture
      if ($Path -cne "$($f.GroupId)?api-version=2021-04-01") { throw 'Unexpected ARM target.' }
      $f.Events.Add("arm-$Method")
      if ($Method -ceq 'GET') { return @{ StatusCode = 404; Value = @{ error = @{ code = 'ResourceGroupNotFound' } } } }
      if ($Method -cne 'PUT' -or $Body.location -cne 'westeurope') { throw 'Unexpected ARM request.' }
      @{ StatusCode = 201; Value = @{ id = $f.GroupId; tags = $Body.tags } }
    }
    Mock Invoke-RestMethod {
      $f = $global:AdoPreProvisionFixture
      if ($Method -ne 'GET') { throw 'Unexpected provider mutation.' }
      switch -Exact ([string]$Uri) {
        'https://dev.azure.com/offline/_apis/projects/fixture?api-version=7.1' {
          $f.Events.Add('ado-project')
          if ($f.DenyProject) { throw 'Synthetic ADO project denial.' }
          return @{ id = '33333333-3333-4333-8333-333333333333' }
        }
        'https://dev.azure.com/offline/fixture/_apis/git/repositories?api-version=7.1-preview.1' {
          $f.Events.Add('ado-repos')
          return @{ value = @(if ($f.RepositoryExists) { @{ name = 'repo' } }) }
        }
        'https://dev.azure.com/offline/_apis/permissions/2e9eb7ed-3c0a-47d4-87c1-0ffdd275fd87/256?tokens=repoV2%2F33333333-3333-4333-8333-333333333333&alwaysAllowAdministrators=false&api-version=7.1' {
          $f.Events.Add('ado-permission')
          return $f.PermissionResponse
        }
        default { throw "Unexpected HTTP request: $Uri" }
      }
    }
  }

  AfterEach {
    foreach ($name in $script:ambient.Keys) { [Environment]::SetEnvironmentVariable($name, $script:ambient[$name]) }
    Remove-Variable AdoPreProvisionFixture -Scope Global
  }

  It 'uses the named project from a different working directory and initializes ownership exactly once after ADO preflight' {
    Push-Location -LiteralPath $TestDrive
    try { Invoke-AdoPreProvisionFixture } finally { Pop-Location }
    $f = $global:AdoPreProvisionFixture
    $f.Events | Should -Be @('wizard','ado-token','ado-project','ado-repos','arm-GET','arm-PUT')
    $receipt = Get-Content -LiteralPath (Join-Path $f.Root '.azure/preflight-test/maester-infrastructure-ownership.json') -Raw | ConvertFrom-Json
    $receipt.binding.environmentName | Should -BeExactly 'preflight-test'
    $receipt.binding.resourceGroupId | Should -BeExactly $f.GroupId
    $receipt.state | Should -BeExactly 'Created'
    $receipt.createStatus | Should -Be 201
  }

  It 'rejects <name> create permission before ARM ownership' -ForEach @(
    @{ name = 'string false'; response = [pscustomobject]@{ value = @('false') } }
    @{ name = 'string true'; response = [pscustomobject]@{ value = @('true') } }
    @{ name = 'scalar true'; response = [pscustomobject]@{ value = $true } }
    @{ name = 'multiple values'; response = [pscustomobject]@{ value = @($true, $false) } }
    @{ name = 'missing value'; response = [pscustomobject]@{} }
    @{ name = 'null response'; response = $null }
  ) {
    $f = $global:AdoPreProvisionFixture
    $f.RepositoryExists = $false
    $f.PermissionResponse = $response
    { Invoke-AdoPreProvisionFixture } | Should -Throw '*did not contain one Boolean result*'
    $f.Events | Should -Be @('wizard','ado-token','ado-project','ado-repos','ado-permission')
    Test-Path (Join-Path $f.Root '.azure/preflight-test/maester-infrastructure-ownership.json') | Should -BeFalse
  }

  It 'uses the explicit Boolean create permission <allowed>' -ForEach @($true, $false) {
    $allowed = $_
    $f = $global:AdoPreProvisionFixture
    $f.RepositoryExists = $false
    $f.PermissionResponse = [pscustomobject]@{ value = @($allowed) }
    if ($allowed) {
      Invoke-AdoPreProvisionFixture
      $f.Events | Should -Be @('wizard','ado-token','ado-project','ado-repos','ado-permission','arm-GET','arm-PUT')
    } else {
      { Invoke-AdoPreProvisionFixture } | Should -Throw '*cannot create Git repositories*'
      $f.Events | Should -Be @('wizard','ado-token','ado-project','ado-repos','ado-permission')
    }
  }

  It 'rejects duplicate selected settings during ADO preflight before the token or ARM ownership' {
    $f = $global:AdoPreProvisionFixture
    $f.RawPreflight = ($f.Values | ConvertTo-Json -Compress).TrimEnd('}') + ',"azdo_organization":"other"}'
    { Invoke-AdoPreProvisionFixture } | Should -Throw '*duplicate keys*'
    $f.Events | Should -Be @('wizard')
    Test-Path (Join-Path $f.Root '.azure/preflight-test/maester-infrastructure-ownership.json') | Should -BeFalse
  }

  It 'leaves no ownership receipt and performs no ARM request when ADO preflight is denied' {
    $f = $global:AdoPreProvisionFixture
    $f.DenyProject = $true
    { Invoke-AdoPreProvisionFixture } | Should -Throw '*Synthetic ADO project denial*'
    $f.Events | Should -Be @('wizard','ado-token','ado-project')
    Test-Path (Join-Path $f.Root '.azure/preflight-test/maester-infrastructure-ownership.json') | Should -BeFalse
  }

  It 'runs preup configuration against the named target and stops before infrastructure on a denied ADO preflight' {
    $f = $global:AdoPreProvisionFixture
    $f.DenyProject = $true
    { Invoke-AdoPreProvisionFixture -PreUp } | Should -Throw '*Synthetic ADO project denial*'
    $f.Events | Should -Be @('configure-wizard','ado-token','ado-project')
    Test-Path (Join-Path $f.Root '.azure/preflight-test/maester-infrastructure-ownership.json') | Should -BeFalse
  }

  It 'rejects saved Full before the wizard preflight or ownership' {
    $f = $global:AdoPreProvisionFixture
    $f.Values.PERMISSION_PROFILE = 'Full'
    { Invoke-AdoPreProvisionFixture } | Should -Throw '*requires permission profile Minimal or Extended*'
    $f.Events.Count | Should -Be 0
    Test-Path (Join-Path $f.Root '.azure/preflight-test/maester-infrastructure-ownership.json') | Should -BeFalse
  }

  It 'refuses a conflicting process selection before ADO or ARM' {
    $env:AZURE_ENV_NAME = 'wrong-environment'
    { Invoke-AdoPreProvisionFixture } | Should -Throw '*AZURE_ENV_NAME differs*'
    $global:AdoPreProvisionFixture.Events.Count | Should -Be 0
  }

  It 'refuses a different subscription before ADO or ARM' {
    $f = $global:AdoPreProvisionFixture
    $f.Values.AZURE_SUBSCRIPTION_ID = '44444444-4444-4444-8444-444444444444'
    $message = if ($script:sharedOwnership) { '*Explicit infrastructure target differs*' } else { '*selected Azure subscription and tenant*' }
    { Invoke-AdoPreProvisionFixture } | Should -Throw $message
    $f.Events.Count | Should -Be 0
  }

  It 'keeps a different current environment outside the wizard and ownership scope' {
    $f = $global:AdoPreProvisionFixture
    $f.CurrentEnvironmentName = 'wrong-environment'
    if ($script:sharedOwnership) {
      Invoke-AdoPreProvisionFixture
      $f.Events | Should -Be @('wizard','ado-token','ado-project','ado-repos','arm-GET','arm-PUT')
    } else {
      { Invoke-AdoPreProvisionFixture } | Should -Throw '*does not identify the selected azd environment*'
      $f.Events.Count | Should -Be 0
    }
  }
}
