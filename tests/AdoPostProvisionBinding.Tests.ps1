Describe 'Actual Azure DevOps postprovision entrypoint target binding' {
  BeforeAll {
    $source = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Run-AzdPostProvision.ps1'
    $script:project = (New-Item -ItemType Directory (Join-Path $TestDrive 'checkout')).FullName
    $scripts = (New-Item -ItemType Directory (Join-Path $script:project 'scripts')).FullName
    Copy-Item -LiteralPath $source -Destination $scripts
    $vendor = Join-Path $scripts 'vendor/Azd.MaesterHooks'
    New-Item -ItemType Directory -Path $vendor -Force | Out-Null
    Copy-Item (Join-Path (Split-Path $source -Parent) 'vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') $vendor
    $script:entry = Join-Path $scripts 'Run-AzdPostProvision.ps1'
    Set-Content -LiteralPath (Join-Path $scripts 'Setup-PostDeploy.ps1') -Value @'
param($SubscriptionId,$TenantId,$EnvironmentName,$ResourceGroupName,$PermissionProfile)
$global:AdoPostProvisionFixture.SetupCalls.Add($PSBoundParameters)
return $PSBoundParameters
'@
    function azd {
      $fixture = $global:AdoPostProvisionFixture
      if ((Get-Location).Path -cne $fixture.Project) { throw 'azd read used the wrong project root.' }
      $command = $args -join ' '
      $fixture.Reads.Add($command)
      $global:LASTEXITCODE = 0
      switch -CaseSensitive ($command) {
        'env get-values --output json -e selected' { $fixture.Selected | ConvertTo-Json -Compress }
        'env get-values --output json' { $fixture.Default | ConvertTo-Json -Compress }
        default { throw "Unexpected azd call: $command" }
      }
    }
  }

  BeforeEach {
    $script:ambient = @{}
    foreach ($name in @('AZURE_ENV_NAME','AZURE_SUBSCRIPTION_ID','AZURE_TENANT_ID','AZURE_RESOURCE_GROUP','PERMISSION_PROFILE','SECURITY_GROUP_OBJECT_ID','SECURITY_GROUP_DISPLAY_NAME','EASY_AUTH_SECURITY_GROUP_OBJECT_ID')) {
      $script:ambient[$name] = [Environment]::GetEnvironmentVariable($name)
      [Environment]::SetEnvironmentVariable($name, $null)
    }
    $global:AdoPostProvisionFixture = @{
      Project = $script:project
      Selected = @{
        AZURE_ENV_NAME = 'selected'; AZURE_SUBSCRIPTION_ID = '11111111-1111-4111-8111-111111111111'
        AZURE_TENANT_ID = '22222222-2222-4222-8222-222222222222'; AZURE_RESOURCE_GROUP = 'rg-selected'
      }
      Default = @{
        AZURE_ENV_NAME = 'other'; AZURE_SUBSCRIPTION_ID = '33333333-3333-4333-8333-333333333333'
        AZURE_TENANT_ID = '44444444-4444-4444-8444-444444444444'; AZURE_RESOURCE_GROUP = 'rg-other'
      }
      Reads = [Collections.Generic.List[string]]::new()
      SetupCalls = [Collections.Generic.List[object]]::new()
    }
  }

  AfterEach {
    foreach ($name in $script:ambient.Keys) { [Environment]::SetEnvironmentVariable($name, $script:ambient[$name]) }
    Remove-Variable AdoPostProvisionFixture -Scope Global
  }

  It 'passes the exact named target from its project root to setup' {
    Push-Location -LiteralPath $TestDrive
    try {
      $result = & $script:entry -EnvironmentName 'selected'
      (Get-Location).Path | Should -BeExactly $TestDrive
    } finally { Pop-Location }
    $f = $global:AdoPostProvisionFixture
    $f.Reads | Should -Be @('env get-values --output json -e selected')
    $f.SetupCalls.Count | Should -Be 1
    $result.EnvironmentName | Should -BeExactly $f.Selected.AZURE_ENV_NAME
    $result.SubscriptionId | Should -BeExactly $f.Selected.AZURE_SUBSCRIPTION_ID
    $result.TenantId | Should -BeExactly $f.Selected.AZURE_TENANT_ID
    $result.ResourceGroupName | Should -BeExactly $f.Selected.AZURE_RESOURCE_GROUP
    $result.PermissionProfile | Should -BeExactly 'Extended'
  }

  It 'forwards a saved Minimal profile and blocks a contradictory explicit override' {
    $f = $global:AdoPostProvisionFixture
    $f.Selected.PERMISSION_PROFILE = 'Minimal'
    (& $script:entry -EnvironmentName 'selected').PermissionProfile | Should -BeExactly 'Minimal'
    { & $script:entry -EnvironmentName 'selected' -PermissionProfile 'Extended' } | Should -Throw '*profile differs from the selected azd environment*'
    $f.SetupCalls.Count | Should -Be 1
  }

  It 'discovers and validates the current selection when no environment name is supplied' {
    $result = & $script:entry
    $f = $global:AdoPostProvisionFixture
    $f.Reads | Should -Be @('env get-values --output json')
    $result.EnvironmentName | Should -BeExactly $f.Default.AZURE_ENV_NAME
    $result.SubscriptionId | Should -BeExactly $f.Default.AZURE_SUBSCRIPTION_ID
  }

  It 'rejects an ambient selection conflict before reading azd or entering setup' {
    $env:AZURE_ENV_NAME = 'other'
    { & $script:entry -EnvironmentName 'selected' } | Should -Throw '*process AZURE_ENV_NAME differs*'
    $f = $global:AdoPostProvisionFixture
    $f.Reads.Count | Should -Be 0
    $f.SetupCalls.Count | Should -Be 0
  }

  It 'rejects an environment name containing a relative path before reading azd or entering setup' {
    { & $script:entry -EnvironmentName '../selected' } | Should -Throw '*safe azd environment name*'
    $f = $global:AdoPostProvisionFixture
    $f.Reads.Count | Should -Be 0
    $f.SetupCalls.Count | Should -Be 0
  }

  It 'rejects a mismatched or array-valued environment response before entering setup: <Mode>' -ForEach @(
    @{ Mode = 'different' }, @{ Mode = 'array' }
  ) {
    $f = $global:AdoPostProvisionFixture
    if ($Mode -ceq 'array') { $f.Selected.AZURE_ENV_NAME = @('selected') }
    else { $f.Selected.AZURE_ENV_NAME = 'SELECTED' }
    { & $script:entry -EnvironmentName 'selected' } | Should -Throw '*could not verify the selected azd environment identity*'
    $f.SetupCalls.Count | Should -Be 0
  }

  It 'rejects conflicting or non-scalar azd target values before entering setup: <Case>' -ForEach @(
    @{ Case = 'ambient subscription'; TargetKey = 'AZURE_SUBSCRIPTION_ID'; Mode = 'ambient' }
    @{ Case = 'array subscription'; TargetKey = 'AZURE_SUBSCRIPTION_ID'; Mode = 'array' }
    @{ Case = 'ambient tenant'; TargetKey = 'AZURE_TENANT_ID'; Mode = 'ambient' }
    @{ Case = 'array tenant'; TargetKey = 'AZURE_TENANT_ID'; Mode = 'array' }
    @{ Case = 'ambient group'; TargetKey = 'AZURE_RESOURCE_GROUP'; Mode = 'ambient' }
    @{ Case = 'array group'; TargetKey = 'AZURE_RESOURCE_GROUP'; Mode = 'array' }
  ) {
    $f = $global:AdoPostProvisionFixture
    if ($Mode -ceq 'ambient') { [Environment]::SetEnvironmentVariable($TargetKey, 'other') }
    else { $f.Selected[$TargetKey] = @($f.Selected[$TargetKey]) }
    { & $script:entry -EnvironmentName 'selected' } | Should -Throw "*selected azd target field $TargetKey*"
    $f.SetupCalls.Count | Should -Be 0
  }
}
