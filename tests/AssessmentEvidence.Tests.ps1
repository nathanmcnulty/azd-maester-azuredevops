BeforeAll {
  $repoRoot = Split-Path $PSScriptRoot -Parent
  Import-Module (Join-Path $repoRoot 'scripts/Maester.AssessmentEvidence.psm1') -Force

  $script:fixtureTenantId = '11111111-1111-4111-8111-111111111111'
  $script:fixtureRunId = '22222222-2222-4222-8222-222222222222'
  $script:fixtureCatalog = @(
    [pscustomobject]@{ Id = 'MT.1068'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/entra/Test.MT.1068.ps1'; Service = @('Graph') }
    [pscustomobject]@{ Id = 'MT.1069'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/entra/Test.MT.1069.ps1'; Service = @('Graph') }
    [pscustomobject]@{ Id = 'MT.1001'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/entra/Test.MT.1001.ps1'; Service = @('Graph') }
    [pscustomobject]@{ Id = 'MT.1002'; Source = 'Maester'; Format = 'Native'; File = 'tests/maester/entra/Test.MT.1002.ps1'; Service = @('Graph') }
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

function Send-MtMail {
  param($MaesterResults, [string]$Recipient, [string]$UserId, [string]$Subject = 'Maester Test Results', [switch]$CreateBodyOnly)
  if ($CreateBodyOnly) {
    return @{
      message = @{
        subject = $Subject
        body = @{ contentType = 'HTML'; content = '<html>summary</html>' }
        toRecipients = @(@{ emailAddress = @{ address = $Recipient } })
      }
    }
  }
  # Reproduce upstream silent return without reaching Graph transport when called without -CreateBodyOnly
  Write-Warning 'Simulated silent Test-MtContext return'
  return
}

Export-ModuleMember -Function Get-MtHtmlReport, Export-MtTestResultXml, Send-MtMail
'@
  Set-Content -LiteralPath (Join-Path $script:fakeMaesterRoot 'Maester.psm1') -Value $fakePsm1 -Encoding utf8
  Set-Content -LiteralPath (Join-Path $script:fakeMaesterRoot 'Maester.psd1') -Value "@{ RootModule = 'Maester.psm1'; ModuleVersion = '3.0.0'; FunctionsToExport = @('Get-MtHtmlReport','Export-MtTestResultXml','Send-MtMail') }" -Encoding utf8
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

    # Only the fixture template digest is substituted; report files use the real hash.
    Mock Get-FileHash -ModuleName Maester.AssessmentEvidence {
      Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath -Algorithm $Algorithm
    }
    Mock Get-FileHash -ModuleName Maester.AssessmentEvidence -ParameterFilter { $LiteralPath -like '*ReportTemplate.html' } {
      [pscustomobject]@{ Hash = '7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22' }
    }
  }

  It 'accepts healthy native 3.0.0 results, verifies every JUnit testcase, binds report data, and returns verified byte snapshots' {
    $tests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Failed'),
      (New-NativeRow -Id 'MT.1001' -Result 'Skipped'),
      (New-NativeRow -Id 'MT.1002' -Result 'NotRun')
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
      (New-NativeRow -Id 'MT.1001' -Result 'Skipped')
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

Describe 'Truthful app-only Send-Maester300Mail transport' {
  It 'posts directly to the explicit approved sender mailbox and fails closed on Graph error' {
    $script:capturedGraphCalls = [Collections.Generic.List[object]]::new()
    function global:Invoke-MgGraphRequest {
      param([string]$Method, [string]$Uri, $Body, [string]$ContentType)
      $script:capturedGraphCalls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body })
      if ($Uri -like '*fail-sender*') { throw 'Graph 403 Forbidden' }
    }
    try {
      $res = Send-Maester300Mail -MaesterResults ([pscustomobject]@{ Tests = @() }) -Recipient 'secops@contoso.com' -SenderUserId 'maester-sender@contoso.com'
      $res.Status | Should -Be 'Accepted'
      $script:capturedGraphCalls.Count | Should -Be 1
      $script:capturedGraphCalls[0].Method | Should -Be 'POST'
      $script:capturedGraphCalls[0].Uri | Should -Be 'https://graph.microsoft.com/v1.0/users/maester-sender%40contoso.com/sendMail'

      { Send-Maester300Mail -MaesterResults ([pscustomobject]@{ Tests = @() }) -Recipient 'secops@contoso.com' -SenderUserId 'fail-sender@contoso.com' } |
        Should -Throw '*Graph 403 Forbidden*'

      { Send-Maester300Mail -MaesterResults ([pscustomobject]@{ Tests = @() }) -Recipient 'secops@contoso.com' -SenderUserId '   ' } |
        Should -Throw '*assessment.mailSenderRequired*'
    }
    finally {
      Remove-Item Function:\Invoke-MgGraphRequest -ErrorAction SilentlyContinue
    }
  }
}

Describe 'Maester runtime least-privilege capability verification' {
  It 'accepts connected Minimal scopes when mail and report settings writes are disabled' {
    $ctx = [pscustomobject]@{
      Scopes = @('Directory.Read.All', 'Policy.Read.All', 'Reports.Read.All')
    }
    $caps = Get-MaesterRuntimeCapabilities -Context $ctx -IncludeMailSend $false -IncludeReportSettingsWrite $false
    $caps.ObservedScopeCount | Should -Be 3
    $caps.MailSendObserved | Should -BeFalse
    $caps.ReportSettingsWriteObserved | Should -BeFalse
  }

  It 'rejects missing Graph context, missing Mail.Send when mail is enabled, and unrequested ReportSettings.ReadWrite.All' {
    { Get-MaesterRuntimeCapabilities -Context $null -IncludeMailSend $false -IncludeReportSettingsWrite $false } |
      Should -Throw '*assessment.capabilityEvidenceUnavailable*'

    $noMailCtx = [pscustomobject]@{ Scopes = @('Policy.Read.All') }
    { Get-MaesterRuntimeCapabilities -Context $noMailCtx -IncludeMailSend $true -IncludeReportSettingsWrite $false } |
      Should -Throw '*assessment.mailSendCapabilityMissing*'

    $writeCtx = [pscustomobject]@{ Scopes = @('Policy.Read.All', 'ReportSettings.ReadWrite.All') }
    { Get-MaesterRuntimeCapabilities -Context $writeCtx -IncludeMailSend $false -IncludeReportSettingsWrite $false } |
      Should -Throw '*assessment.reportSettingsWriteRequiresExplicitOptIn*'
  }
}
