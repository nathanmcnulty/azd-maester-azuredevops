Describe 'Locked Maester 2.2 recommendation discovery' {
  BeforeAll {
    $runner = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    $ast = [Management.Automation.Language.Parser]::ParseFile($runner, [ref]$null, [ref]$null)
    foreach ($name in 'Repair-MaesterRecommendationDiscovery', 'Copy-MaesterRecommendationSuite') {
      $definition = $ast.Find({
        param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name
      }, $true)
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    $relativePath = 'Maester/Entra/Test-EntraRecommendations.Tests.ps1'
    $sourceRoot = Join-Path $TestDrive 'source'
    $sourceFile = Join-Path $sourceRoot $relativePath
    $null = New-Item -ItemType Directory -Path (Split-Path $sourceFile) -Force
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/Maester220Recommendations.ps1') -Destination $sourceFile
    $stageRoot = Join-Path $TestDrive 'stage'
    $null = New-Item -ItemType Directory -Path $stageRoot
    $privateFile = Join-Path (Copy-MaesterRecommendationSuite -SourcePath $sourceRoot -StageRoot $stageRoot) $relativePath
    $worker = Join-Path $TestDrive 'run.ps1'
    @'
param([string]$Suite, [string]$Mode, [string]$PesterPath)
$ErrorActionPreference = 'Stop'
Import-Module $PesterPath
function Get-MgContext { @{ Environment = 'Global' } }
function Get-MgEnvironment { param($Name); @{ GraphEndpoint = 'https://graph.microsoft.com' } }
function Get-MtLicenseInformation { param($Product); 'P2' }
function Add-MtTestResultDetail { param($Description, $Severity, $Result) }
function Invoke-MgGraphRequest {
  [CmdletBinding()]
  param([string]$Method, [uri]$Uri, [string]$OutputType)

  if ($Uri.Host -cne 'graph.microsoft.com' -or $Method -cne 'GET' -or $OutputType -cne 'Hashtable') {
    throw 'unexpected Graph request'
  }
  if ($Mode -ceq 'Empty') { return @{value = @()} }
  if ($Mode -ceq 'Malformed') { return @{value = $null} }
  $id = if ($Uri.Query -ceq '?cursor=second') { 'second' } else { 'first' }
  if ($Mode -ceq 'LateDenied' -and $id -ceq 'second') {
    throw [Net.Http.HttpRequestException]::new('fixture denial', $null, [Net.HttpStatusCode]::Forbidden)
  }
  $page = @{value = @(@{id = "tenant_$id"; displayName = $id; recommendationType = $id; status = 'active'; priority = 'high'; actionSteps = @(); benefits = 'fixture policy'})}
  if ($id -ceq 'first') {
    $page['@odata.nextLink'] = 'https://graph.microsoft.com/beta/directory/recommendations?cursor=second'
  }
  $page
}
$config = New-PesterConfiguration
$config.Run.Path = $Suite
$config.Run.PassThru = $true
$config.TestRegistry.Enabled = $false
$config.Output.Verbosity = 'None'
$result = Invoke-Pester -Configuration $config
@{
  Tests = $result.TotalCount
  Failed = $result.FailedCount
  DiscoveryErrors = $result.FailedContainersCount + $result.FailedBlocksCount
} | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath $worker
  }

  It 'preserves the shipped suite and verifies the private compatibility copy' {
    (Get-FileHash -LiteralPath $sourceFile).Hash | Should -Be '3895AFC4BF6FC39133EB1D8E249B83740C529D41C7B67B952C0D9406C20547A6'
    (Get-FileHash -LiteralPath $privateFile).Hash | Should -Be '55223C90250D8BDEC6DA9AC1886092C4935CD7EC670CF19B8CBB9A0CF6BB073A'
  }

  It 'refuses unrecognized source before patching' {
    $tampered = Join-Path $TestDrive 'tampered'
    $destination = Join-Path $tampered $relativePath
    $null = New-Item -ItemType Directory -Path (Split-Path $destination) -Force
    Set-Content -LiteralPath $destination -Value 'BeforeDiscovery {}'
    { Repair-MaesterRecommendationDiscovery -TestsPath $tampered } | Should -Throw '*recommendationSourceUnrecognized*'
    (Get-Content -LiteralPath $destination) | Should -BeExactly 'BeforeDiscovery {}'
  }

  It 'reconciles discovery for <Mode>' -ForEach @(
    @{ Mode = 'Empty'; Tests = 0; Findings = 0; Errors = 0 }
    @{ Mode = 'Complete'; Tests = 2; Findings = 2; Errors = 0 }
    @{ Mode = 'LateDenied'; Tests = 0; Findings = 0; Errors = 1 }
    @{ Mode = 'Malformed'; Tests = 0; Findings = 0; Errors = 1 }
  ) {
    $receipt = & pwsh -NoProfile -File $worker -Suite $privateFile -Mode $Mode -PesterPath (Get-Module Pester).Path
    $LASTEXITCODE | Should -Be 0
    $run = $receipt | ConvertFrom-Json
    $run.Tests | Should -Be $Tests
    $run.Failed | Should -Be $Findings
    $run.DiscoveryErrors | Should -Be $Errors
  }
}
