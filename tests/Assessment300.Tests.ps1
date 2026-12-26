BeforeAll {
  $repoRoot = Split-Path $PSScriptRoot -Parent
  Import-Module (Join-Path $repoRoot 'scripts/Maester.Assessment300.psm1') -Force

  $script:fixtureTenantId = '11111111-1111-4111-8111-111111111111'
  $script:fixtureRunId = '22222222-2222-4222-8222-222222222222'
  $script:fixtureCatalog = @(
    [pscustomobject]@{ Id = 'MT.1068'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/entra/Test.MT.1068.ps1'; Service = @('Graph') }
    [pscustomobject]@{ Id = 'MT.1069'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/entra/Test.MT.1069.ps1'; Service = @('Graph') }
    [pscustomobject]@{ Id = 'EXO.1'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/exo/Test.EXO.1.ps1'; Service = @('ExchangeOnline') }
    [pscustomobject]@{ Id = 'IPPS.1'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/ipps/Test.IPPS.1.ps1'; Service = @('SecurityCompliance') }
    [pscustomobject]@{ Id = 'TEAMS.1'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/teams/Test.TEAMS.1.ps1'; Service = @('Teams') }
    [pscustomobject]@{ Id = 'AZ.1'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/azure/Test.AZ.1.ps1'; Service = @('Azure') }
  )

  # Build a lightweight synthetic Maester 3.0.0 module in TestDrive for CI-safe unit tests
  # (full real-package validation runs separately against the locked Maester 3.0.0 nupkg).
  $script:fakeMaesterRoot = Join-Path ([IO.Path]::GetTempPath()) ("fake-maester-300-" + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path (Join-Path $script:fakeMaesterRoot 'assets') -Force | Out-Null
  Set-Content -LiteralPath (Join-Path $script:fakeMaesterRoot 'assets/ReportTemplate.html') -Value '<html><body>template</body></html>' -Encoding utf8
  @{ Tests = $script:fixtureCatalog } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:fakeMaesterRoot 'Maester.TestCatalog.json') -Encoding utf8

  $fakePsm1 = @'
function Get-MtHtmlReport {
  param($MaesterResults, [string]$RedactUserIdentity = 'None')
  $json = ConvertTo-Json -InputObject $MaesterResults -Depth 5 -Compress -WarningAction SilentlyContinue
  $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
  return "<html><body><div id='root'></div><script id='report-data' type='application/json'>$b64</script></body></html>"
}

function Export-MtTestResultXml {
  param($MaesterResults, [string]$Path, [string]$Format = 'JUnitXml')
  $cases = @($MaesterResults.Tests | Where-Object { $_.Result -cne 'NotRun' })
  $failures = @($cases | Where-Object { $_.Result -ceq 'Failed' }).Count
  $skipped = @($cases | Where-Object { $_.Result -ceq 'Skipped' }).Count
  $sb = [Text.StringBuilder]::new()
  $null = $sb.AppendLine('<?xml version="1.0" encoding="utf-8"?>')
  $null = $sb.AppendLine("<testsuites name=`"Maester`" tests=`"$($cases.Count)`" failures=`"$failures`" skipped=`"$skipped`" time=`"0.100`">")
  foreach ($grp in @($cases | Group-Object Block)) {
    $gFail = @($grp.Group | Where-Object { $_.Result -ceq 'Failed' }).Count
    $gSkip = @($grp.Group | Where-Object { $_.Result -ceq 'Skipped' }).Count
    $null = $sb.AppendLine("  <testsuite name=`"$($grp.Name)`" tests=`"$($grp.Count)`" failures=`"$gFail`" skipped=`"$gSkip`">")
    foreach ($c in $grp.Group) {
      $null = $sb.AppendLine("    <testcase name=`"$($c.Block).$($c.Name)`" classname=`"$($c.Block)`" time=`"0.010`">")
      if ($c.Result -ceq 'Failed') { $null = $sb.AppendLine('      <failure message="failed" />') }
      elseif ($c.Result -ceq 'Skipped') { $null = $sb.AppendLine('      <skipped />') }
      $null = $sb.AppendLine('    </testcase>')
    }
    $null = $sb.AppendLine('  </testsuite>')
  }
  $null = $sb.AppendLine('</testsuites>')
  [IO.File]::WriteAllText($Path, $sb.ToString(), [Text.UTF8Encoding]::new($false))
}

function Invoke-Maester {
  [CmdletBinding()]
  param($PesterConfiguration, $OutputFolder, $OutputFolderFileName, [switch]$PassThru)

  Write-Error 'synthetic provider error' -ErrorAction Continue
  [pscustomobject]@{ Tests = @([pscustomobject]@{ Format = 'Pester'; Result = 'Passed' }) }
}

Export-ModuleMember -Function Get-MtHtmlReport, Export-MtTestResultXml, Invoke-Maester
'@
  Set-Content -LiteralPath (Join-Path $script:fakeMaesterRoot 'Maester.psm1') -Value $fakePsm1 -Encoding utf8
  Set-Content -LiteralPath (Join-Path $script:fakeMaesterRoot 'Maester.psd1') -Value "@{ RootModule = 'Maester.psm1'; ModuleVersion = '3.0.0'; FunctionsToExport = @('Get-MtHtmlReport','Export-MtTestResultXml','Invoke-Maester') }" -Encoding utf8
  Import-Module (Join-Path $script:fakeMaesterRoot 'Maester.psd1') -Force

  function New-NativeRow {
    param(
      [string]$Id,
      [string]$Result,
      [string]$ScriptBlockFile = "tests/maester/entra/Test.$Id.ps1",
      [string]$Source = 'Maester',
      [string]$Format = 'Native',
      [string]$Block = 'Entra',
      [string]$Name = "Check $Id",
      [object[]]$ErrorRecord = @()
    )
    [pscustomobject]@{
      Id              = $Id
      Result          = $Result
      Source          = $Source
      Format          = $Format
      Block           = $Block
      Name            = $Name
      ReasonCode      = $null
      ReasonDetail    = $null
      ScriptBlockFile = $ScriptBlockFile
      ErrorRecord     = $ErrorRecord
    }
  }

  function New-Maester300Result {
    param(
      [object[]]$Tests,
      [string]$OutputDirectory,
      [string]$RunId = $script:fixtureRunId,
      [string]$TenantId = $script:fixtureTenantId,
      [string]$Version = '3.0.0',
      [string]$SchemaVersion = '2.1',
      [string]$CatalogVersion = '3.0.0',
      [string]$EndOfJson = 'EndOfJson',
      [bool]$DryRun = $false
    )
    $passed = @($Tests | Where-Object Result -CEQ 'Passed').Count
    $failed = @($Tests | Where-Object Result -CEQ 'Failed').Count
    $errored = @($Tests | Where-Object Result -CEQ 'Error').Count
    $investigate = @($Tests | Where-Object Result -CEQ 'Investigate').Count
    $skipped = @($Tests | Where-Object Result -CEQ 'Skipped').Count
    $notRun = @($Tests | Where-Object Result -CEQ 'NotRun').Count
    $overall = if ($failed -gt 0) { 'Failed' } else { 'Passed' }
    [pscustomobject]@{
      SchemaVersion    = $SchemaVersion
      CatalogVersion   = $CatalogVersion
      CurrentVersion   = $Version
      EndOfJson        = $EndOfJson
      Result           = $overall
      TenantId         = $TenantId
      ExecutedAt       = [datetime]::UtcNow
      Selection        = [pscustomobject]@{ DryRun = $DryRun }
      RunMetadata      = [pscustomobject]@{ RunId = $RunId }
      Tests            = @($Tests)
      PassedCount      = $passed
      FailedCount      = $failed
      ErrorCount       = $errored
      InvestigateCount = $investigate
      SkippedCount     = $skipped
      NotRunCount      = $notRun
      TotalCount       = @($Tests).Count
      OutputFiles      = [pscustomobject]@{
        OutputFolder         = $OutputDirectory
        OutputFolderFileName = 'assessment'
        OutputJsonFile       = (Join-Path $OutputDirectory 'assessment.json')
        OutputHtmlFile       = (Join-Path $OutputDirectory 'assessment.html')
      }
    }
  }

  function Write-MatchingArtifacts {
    param($Result, [string]$OutputDirectory, [string]$JunitPath)
    $json = ConvertTo-Json -InputObject $Result -Depth 5 -WarningAction SilentlyContinue
    [IO.File]::WriteAllBytes((Join-Path $OutputDirectory 'assessment.json'), [Text.Encoding]::UTF8.GetBytes($json + [Environment]::NewLine))
    $html = Maester\Get-MtHtmlReport -MaesterResults $Result -RedactUserIdentity None
    [IO.File]::WriteAllBytes((Join-Path $OutputDirectory 'assessment.html'), [Text.Encoding]::UTF8.GetBytes($html + [Environment]::NewLine))
    Maester\Export-MtTestResultXml -MaesterResults $Result -Path $JunitPath -Format JUnitXml
  }
}

AfterAll {
  Remove-Module Maester -Force -ErrorAction SilentlyContinue
  if ($script:fakeMaesterRoot -and (Test-Path -LiteralPath $script:fakeMaesterRoot)) {
    Remove-Item -LiteralPath $script:fakeMaesterRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}

Describe 'Maester 3.0.0 strict assessment evidence gate' {
  BeforeEach {
    $script:workDir = Join-Path $TestDrive ("evidence-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:workDir -Force | Out-Null
    $script:junitPath = Join-Path $script:workDir 'test-results.xml'

    $fixturePlan = [pscustomobject]@{ Tests = $script:fixtureCatalog }
    Mock Get-Maester300PinnedCatalog -ModuleName Maester.Assessment300 { $fixturePlan }
    # Only the fixture template digest is substituted; report files use the real hash.
    Mock Get-FileHash -ModuleName Maester.Assessment300 {
      Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath -Algorithm $Algorithm
    }
    Mock Get-FileHash -ModuleName Maester.Assessment300 -ParameterFilter { $LiteralPath -like '*ReportTemplate.html' } {
      [pscustomobject]@{ Hash = '7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22' }
    }
  }

  It 'accepts healthy native 3.0.0 results, verifies every JUnit testcase, binds report data, and returns verified byte snapshots' {
    $tests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Failed'),
      (New-NativeRow -Id 'CUSTOM.1' -Format Pester -Result 'Skipped'),
      (New-NativeRow -Id 'CUSTOM.2' -Format Pester -Result 'NotRun')
    )
    $result = New-Maester300Result -Tests $tests -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath

    $reportBytes = $null; $jsonBytes = $null; $junitBytes = $null
    $evidence = Get-MaesterAssessmentEvidence `
      -Output @($result) `
      -RunId $script:fixtureRunId `
      -OutputDirectory $script:workDir `
      -JunitPath $script:junitPath `
      -ExpectedTenantIds @($script:fixtureTenantId) `
      -EnabledWorkloads @('Graph') `
      -VerifiedReportBytes ([ref]$reportBytes) `
      -VerifiedJsonBytes ([ref]$jsonBytes) `
      -VerifiedJunitBytes ([ref]$junitBytes)

    $evidence.Outcome | Should -Be 'Completed'
    $evidence.MaesterVersion | Should -Be '3.0.0'
    $evidence.RunId | Should -Be $script:fixtureRunId
    $evidence.Counts.PassedCount | Should -Be 1
    $evidence.Counts.FailedCount | Should -Be 1
    $evidence.Counts.ErrorCount | Should -Be 0
    $evidence.CoreCases['MT.1068'] | Should -Be 'Passed'
    $evidence.CoreCases['MT.1069'] | Should -Be 'Failed'
    $evidence.Workloads['Graph'].ExecutedCount | Should -Be 2
    $evidence.JunitTests | Should -Be 3
    $evidence.JunitFailures | Should -Be 1
    $evidence.JunitSkipped | Should -Be 1
    $reportBytes.Length | Should -BeGreaterThan 0
    $jsonBytes.Length | Should -BeGreaterThan 0
    $junitBytes.Length | Should -BeGreaterThan 0
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($reportBytes)).ToLowerInvariant() | Should -Be $evidence.ReportSha256
  }

  It 'rejects JUnit root declaring tests with zero testcase elements' {
    $tests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Failed'),
      (New-NativeRow -Id 'CUSTOM.1' -Format Pester -Result 'Skipped')
    )
    $result = New-Maester300Result -Tests $tests -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath
    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="3" failures="1" skipped="1" time="0.500" />'

    { Get-MaesterAssessmentEvidence -Output @($result) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.junitCountMismatch*'
  }

  It 'rejects placeholder or tampered HTML and tampered assessment.json' {
    $tests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed')
    )
    $result = New-Maester300Result -Tests $tests -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath
    Set-Content -LiteralPath (Join-Path $script:workDir 'assessment.html') -Value '<html><body>placeholder</body></html>'

    { Get-MaesterAssessmentEvidence -Output @($result) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.htmlMismatch*'

    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath
    Set-Content -LiteralPath (Join-Path $script:workDir 'assessment.json') -Value '{"tampered":true}'
    { Get-MaesterAssessmentEvidence -Output @($result) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.jsonMismatch*'
  }

  It 'rejects missing/mismatched RunId, DryRun=true, mismatched TenantId, and duplicate non-core test IDs' {
    $tests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed')
    )
    $dry = New-Maester300Result -Tests $tests -OutputDirectory $script:workDir -DryRun $true
    Write-MatchingArtifacts -Result $dry -OutputDirectory $script:workDir -JunitPath $script:junitPath
    { Get-MaesterAssessmentEvidence -Output @($dry) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.resultInvalid*'

    $wrongRun = New-Maester300Result -Tests $tests -OutputDirectory $script:workDir -RunId '33333333-3333-4333-8333-333333333333'
    Write-MatchingArtifacts -Result $wrongRun -OutputDirectory $script:workDir -JunitPath $script:junitPath
    { Get-MaesterAssessmentEvidence -Output @($wrongRun) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.runIdMismatch*'

    $wrongTenant = New-Maester300Result -Tests $tests -OutputDirectory $script:workDir -TenantId '99999999-9999-4999-8999-999999999999'
    Write-MatchingArtifacts -Result $wrongTenant -OutputDirectory $script:workDir -JunitPath $script:junitPath
    { Get-MaesterAssessmentEvidence -Output @($wrongTenant) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.tenantMismatch*'

    $dupTests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1001' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1001' -Result 'Passed')
    )
    $dupResult = New-Maester300Result -Tests $dupTests -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $dupResult -OutputDirectory $script:workDir -JunitPath $script:junitPath
    { Get-MaesterAssessmentEvidence -Output @($dupResult) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.invalidRow*'
  }

  It 'binds family rows to same-run expansion and pinned defaults for <Case>' -ForEach @(
    @{ Case = 'complete'; Failure = '' }
    @{ Case = 'missing child'; Failure = 'workloadNotExecuted' }
    @{ Case = 'skipped child'; Failure = 'workloadNotExecuted' }
    @{ Case = 'unexpected child'; Failure = 'familyMembershipMismatch' }
    @{ Case = 'incomplete expansion'; Failure = 'familyExpansionInvalid' }
    @{ Case = 'no expansion'; Failure = 'familyExpansionInvalid' }
    @{ Case = 'stale plan'; Failure = 'nativePlanMismatch' }
    @{ Case = 'empty'; Failure = '' }
    @{ Case = 'provider skip'; Failure = 'familyMembershipMismatch' }
    @{ Case = 'disabled by configuration'; Failure = 'workloadNotExecuted' }
    @{ Case = 'exactly named preview'; Failure = 'workloadNotExecuted' }
    @{ Case = 'wrong source'; Failure = 'workloadNotExecuted' }
    @{ Case = 'wrong instance'; Failure = 'familyMembershipMismatch' }
  ) {
    $catalog = @($script:fixtureCatalog | Where-Object Id -in 'MT.1068','MT.1069') + @(
      [pscustomobject]@{ Id = 'GROUP'; Source = 'Maester'; Format = 'Native'; File = 'group.ps1'; Service = @('Graph'); InstanceSource = 'Discover' }
      [pscustomobject]@{ Id = 'NEXT'; Source = 'Maester'; Format = 'Native'; File = 'next.ps1'; Service = @('Graph'); Lifecycle = 'Preview' }
    )
    $plan = @{
      RunId = $script:fixtureRunId
      Controls = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
      Families = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    }
    foreach ($id in 'MT.1068','MT.1069','GROUP') {
      $plan.Controls[$id] = @{ Disposition = 'Run'; InstanceSource = $null }
    }
    $plan.Controls['GROUP'].InstanceSource = 'Discover'
    $plan.Controls['NEXT'] = @{ Disposition = 'NotRun'; Reason = 'Preview'; ExactlyNamed = $false; InstanceSource = $null }
    $plan.Families['GROUP'] = @{ Complete = $true; Empty = $false; Ids = @('GROUP.a','GROUP.b') }
    $rows = @(New-NativeRow MT.1068 Passed; New-NativeRow MT.1069 Passed)
    if ($Case -in 'empty','provider skip') {
      $plan.Families['GROUP'] = @{ Complete = $true; Empty = $true; Ids = @() }
      $parent = New-NativeRow GROUP Skipped 'group.ps1'
      $parent | Add-Member NoteProperty ParentId 'GROUP'
      $parent | Add-Member NoteProperty InstanceId $null
      $parent.ReasonCode = if ($Case -eq 'empty') { 'NoInstances' } else { 'TestSkipped' }
      $rows += $parent
    } else {
      $ids = @('GROUP.a','GROUP.b')
      if ($Case -eq 'missing child') { $ids = @('GROUP.a') }
      if ($Case -eq 'unexpected child') { $ids += 'GROUP.c' }
      foreach ($id in $ids) {
        $child = New-NativeRow $id Passed 'group.ps1'
        $child | Add-Member NoteProperty ParentId 'GROUP'
        $child | Add-Member NoteProperty InstanceId $id
        $rows += $child
      }
    }
    switch ($Case) {
      'skipped child' { $child.Result = 'Skipped' }
      'wrong source' { $child.Source = 'Custom' }
      'wrong instance' { $child.InstanceId = 'GROUP.a' }
      'incomplete expansion' { $plan.Families['GROUP'].Complete = $false }
      'no expansion' { $plan.Families.Clear() }
      'stale plan' { $plan.RunId = [guid]::NewGuid().ToString('D') }
      'disabled by configuration' { $plan.Controls['NEXT'].Reason = 'DisabledByConfig' }
      'exactly named preview' { $plan.Controls['NEXT'].ExactlyNamed = $true }
    }
    $result = New-Maester300Result -Tests $rows -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath
    $parameters = @{
      Output = @($result); RunId = $script:fixtureRunId; OutputDirectory = $script:workDir
      JunitPath = $script:junitPath; Catalog = $catalog; NativePlan = $plan
    }
    if ($Failure) {
      { Get-MaesterAssessmentEvidence @parameters } | Should -Throw "*assessment.$Failure*"
    } else {
      $expected = if ($Case -eq 'empty') { 2 } else { 4 }
      (Get-MaesterAssessmentEvidence @parameters).Workloads.Graph.ExecutedCount | Should -Be $expected
    }
  }

  It 'rejects incomplete native membership when the second Azure control is <State>' -ForEach @(
    @{ State = 'Missing' }, @{ State = 'Skipped' }, @{ State = 'NotRun' }, @{ State = 'Investigate' }
  ) {
    $plan = @($script:fixtureCatalog | Where-Object Id -in 'MT.1068','MT.1069','AZ.1') + @(
      [pscustomobject]@{ Id = 'AZ.2'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/azure/Test.AZ.2.ps1'; Service = @('Azure') }
    )
    $rows = @(
      New-NativeRow MT.1068 Passed
      New-NativeRow MT.1069 Passed
      New-NativeRow AZ.1 Passed 'tests/maester/azure/Test.AZ.1.ps1'
      if ($State -ne 'Missing') { New-NativeRow AZ.2 $State 'tests/maester/azure/Test.AZ.2.ps1' }
    )
    $result = New-Maester300Result -Tests $rows -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath
    { Get-MaesterAssessmentEvidence -Output @($result) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -EnabledWorkloads Graph,Azure -Catalog $plan } |
      Should -Throw '*assessment.workloadNotExecuted:Azure*'
  }

  It 'honors drift and disabled dependencies only, and requires the shared control when enabled' {
    $plan = $script:fixtureCatalog + @(
      [pscustomobject]@{ Id = 'MT.1060'; Source = 'Maester'; Format = 'Native'; File = 'drift.ps1'; Service = @('Graph') }
      [pscustomobject]@{ Id = 'MULTI.1'; Source = 'Maester'; Format = 'Native'; File = 'shared.ps1'; Service = @('Graph','Azure') }
    )
    $rows = @(New-NativeRow MT.1068 Passed; New-NativeRow MT.1069 Passed)
    $args300 = @{ RunId = $script:fixtureRunId; OutputDirectory = $script:workDir; JunitPath = $script:junitPath; Catalog = $plan }
    $result = New-Maester300Result -Tests $rows -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath
    (Get-MaesterAssessmentEvidence @args300 -Output @($result)).Workloads.Graph.ExecutedCount | Should -Be 2

    $rows += New-NativeRow AZ.1 Passed 'tests/maester/azure/Test.AZ.1.ps1'
    $result = New-Maester300Result -Tests $rows -OutputDirectory $script:workDir
    $result.Selection | Add-Member NoteProperty ExcludeTestId @('MULTI.1')
    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath
    { Get-MaesterAssessmentEvidence @args300 -Output @($result) -EnabledWorkloads Graph,Azure } |
      Should -Throw '*assessment.workloadNotExecuted:Graph*'
    { Get-MaesterAssessmentEvidence @args300 -Output @($result) } | Should -Throw '*assessment.excludedControlExecuted*'

    $rows += New-NativeRow MULTI.1 Failed 'shared.ps1'
    $result = New-Maester300Result -Tests $rows -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath
    $evidence = Get-MaesterAssessmentEvidence @args300 -Output @($result) -EnabledWorkloads Graph,Azure
    $evidence.Workloads.Graph.ExecutedCount | Should -Be 3
    $evidence.Workloads.Azure.ExecutedCount | Should -Be 2
  }

  It 'requires execution evidence for each enabled workload and computes disabled-workload exclusions' {
    $tests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed'),
      (New-NativeRow -Id 'AZ.1' -Result 'Skipped' -ScriptBlockFile 'tests/maester/azure/Test.AZ.1.ps1')
    )
    $result = New-Maester300Result -Tests $tests -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $result -OutputDirectory $script:workDir -JunitPath $script:junitPath

    { Get-MaesterAssessmentEvidence -Output @($result) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) -EnabledWorkloads @('Graph', 'Azure') } |
      Should -Throw '*assessment.workloadNotExecuted:Azure*'

    $wrongFormatAzureRow = New-NativeRow -Id 'AZ.1' -Result 'Passed' -ScriptBlockFile 'tests/maester/azure/Test.AZ.1.ps1'
    $wrongFormatAzureRow.Format = 'Pester'
    $wrongFormatResult = New-Maester300Result -Tests @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed'),
      $wrongFormatAzureRow
    ) -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $wrongFormatResult -OutputDirectory $script:workDir -JunitPath $script:junitPath
    { Get-MaesterAssessmentEvidence -Output @($wrongFormatResult) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) -EnabledWorkloads @('Graph', 'Azure') } |
      Should -Throw '*assessment.workloadNotExecuted:Azure*'

    $testsWithAzure = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed'),
      (New-NativeRow -Id 'AZ.1' -Result 'Passed' -ScriptBlockFile 'tests/maester/azure/Test.AZ.1.ps1')
    )
    $okAzure = New-Maester300Result -Tests $testsWithAzure -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $okAzure -OutputDirectory $script:workDir -JunitPath $script:junitPath
    $ev = Get-MaesterAssessmentEvidence -Output @($okAzure) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) -EnabledWorkloads @('Graph', 'Azure')
    $ev.Workloads['Azure'].ExecutedCount | Should -Be 1

    $excluded = Get-Maester300ExcludedTestIdsForDisabledWorkloads -IncludeExchange $false -IncludeTeams $false -IncludeAzure $false
    $excluded | Should -Contain 'MT.1060'
    $excluded | Should -Contain 'EXO.1'
    $excluded | Should -Contain 'IPPS.1'
    $excluded | Should -Contain 'TEAMS.1'
    $excluded | Should -Contain 'AZ.1'
    $excluded | Should -Not -Contain 'MT.1068'

    $excludedWithAzure = Get-Maester300ExcludedTestIdsForDisabledWorkloads -IncludeExchange $false -IncludeTeams $false -IncludeAzure $true
    $excludedWithAzure | Should -Not -Contain 'AZ.1'
    $excludedWithAzure | Should -Contain 'EXO.1'
  }

  It 'rejects typed Error rows, DTD XML, and unclassified ErrorRecords' {
    $errTests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1001' -Result 'Error')
    )
    $errResult = New-Maester300Result -Tests $errTests -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $errResult -OutputDirectory $script:workDir -JunitPath $script:junitPath
    { Get-MaesterAssessmentEvidence -Output @($errResult) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.maesterErrors*'

    $okTests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed')
    )
    $okResult = New-Maester300Result -Tests $okTests -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $okResult -OutputDirectory $script:workDir -JunitPath $script:junitPath
    Set-Content -LiteralPath $script:junitPath -Value '<!DOCTYPE foo [<!ENTITY xxe "bad">]><testsuites name="Maester" tests="2" failures="0" skipped="0" />'
    { Get-MaesterAssessmentEvidence -Output @($okResult) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.junitInvalid*'

    $nativeWithErr = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Failed' -ErrorRecord @([pscustomobject]@{ FullyQualifiedErrorId = 'RuntimeException' })),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed')
    )
    $badErrResult = New-Maester300Result -Tests $nativeWithErr -OutputDirectory $script:workDir
    Write-MatchingArtifacts -Result $badErrResult -OutputDirectory $script:workDir -JunitPath $script:junitPath
    { Get-MaesterAssessmentEvidence -Output @($badErrResult) -RunId $script:fixtureRunId -OutputDirectory $script:workDir -JunitPath $script:junitPath -ExpectedTenantIds @($script:fixtureTenantId) } |
      Should -Throw '*assessment.unclassifiedFailure*'
  }
}

Describe 'Maester 3.0 opt-in boundaries' {
  It 'stops on an emitted provider error even alongside a structured result' {
    $output = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'emitted-error')).FullName
    { Invoke-Maester300WithEngineEvidence -Parameters @{ Verbose = $false } -OutputDirectory $output } |
      Should -Throw '*assessment.emittedError*'
    @(Get-ChildItem -LiteralPath $output -Force).Count | Should -Be 0
  }

  It 'requires real Custom test files and a nonempty ordinal membership profile before authentication' {
    $root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'custom-profile')).FullName
    { Get-Maester300CustomProfile -ProjectRoot $root } | Should -Throw '*assessment.customProfileRequired*'
    $custom = (New-Item -ItemType Directory -Path (Join-Path $root 'Custom')).FullName
    $manifest = Join-Path $root 'maester300-pester-ids.json'
    Set-Content -LiteralPath $manifest -Value '["CUSTOM.1001"]'
    { Get-Maester300CustomProfile -ProjectRoot $root } | Should -Throw '*assessment.customProfileInvalid*'
    Set-Content -LiteralPath (Join-Path $custom 'Policy.Tests.ps1') '# reviewed test fixture file'
    Set-Content -LiteralPath $manifest -Value '["CUSTOM.1001","CUSTOM.1001"]'
    { Get-Maester300CustomProfile -ProjectRoot $root } | Should -Throw '*assessment.expectedPesterIdsInvalid*'
    Set-Content -LiteralPath $manifest -Value '["CUSTOM.1001"]'
    $profile = Get-Maester300CustomProfile -ProjectRoot $root
    $profile.TestsPath | Should -BeExactly $custom
    $profile.ExpectedPesterIds | Should -Be @('CUSTOM.1001')
  }

  It 'keeps the default lock and queue selection independent of the opt-in' {
    $default = (Get-Content -Raw (Join-Path $repoRoot 'runtime-packages.lock.json') | ConvertFrom-Json).packages
    $optIn = (Get-Content -Raw (Join-Path $repoRoot 'runtime-packages.maester300.lock.json') | ConvertFrom-Json).packages
    ($default | Where-Object name -CEQ 'Maester').version | Should -BeExactly '2.2.0'
    ($optIn | Where-Object name -CEQ 'Maester').version | Should -BeExactly '3.0.0'
    ($optIn | Where-Object name -CNE 'Maester' | ConvertTo-Json -Compress) |
      Should -BeExactly ($default | Where-Object name -CNE 'Maester' | ConvertTo-Json -Compress)
    $template = Get-Content (Join-Path $repoRoot 'pipelines/template-maester.yml') -Raw
    $template | Should -Match "default: '2.2.0'"
    $template | Should -Match "testResultsFiles: 'pester-engine.xml'"
    $template | Should -Match "Maester300OutputReady: 'false'"
  }

  It 'stops the actual 3.0 runner before module install for <Mode>' -ForEach @(
    @{ Mode = 'a schedule'; TfBuild = 'true'; Reason = 'Schedule'; Options = @{}; ErrorText = '*manually queued pipeline run*' }
    @{ Mode = 'a local invocation'; TfBuild = 'false'; Reason = 'Manual'; Options = @{}; ErrorText = '*manually queued pipeline run*' }
    @{ Mode = 'a combined 2.2 custom request'; TfBuild = 'true'; Reason = 'Manual'; Options = @{ EnableCustomTests = $true }; ErrorText = '*2.2 approved custom package*' }
  ) {
    $savedBuild = $env:TF_BUILD
    $savedReason = $env:BUILD_REASON
    try {
      $env:TF_BUILD = $TfBuild
      $env:BUILD_REASON = $Reason
      $runner = Join-Path $repoRoot 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
      { & $runner -MaesterVersion '3.0.0' @Options } | Should -Throw $ErrorText
    }
    finally {
      $env:TF_BUILD = $savedBuild
      $env:BUILD_REASON = $savedReason
    }
  }

  It 'rejects <Case> in the rendered 3.0 binding before installation' -ForEach @(
    'missing account','unrendered ID','account substitution','subscription substitution','tenant substitution',
    'other subscription in ID','child ID','path traversal','empty tenant','invalid subscription'
  ).ForEach({ @{ Case = $_ } }) {
    $tenant = '11111111-1111-4111-8111-111111111111'
    $subscription = '22222222-2222-4222-8222-222222222222'
    $other = '33333333-3333-4333-8333-333333333333'
    $name = 'fixtureaccount'
    $resource = "/subscriptions/$subscription/resourceGroups/fixture/providers/Microsoft.Storage/storageAccounts/$name"
    $bindings = @{
      TF_BUILD = 'true'; BUILD_REASON = 'Manual'
      MAESTER300_ARCHIVE_ID = $resource; MAESTER300_ARCHIVE_NAME = $name
      MAESTER300_ARCHIVE_SUBSCRIPTION = $subscription; MAESTER300_ARCHIVE_TENANT = $tenant
    }
    switch ($Case) {
      'missing account' { $name = '' }
      'unrendered ID' { $bindings.MAESTER300_ARCHIVE_ID = '__STORAGE_ACCOUNT_RESOURCE_ID__' }
      'account substitution' { $name = 'otheraccount' }
      'subscription substitution' { $subscription = $other }
      'tenant substitution' { $tenant = $other }
      'other subscription in ID' { $bindings.MAESTER300_ARCHIVE_ID = $resource.Replace($subscription, $other) }
      'child ID' { $bindings.MAESTER300_ARCHIVE_ID += '/blobServices/default' }
      'path traversal' { $bindings.MAESTER300_ARCHIVE_ID = $resource.Replace('/fixture/', '/../') }
      'empty tenant' { $tenant = $bindings.MAESTER300_ARCHIVE_TENANT = [guid]::Empty.ToString() }
      'invalid subscription' { $subscription = $bindings.MAESTER300_ARCHIVE_SUBSCRIPTION = '000' }
    }
    $saved = @{}
    try {
      foreach ($key in $bindings.Keys) {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, $bindings[$key])
      }
      $runner = Join-Path $repoRoot 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
      { & $runner -MaesterVersion '3.0.0' -TenantId $tenant -SubscriptionId $subscription -StorageAccountName $name } |
        Should -Throw '*assessment.archiveBindingInvalid*'
    } finally {
      foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
    }
  }

  It 'rejects unverifiable Graph capabilities and the report-settings write permission' {
    { Assert-Maester300GraphContext -Context $null } | Should -Throw '*capabilityEvidenceUnavailable*'
    { Assert-Maester300GraphContext -Context ([pscustomobject]@{ Scopes = @('Policy.Read.All', 'ReportSettings.ReadWrite.All') }) } |
      Should -Throw '*reportSettingsWriteRequiresExplicitOptIn*'
    { Assert-Maester300GraphContext -Context ([pscustomobject]@{ Scopes = @('Policy.Read.All') }) } | Should -Not -Throw
  }

  It 'verifies the exact private project using the existing job token without following redirects' {
    $projectId = 'a12b7109-db12-478b-b504-4aa4e43de025'
    $previous = @{}
    $bindings = @{
      SYSTEM_COLLECTIONURI = 'https://dev.azure.com/example/'
      SYSTEM_TEAMPROJECTID = $projectId
      SYSTEM_ACCESSTOKEN = 'synthetic-job-token'
    }
    foreach ($name in $bindings.Keys) {
      $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
      [Environment]::SetEnvironmentVariable($name, $bindings[$name], 'Process')
    }
    try {
      Mock Invoke-RestMethod -ModuleName Maester.Assessment300 {
        [pscustomobject]@{ id = $env:SYSTEM_TEAMPROJECTID; visibility = 'private' }
      }
      { Assert-Maester300PrivateAdoProject } | Should -Not -Throw
      Should -Invoke Invoke-RestMethod -ModuleName Maester.Assessment300 -Times 1 -Exactly -ParameterFilter {
        $Uri.AbsoluteUri -ceq "https://dev.azure.com/example/_apis/projects/${env:SYSTEM_TEAMPROJECTID}?api-version=7.1" -and
        $MaximumRedirection -eq 0 -and $Authentication -eq 'Bearer'
      }
      Mock Invoke-RestMethod -ModuleName Maester.Assessment300 {
        [pscustomobject]@{ id = $env:SYSTEM_TEAMPROJECTID; visibility = 'public' }
      }
      { Assert-Maester300PrivateAdoProject } | Should -Throw '*projectPrivacyUnverified*'
      $env:SYSTEM_COLLECTIONURI = 'https://dev.azure.com.example.invalid/'
      { Assert-Maester300PrivateAdoProject } | Should -Throw '*projectPrivacyUnverified*'
      Should -Invoke Invoke-RestMethod -ModuleName Maester.Assessment300 -Times 2 -Exactly
    }
    finally {
      foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process') }
    }
  }
}
