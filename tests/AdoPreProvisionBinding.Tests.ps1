Describe 'Standalone 2.2 preprovision target binding' {
  BeforeAll {
    $source = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Run-AzdPreProvision.ps1'
    $script:project = (New-Item -ItemType Directory (Join-Path $TestDrive 'checkout')).FullName
    $scripts = New-Item -ItemType Directory (Join-Path $script:project 'scripts')
    $vendor = New-Item -ItemType Directory (Join-Path $scripts 'vendor/Azd.MaesterHooks')
    Copy-Item -LiteralPath $source -Destination $scripts
    $script:entry = Join-Path $scripts 'Run-AzdPreProvision.ps1'
    Set-Content -LiteralPath (Join-Path $vendor 'Maester-PreProvision.psm1') -Value @'
function Invoke-MaesterPreProvision {
  param($SolutionName,$SubscriptionId,$TenantId,$Location,[switch]$RequireGit,[switch]$RequireAdopsModule)
  $fixture = $global:AdoStandalonePreFixture
  if ((Get-Location).Path -cne $fixture.Project -or $env:AZURE_ENV_NAME -cne 'selected') {
    throw 'The legacy wizard received the wrong target.'
  }
  $fixture.Events.Add('wizard')
}
'@
    function azd {
      $f = $global:AdoStandalonePreFixture
      if ((Get-Location).Path -cne $f.Project) { throw 'azd read used the wrong project root.' }
      $command = $args -join ' '
      $f.Events.Add($command)
      $global:LASTEXITCODE = 0
      switch -CaseSensitive ($command) {
        'env get-values --output json' { $f.Current | ConvertTo-Json -Compress }
        'env get-values --output json -e selected' { $f.Selected | ConvertTo-Json -Compress }
        default { throw "Unexpected azd call: $command" }
      }
    }
    function az {
      $global:AdoStandalonePreFixture.Events.Add('ado-token')
      $global:LASTEXITCODE = 0
      'synthetic'
    }
  }

  BeforeEach {
    $script:ambient = @{}
    foreach ($name in @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID')) {
      $script:ambient[$name] = [Environment]::GetEnvironmentVariable($name)
      [Environment]::SetEnvironmentVariable($name, $null)
    }
    $script:subscription = '11111111-1111-4111-8111-111111111111'
    $script:tenant = '22222222-2222-4222-8222-222222222222'
    $values = @{
      AZURE_ENV_NAME = 'selected'; AZURE_SUBSCRIPTION_ID = $script:subscription; AZURE_TENANT_ID = $script:tenant
      AZDO_ORGANIZATION = 'fixture'; AZDO_PROJECT = 'project'; AZDO_REPOSITORY = 'repo'
    }
    $global:AdoStandalonePreFixture = @{
      Project = $script:project; Current = $values.Clone(); Selected = $values.Clone()
      Events = [Collections.Generic.List[string]]::new()
    }
    Mock Invoke-RestMethod {
      $global:AdoStandalonePreFixture.Events.Add('ado-read')
      if ([string]$Uri -like '*/_apis/projects/*') { return @{ id = 'fixture-project' } }
      if ([string]$Uri -like '*/_apis/git/repositories?*') { return @{ value = @(@{ name = 'repo' }) } }
      throw "Unexpected request: $Uri"
    }
  }

  AfterEach {
    foreach ($name in $script:ambient.Keys) { [Environment]::SetEnvironmentVariable($name, $script:ambient[$name]) }
    Remove-Variable AdoStandalonePreFixture -Scope Global
  }

  It 'validates the wizard target and rereads the selected project before ADO access' {
    Push-Location -LiteralPath $TestDrive
    try {
      & $script:entry -EnvironmentName 'selected' -SubscriptionId $script:subscription -TenantId $script:tenant
      (Get-Location).Path | Should -BeExactly $TestDrive
    } finally { Pop-Location }
    $global:AdoStandalonePreFixture.Events | Should -Be @(
      'env get-values --output json', 'wizard', 'env get-values --output json -e selected', 'ado-token', 'ado-read', 'ado-read'
    )
    $env:AZURE_ENV_NAME | Should -BeNullOrEmpty
  }

  It 'refuses an invalid wizard target before wizard or ADO access: <Field>' -ForEach @(
    @{ Field = 'AZURE_ENV_NAME' }, @{ Field = 'AZURE_SUBSCRIPTION_ID' }, @{ Field = 'AZURE_TENANT_ID' }
  ) {
    $f = $global:AdoStandalonePreFixture
    $f.Current[$Field] = @($f.Current[$Field])
    { & $script:entry -EnvironmentName 'selected' -SubscriptionId $script:subscription -TenantId $script:tenant } |
      Should -Throw '*Azure DevOps preflight response does not*'
    $f.Events | Should -Be @('env get-values --output json')
  }

  It 'rejects a changed named selection before requesting an ADO token' {
    $f = $global:AdoStandalonePreFixture
    $f.Selected.AZURE_SUBSCRIPTION_ID = '33333333-3333-4333-8333-333333333333'
    { & $script:entry -EnvironmentName 'selected' -SubscriptionId $script:subscription -TenantId $script:tenant } |
      Should -Throw '*selected Azure subscription and tenant*'
    $f.Events | Should -Be @('env get-values --output json', 'wizard', 'env get-values --output json -e selected')
  }
}
