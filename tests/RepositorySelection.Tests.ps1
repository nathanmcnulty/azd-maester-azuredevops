Describe 'Azure DevOps postprovision repository selection' {
  BeforeAll {
    $path = Join-Path $PSScriptRoot '../scripts/Setup-PostDeploy.ps1'
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
    $parseErrors | Should -BeNullOrEmpty
    $propertyReader = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-OptionalPropertyValue'
    }, $false)
    . ([scriptblock]::Create($propertyReader.Extent.Text))
    $statements = @($ast.EndBlock.Statements)
    $start = $statements | Where-Object { $_.Extent.Text.StartsWith('$projectId = ') } | Select-Object -First 1
    $finish = $statements | Where-Object { $_.Extent.Text -match "Write-Host `"Creating Entra application registration" } | Select-Object -First 1
    $start | Should -Not -BeNullOrEmpty
    $finish | Should -Not -BeNullOrEmpty
    $setupRegion = [scriptblock]::Create(($statements | Where-Object {
      $_.Extent.StartOffset -ge $start.Extent.StartOffset -and $_.Extent.StartOffset -lt $finish.Extent.StartOffset
    }).Extent.Text -join [Environment]::NewLine)

    function Get-EnvValue { param($Lines, $Name) $Lines[$Name] }
    function Assert-GraphAccess { param($TenantId, $Scopes) throw 'Unexpected Graph preflight.' }
    function Get-ADOPSRepository {
      [CmdletBinding()] param($Project, $Repository, $Organization)
      throw 'Unexpected repository read.'
    }
    function New-ADOPSRepository { param($Name, $Project, $Organization) throw 'Unexpected repository creation.' }
    function Get-ADOPSServiceConnection {
      [CmdletBinding()] param($Project, $Name, $Organization, [switch]$IncludeFailed)
      throw 'Unexpected service connection read.'
    }
    function New-ADOPSServiceConnection { throw 'Unexpected service connection creation.' }
    function Set-MaesterAzdEnvValue { param($EnvironmentName, $Name, $Value) throw 'Unexpected receipt write.' }
    function Invoke-MgGraphRequest { param($Method, $Uri) throw 'Unexpected Entra lookup.' }
    function Set-AdoRepositoryAuthorizedForPipelines { throw 'Unexpected repository authorization change.' }
    function Test-AdoServiceConnectionAuthorizedForPipelines { throw 'Unexpected service connection authorization change.' }
  }

  BeforeEach {
    $AdoOrganization = 'fixture-organization'
    $AdoProject = 'fixture-project'
    $AdoRepositoryName = 'explicit-repo'
    $AdoServiceConnectionName = 'fixture-connection'
    $TenantId = 'fixture-tenant'
    $SubscriptionId = 'fixture-subscription'
    $EnvironmentName = 'fixture'
    $ResourceGroupName = 'fixture-group'
    $projectInfo = [pscustomobject]@{ id = 'fixed-project' }
    $CreateRepositoryIfMissing = $true
    $envLines = @{}
    $script:providerRepo = [pscustomobject]@{
      id = 'explicit-id'
      name = 'explicit-repo'
      project = [pscustomobject]@{ id = 'fixed-project' }
      remoteUrl = 'https://example.invalid/explicit-repo'
    }
    Mock Assert-GraphAccess {}
    Mock Get-ADOPSRepository { $script:providerRepo }
    Mock New-ADOPSRepository { $script:providerRepo }
    Mock Set-MaesterAzdEnvValue {}
    Mock Get-ADOPSServiceConnection {
      [pscustomobject]@{
        id = 'fixture-connection-id'
        authorization = [pscustomobject]@{
          parameters = [pscustomobject]@{
            workloadIdentityFederationIssuer = 'https://example.invalid/issuer'
            workloadIdentityFederationSubject = 'fixture-subject'
          }
        }
      }
    }
    Mock Invoke-MgGraphRequest { throw 'Synthetic Entra lookup failure.' }
    Mock Set-AdoRepositoryAuthorizedForPipelines { throw 'Repository permission must remain intact.' }
    Mock Test-AdoServiceConnectionAuthorizedForPipelines { throw 'Service connection permission must remain intact.' }
  }

  It 'reuses only the explicit repository in the selected project' {
    { & $setupRegion } | Should -Throw '*Could not look up the Entra application*'
    Should -Invoke Get-ADOPSRepository -Exactly -Times 1 -ParameterFilter { $Repository -eq 'explicit-repo' }
    Should -Invoke New-ADOPSRepository -Exactly -Times 0
    Should -Invoke Set-MaesterAzdEnvValue -Exactly -Times 1 -ParameterFilter { $Name -eq 'AZDO_REPOSITORY_ID' -and $Value -eq 'explicit-id' }
  }

  It 'creates the requested name when absent and does not search for another empty repository' {
    Mock Get-ADOPSRepository { $null }
    { & $setupRegion } | Should -Throw '*Could not look up the Entra application*'
    Should -Invoke Get-ADOPSRepository -Exactly -Times 1
    Should -Invoke New-ADOPSRepository -Exactly -Times 1 -ParameterFilter { $Name -eq 'explicit-repo' }
    Should -Invoke Set-MaesterAzdEnvValue -Exactly -Times 1 -ParameterFilter { $Name -eq 'AZDO_REPOSITORY_CREATED' -and $Value -eq 'true' }
  }

  It 'rejects a provider response with a mismatched <Field> before changing permissions' -ForEach @(
    @{ Field = 'repository name' }
    @{ Field = 'project' }
  ) {
    if ($Field -eq 'project') { $script:providerRepo.project.id = 'different-project' }
    else { $script:providerRepo.name = 'different-empty-repository' }

    { & $setupRegion } | Should -Throw '*outside the selected project and repository name*'
    Should -Invoke Get-ADOPSServiceConnection -Exactly -Times 0
    Should -Invoke Set-AdoRepositoryAuthorizedForPipelines -Exactly -Times 0
    Should -Invoke Test-AdoServiceConnectionAuthorizedForPipelines -Exactly -Times 0
  }

  It 'leaves preexisting pipeline access intact if the Entra lookup fails' {
    { & $setupRegion } | Should -Throw '*Could not look up the Entra application*'
    Should -Invoke Assert-GraphAccess -Exactly -Times 1 -ParameterFilter { $TenantId -eq 'fixture-tenant' }
    Should -Invoke Invoke-MgGraphRequest -Exactly -Times 1 -ParameterFilter { $Method -eq 'GET' -and $Uri -like '*/applications?*' }
    Should -Invoke Set-AdoRepositoryAuthorizedForPipelines -Exactly -Times 0
    Should -Invoke Test-AdoServiceConnectionAuthorizedForPipelines -Exactly -Times 0
  }
}
