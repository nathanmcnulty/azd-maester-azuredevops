#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$work = [IO.Directory]::CreateTempSubdirectory('ado-custom-offline-').FullName
$global:AdoCustomTransportAttempts = 0
function Set-TransportTripwires {
  foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Connect-AzAccount','Connect-MgGraph','Invoke-MgGraphRequest','Send-MtMail','Send-MtTeamsMessage','Install-Module','az') {
    Set-Item "function:global:$command" -Value { $global:AdoCustomTransportAttempts++; throw 'OFFLINE_TRANSPORT_FORBIDDEN' }
  }
}
Set-TransportTripwires
try {
  Import-Module (Join-Path $repo 'scripts/Maester.CustomTests.psm1') -Force
  $source = Join-Path $work 'reviewed'
  $null = New-Item -ItemType Directory -Path $source
  @'
BeforeAll { . (Join-Path $PSScriptRoot 'Arithmetic.ps1') }
Describe 'Inert reviewed package' {
  It 'CUSTOM.FIXTURE.1: Arithmetic via a reviewed helper' { Get-FixtureNumber | Should -Be 42 }
}
'@ | Set-Content (Join-Path $source 'Arithmetic.Tests.ps1')
  'function Get-FixtureNumber { 6 * 7 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $tenant = [guid]'11111111-1111-4111-8111-111111111111'
  $subscription = [guid]'22222222-2222-4222-8222-222222222222'
  $approved = New-MaesterCustomPackage $source (Join-Path $work 'approved') FIXTURE https://example.org/synthetic ('a' * 40) $tenant $subscription
  $moduleRoot = Join-Path $work 'Modules'
  $lock = Get-Content -LiteralPath (Join-Path $repo 'runtime-packages.lock.json') -Raw | ConvertFrom-Json
  $lock.packages = @($lock.packages | Where-Object name -in @('Pester', 'Microsoft.Graph.Authentication', 'Maester'))
  if ($lock.packages.Count -ne 3) { throw 'The offline test needs all three runtime lock entries.' }
  $legacyMaester = $lock.packages | Where-Object name -CEQ 'Maester'
  $legacyMaester.version = '2.2.0'
  $legacyMaester.sha256 = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C'
  $fixtureLock = Join-Path $work 'offline-module-subset.json'
  $lock | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $fixtureLock
  & (Join-Path $repo 'scripts/Install-LockedModules.ps1') -LockPath $fixtureLock `
      -DestinationRoot $moduleRoot -PackageDirectory $ModulePackageDirectory
  foreach ($module in 'Pester/6.3.0/Pester.psd1', 'Microsoft.Graph.Authentication/2.42.0/Microsoft.Graph.Authentication.psd1', 'Maester/2.2.0/Maester.psd1') {
    Import-Module (Join-Path $moduleRoot $module) -Force
  }
  $runtimeMaester = (Get-Command Invoke-Maester -ErrorAction Stop).Module
  if ($runtimeMaester.ModuleBase -cne (Join-Path $moduleRoot 'Maester/2.2.0') -or $runtimeMaester.Version -ne [version]'2.2.0') {
    throw 'The compatibility assessment did not select the locked Maester module.'
  }
  Set-TransportTripwires
  $package = Read-MaesterCustomPackage $approved.Path $approved.ManifestSha256
  Assert-MaesterCustomTarget $package $tenant $tenant $subscription
  $locked = Join-Path $runtimeMaester.ModuleBase 'maester-tests'
  $copy = Join-Path $work 'full-composite'
  Copy-Item -LiteralPath $locked -Destination $copy -Recurse
  $inventory = Add-MaesterCustomTests $package $copy
  $lockedCount = @(Get-ChildItem -LiteralPath $locked -File -Recurse -Filter '*.Tests.ps1').Count
  if ($lockedCount -eq 0 -or @(Get-ChildItem -LiteralPath $copy -File -Recurse -Filter '*.Tests.ps1').Count -ne ($lockedCount + 1)) {
    throw 'Locked test inventory was not preserved.'
  }
  foreach ($file in Get-ChildItem -LiteralPath $locked -File -Recurse -Force) {
    $relative = [IO.Path]::GetRelativePath($locked, $file.FullName)
    if ((Get-FileHash -LiteralPath $file.FullName).Hash -cne $inventory[$relative]) {
      throw 'The built-in tests changed during packaging.'
    }
  }

  # Full built-in discovery would exercise service hooks. Run only a
  # synthetic built-in and the verified package through the production adapter.
  $synthetic = Join-Path $work 'synthetic-built-in'
  $null = New-Item -ItemType Directory -Path $synthetic
  "Describe 'Offline built-in' { It 'OFFLINE.BUILTIN.1: Inert built-in' { 1 | Should -Be 1 } }" |
    Set-Content (Join-Path $synthetic 'BuiltIn.Tests.ps1')
  $options = @{
    OutputFolder = Join-Path $work 'reports'
    NonInteractive = $true
    SkipGraphConnect = $true
    PesterConfiguration = [PesterConfiguration]@{ TestRegistry = @{ Enabled = $false } }
  }
  $privateBefore = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-ado-custom-*' | Sort-Object Name | ForEach-Object Name)
  $assessment = Invoke-MaesterAzureDevOpsCustomAssessment $package $synthetic $options
  if ($assessment.Evidence.DiscoveredCount -ne 1 -or $assessment.Evidence.ExecutedCount -ne 1 -or
      $assessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Passed' -or
      -not (Test-Path -LiteralPath $assessment.ReportPath -PathType Leaf)) { throw 'Actual Maester did not execute and report the inert package.' }
  $json = Get-ChildItem -LiteralPath $options.OutputFolder -Filter '*.json' -File | Select-Object -First 1
  $counts = Get-Content -LiteralPath $json.FullName -Raw | ConvertFrom-Json
  if ($counts.PassedCount -ne 2 -or $counts.TotalCount -ne 2) { throw 'Unexpected built-in and custom test accounting.' }

  $originalReport = (Get-FileHash -LiteralPath $assessment.ReportPath).Hash
  $staleFailure = $null
  try { $null = Invoke-MaesterAzureDevOpsCustomAssessment $package $synthetic $options }
  catch { $staleFailure = $_.Exception.Message }
  if ($staleFailure -cne 'custom.reportInvalid' -or (Get-FileHash -LiteralPath $assessment.ReportPath).Hash -cne $originalReport) {
    throw 'A prior output directory was accepted or the previous report was modified.'
  }

  'function Get-FixtureNumber { 41 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $finding = New-MaesterCustomPackage $source (Join-Path $work 'finding') FIXTURE https://example.org/synthetic ('c' * 40) $tenant $subscription
  $options.OutputFolder = Join-Path $work 'finding-reports'
  $policyAssessment = Invoke-MaesterAzureDevOpsCustomAssessment (Read-MaesterCustomPackage $finding.Path $finding.ManifestSha256) $synthetic $options
  if ($policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Failed' -or $policyAssessment.FailedCount -ne 1 -or
      -not (Test-Path -LiteralPath $policyAssessment.ReportPath -PathType Leaf)) {
    throw 'A normal policy assertion failure did not survive as a reported finding.'
  }

  'function Get-FixtureNumber { throw [IO.IOException]::new("offline synthetic execution error") }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $bad = New-MaesterCustomPackage $source (Join-Path $work 'failure') FIXTURE https://example.org/synthetic ('b' * 40) $tenant $subscription
  $options.OutputFolder = Join-Path $work 'failed-reports'
  $failure = $null
  try { $null = Invoke-MaesterAzureDevOpsCustomAssessment (Read-MaesterCustomPackage $bad.Path $bad.ManifestSha256) $synthetic $options }
  catch { $failure = $_.Exception.Message }
  if ($failure -cnotin @('custom.assessmentExecutionFailed','custom.assessmentInvalid')) {
    throw "Unexpected failure classification: $failure"
  }
  'function Get-FixtureNumber { Write-Error "offline synthetic nonterminating error" -ErrorAction Continue; 42 }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $nonterminating = New-MaesterCustomPackage $source (Join-Path $work 'nonterminating') FIXTURE https://example.org/synthetic ('d' * 40) $tenant $subscription
  $options.OutputFolder = Join-Path $work 'nonterminating-reports'
  $nonterminatingFailure = $null
  try {
    $null = Invoke-MaesterAzureDevOpsCustomAssessment (Read-MaesterCustomPackage $nonterminating.Path $nonterminating.ManifestSha256) $synthetic $options
  }
  catch { $nonterminatingFailure = $_.Exception.Message }
  if ($nonterminatingFailure -cne 'custom.assessmentExecutionFailed') {
    throw "Nonterminating test error escaped rejection: $nonterminatingFailure"
  }
  $discoveryFixture = Join-Path $synthetic 'DiscoveryFailure.Tests.ps1'
  'throw [IO.IOException]::new("offline synthetic discovery error")' | Set-Content $discoveryFixture
  $options.OutputFolder = Join-Path $work 'discovery-reports'
  $discoveryFailure = $null
  try { $null = Invoke-MaesterAzureDevOpsCustomAssessment (Read-MaesterCustomPackage $finding.Path $finding.ManifestSha256) $synthetic $options }
  catch { $discoveryFailure = $_.Exception.Message }
  finally { Remove-Item -LiteralPath $discoveryFixture }
  if ($discoveryFailure -cnotin @('custom.assessmentExecutionFailed','custom.assessmentInvalid')) {
    throw "Discovery failure escaped rejection: $discoveryFailure"
  }
  $privateAfter = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-ado-custom-*' | Sort-Object Name | ForEach-Object Name)
  if (($privateBefore -join ',') -cne ($privateAfter -join ',') -or $global:AdoCustomTransportAttempts -ne 0) {
    throw 'Offline transport or private staging cleanup failed.'
  }
  [ordered]@{
    Maester = $runtimeMaester.Version.ToString()
    BuiltInTestsPreserved = $lockedCount
    Passed = $counts.PassedCount
    Custom = $assessment.Evidence
    PolicyFinding = $policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1']
    ExecutionFailure = $failure
    NonterminatingFailure = $nonterminatingFailure
    MixedDiscoveryFailure = $discoveryFailure
    StaleOutput = $staleFailure
    TransportAttempts = $global:AdoCustomTransportAttempts
    CleanedPrivateStaging = $true
  } | ConvertTo-Json -Depth 7
}
finally {
  [IO.Directory]::Delete($work, $true)
}
