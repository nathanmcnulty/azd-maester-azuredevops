#Requires -Version 7.6
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent

Import-Module Pester -RequiredVersion 6.2.0 -Force
$pester = @(Get-Module Pester)
if ($pester.Count -ne 1 -or $pester[0].Version -ne [version]'6.2.0') {
    throw 'Repository validation requires exactly Pester 6.2.0.'
}
Write-Output "Validation PowerShell $($PSVersionTable.PSVersion), Pester $($pester[0].Version)"

$resultDirectory = Join-Path $repoRoot 'test-results'
New-Item -ItemType Directory -Path $resultDirectory -Force | Out-Null
$config = New-PesterConfiguration
$config.Run.Path = Join-Path $repoRoot 'tests'
$config.Run.PassThru = $true
$config.TestResult.Enabled = $true
$config.TestResult.OutputPath = Join-Path $resultDirectory 'repository.xml'
$result = Invoke-Pester -Configuration $config
if ($result.Result -ne 'Passed' -or $result.PassedCount -eq 0 -or
    $result.SkippedCount -ne 0 -or $result.InconclusiveCount -ne 0 -or $result.NotRunCount -ne 0) {
    throw 'Repository validation did not complete successfully.'
}
