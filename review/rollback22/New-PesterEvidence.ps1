#Requires -Version 7.6
# Run separately so the intentional negative cases cannot contaminate the review suite.
param([Parameter(Mandatory)][string]$Directory)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 6.2.0
foreach ($kind in 'clean','assertion','execution') {
  $body = switch ($kind) {
    clean { '1 | Should -Be 1' }
    assertion { '1 | Should -Be 2' }
    execution { 'throw "fixture execution error"' }
  }
  $path = Join-Path $Directory "$kind.Tests.ps1"
  Set-Content -LiteralPath $path -Value "Describe fixture { It first { 1 | Should -Be 1 }; It second { $body } }"
  $config = New-PesterConfiguration
  $config.Run.Path = $path
  $config.Run.PassThru = $true
  $config.Output.Verbosity = 'None'
  $config.TestResult.Enabled = $true
  $config.TestResult.OutputFormat = 'NUnitXml'
  $config.TestResult.OutputPath = Join-Path $Directory "$kind.xml"
  $result = Invoke-Pester -Configuration $config
  $expected = [int]($kind -ne 'clean')
  if ($result.FailedCount -ne $expected -or $result.PassedCount -ne (2 - $expected)) {
    throw 'Unexpected locked engine fixture outcome.'
  }
  if ($expected) {
    $case = @($result.Tests | Where-Object Result -CEQ Failed)[0]
    $id = $case.ErrorRecord[0].FullyQualifiedErrorId
    if (!$id -or (($kind -eq 'assertion') -ne ($id -ceq 'PesterAssertionFailed'))) { throw 'Wrong fixture error type.' }
    [IO.File]::WriteAllText((Join-Path $Directory "$kind.id"),$id)
  }
}
