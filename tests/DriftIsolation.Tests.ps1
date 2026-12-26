#Requires -Version 7.6
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.2.0' }

BeforeAll {
  $script:runner = Get-Content (Join-Path $PSScriptRoot '../scripts/Invoke-MaesterAzureDevOpsRun.ps1') -Raw
  $invokeStart = $script:runner.IndexOf("Write-Host 'Running Maester tests...'")
  $invokeEnd = $script:runner.IndexOf("Write-Host 'Maester execution completed.'", $invokeStart)
  if ($invokeStart -lt 0 -or $invokeEnd -lt $invokeStart) { throw 'Production Invoke-Maester isolation block was not found.' }
  $invokeText = '$useMaester300 = $false' + "`n" + $script:runner.Substring($invokeStart, $invokeEnd - $invokeStart)
  $script:invokeBlock = [scriptblock]::Create($invokeText)
  Import-Module (Join-Path $PSScriptRoot '../scripts/Maester.AssessmentAuthorization.psm1') -Force
  $ast = [Management.Automation.Language.Parser]::ParseInput($script:runner, [ref]$null, [ref]$null)
  $assignment = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$maesterInvokeParameters'
  }, $true)
  if (-not $assignment) { throw 'Production Maester 2.2 argument assignment was not found.' }
  $script:invocationWithParameters = [scriptblock]::Create($assignment.Extent.Text + "`n" + $invokeText)
  $script:originalDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
  $script:originalMarker = [Environment]::GetEnvironmentVariable('DRIFT_TEST_MARKER', 'Process')

  function Invoke-Maester {
    [CmdletBinding()]
    param(
      $Path,
      $PesterConfiguration,
      $OutputFolder,
      $OutputFolderFileName,
      [switch]$DisableTelemetry,
      [switch]$NonInteractive,
      [switch]$PassThru
    )
    $script:observedDisableTelemetry = $DisableTelemetry.IsPresent
    $script:observedDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
    if ($script:throwDuringRun) { throw 'controlled Maester failure' }
  }
}

Describe 'Default-disabled drift isolation' {
  AfterEach {
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $script:originalDriftRoot, 'Process')
    [Environment]::SetEnvironmentVariable('DRIFT_TEST_MARKER', $script:originalMarker, 'Process')
  }

  It 'clears and restores an inherited drift root when failure is <fails>' -ForEach @(
    @{ fails = $false }
    @{ fails = $true }
  ) {
    $testsRoot = 'fixture-tests'
    $pesterConfiguration = New-PesterConfiguration
    $outputFolder = 'fixture-output'
    $script:throwDuringRun = $fails
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'unapproved-inherited-folder', 'Process')

    if ($fails) { { & $script:invokeBlock } | Should -Throw '*controlled Maester failure*' }
    else { & $script:invokeBlock | Out-Null }

    $script:observedDriftRoot | Should -BeNullOrEmpty
    [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process') | Should -BeExactly 'unapproved-inherited-folder'
  }

  It 'preserves an unset drift root after the run' {
    $testsRoot = 'fixture-tests'
    $pesterConfiguration = New-PesterConfiguration
    $outputFolder = 'fixture-output'
    $script:throwDuringRun = $false
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $null, 'Process')

    & $script:invokeBlock | Out-Null

    $script:observedDriftRoot | Should -BeNullOrEmpty
    [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process') | Should -BeNullOrEmpty
  }

  It 'passes DisableTelemetry to the ordinary and approved-drift call, approved drift <Approved>' -ForEach @(
    @{ Approved = $false }
    @{ Approved = $true }
  ) {
    $EnableApprovedDrift = $Approved
    $testsRoot = 'fixture-tests'
    $pesterConfiguration = New-PesterConfiguration
    $outputFolder = 'fixture-output'
    $approvedDriftReceipt = [pscustomobject]@{ StageRoot = 'fixture-stage' }
    $approvedDriftRun = [pscustomobject]@{ Root = 'fixture-root'; OutputParent = $outputFolder }
    $script:throwDuringRun = $false
    $script:observedDisableTelemetry = $false
    function Invoke-MaesterApprovedDrift {
      param($Receipt, $RunRoot, $OutputParent, $TestsPath, $SuitePath, $MaesterInvokeParameters)
      Invoke-Maester @MaesterInvokeParameters -PassThru
    }

    & $script:invocationWithParameters | Out-Null

    $script:observedDisableTelemetry | Should -BeTrue
  }

  It 'excludes the locked drift file before discovery while an ordinary test runs' {
    $testsRoot = Join-Path $TestDrive 'suite'
    $driftRoot = Join-Path $testsRoot 'Maester/Drift'
    $null = New-Item -ItemType Directory -Path $driftRoot
    @'
Describe 'Ordinary assessment fixture' { It 'runs' { 1 | Should -Be 1 } }
'@ | Set-Content (Join-Path $testsRoot 'Ordinary.Tests.ps1')
    @'
BeforeDiscovery {
  [IO.File]::WriteAllText($env:DRIFT_TEST_MARKER, 'unapproved discovery')
  throw 'Drift discovery must not run in the default assessment.'
}
Describe 'Drift' { It 'must not run' { $false | Should -BeTrue } }
'@ | Set-Content (Join-Path $driftRoot 'MT1060Drift.tests.ps1')

    $configStart = $script:runner.IndexOf('$pesterConfiguration = New-PesterConfiguration')
    $configEnd = $script:runner.IndexOf('$maesterInvokeParameters =', $configStart)
    if ($configStart -lt 0 -or $configEnd -lt $configStart) { throw 'Production Pester configuration was not found.' }
    $configuration = $script:runner.Substring($configStart, $configEnd - $configStart)
    $harness = @'
param([string]$TestsPath)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 6.2.0 -Force
$testsRoot = $TestsPath
$EnableApprovedDrift = $false
$resultsXmlPath = Join-Path ([IO.Path]::GetTempPath()) ("maester-isolation-{0}.xml" -f [guid]::NewGuid().ToString('N'))
'@ + "`n" + $configuration + @'

$pesterConfiguration.Run.Path = $TestsPath
$pesterConfiguration.Run.PassThru = $true
$pesterConfiguration.Output.Verbosity = 'None'
$result = Invoke-Pester -Configuration $pesterConfiguration
if ($result.TotalCount -ne 1 -or $result.PassedCount -ne 1 -or $result.FailedContainers.Count -ne 0) { exit 1 }
'@
    $harnessPath = Join-Path $TestDrive 'discovery-harness.ps1'
    $harness | Set-Content $harnessPath
    $env:DRIFT_TEST_MARKER = Join-Path $TestDrive 'discovery-marker'
    $pwsh = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })

    $output = & $pwsh -NoProfile -File $harnessPath -TestsPath $testsRoot 2>&1

    $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
    Test-Path $env:DRIFT_TEST_MARKER | Should -BeFalse
  }
}
