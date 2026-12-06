BeforeAll {
  $repoRoot = Split-Path $PSScriptRoot -Parent
  Import-Module (Join-Path $repoRoot 'scripts/Maester.AssessmentEvidence.psm1') -Force

  function New-NativeRow {
    param(
      [string]$Id,
      [string]$Result,
      [string]$ScriptBlockFile = "tests/maester/entra/Test.$Id.ps1",
      [string]$Source = 'Maester',
      [string]$Format = 'Native',
      [object[]]$ErrorRecord = @()
    )
    [pscustomobject]@{
      Id              = $Id
      Result          = $Result
      Source          = $Source
      Format          = $Format
      ScriptBlockFile = $ScriptBlockFile
      ErrorRecord     = $ErrorRecord
    }
  }

  function New-Maester300Result {
    param(
      [object[]]$Tests,
      [string]$ReportPath,
      [string]$Version = '3.0.0',
      [string]$EndOfJson = 'EndOfJson'
    )
    $passed = @($Tests | Where-Object Result -CEQ 'Passed').Count
    $failed = @($Tests | Where-Object Result -CEQ 'Failed').Count
    $errored = @($Tests | Where-Object Result -CEQ 'Error').Count
    $investigate = @($Tests | Where-Object Result -CEQ 'Investigate').Count
    $skipped = @($Tests | Where-Object Result -CEQ 'Skipped').Count
    $notRun = @($Tests | Where-Object Result -CEQ 'NotRun').Count
    [pscustomobject]@{
      CurrentVersion   = $Version
      EndOfJson        = $EndOfJson
      Tests            = $Tests
      PassedCount      = $passed
      FailedCount      = $failed
      ErrorCount       = $errored
      InvestigateCount = $investigate
      SkippedCount     = $skipped
      NotRunCount      = $notRun
      TotalCount       = @($Tests).Count
      OutputFiles      = [pscustomobject]@{ OutputHtmlFile = $ReportPath }
    }
  }
}

Describe 'Maester 3.0.0 assessment evidence gate' {
  BeforeEach {
    $script:workDir = Join-Path $TestDrive ("evidence-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:workDir -Force | Out-Null
    $script:reportPath = Join-Path $script:workDir 'assessment.html'
    $script:junitPath = Join-Path $script:workDir 'test-results.xml'
    Set-Content -LiteralPath $script:reportPath -Value '<html><body>Maester 3.0.0 report</body></html>'
  }

  It 'accepts healthy native 3.0.0 results with policy findings, core controls, and reconciled JUnit' {
    $tests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Failed'),
      (New-NativeRow -Id 'MT.1001' -Result 'Skipped'),
      (New-NativeRow -Id 'MT.1002' -Result 'NotRun')
    )
    $result = New-Maester300Result -Tests $tests -ReportPath $script:reportPath
    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="3" failures="1" skipped="1" time="0.500" />'

    $evidence = Get-MaesterAssessmentEvidence -Output @('noise', $result) -JunitPath $script:junitPath -ReportPath $script:reportPath
    $evidence.Outcome | Should -Be 'Completed'
    $evidence.MaesterVersion | Should -Be '3.0.0'
    $evidence.Counts.PassedCount | Should -Be 1
    $evidence.Counts.FailedCount | Should -Be 1
    $evidence.Counts.ErrorCount | Should -Be 0
    $evidence.Counts.SkippedCount | Should -Be 1
    $evidence.Counts.NotRunCount | Should -Be 1
    $evidence.CoreCases['MT.1068'] | Should -Be 'Passed'
    $evidence.CoreCases['MT.1069'] | Should -Be 'Failed'
    $evidence.JunitTests | Should -Be 3
    $evidence.JunitFailures | Should -Be 1
    $evidence.JunitSkipped | Should -Be 1
    $evidence.ReportSha256 | Should -Match '^[a-f0-9]{64}$'
    $evidence.JunitSha256 | Should -Match '^[a-f0-9]{64}$'
  }

  It 'rejects typed Error rows even when JUnit projects them as skipped with zero errors' {
    $tests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1005' -Result 'Error')
    )
    $result = New-Maester300Result -Tests $tests -ReportPath $script:reportPath
    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="3" failures="0" skipped="1" time="0.200" />'

    { Get-MaesterAssessmentEvidence -Output @($result) -JunitPath $script:junitPath -ReportPath $script:reportPath } |
      Should -Throw '*assessment.maesterErrors*'
  }

  It 'rejects skipped or spoofed core controls MT.1068 and MT.1069' {
    $skippedCore = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Skipped'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed')
    )
    $result1 = New-Maester300Result -Tests $skippedCore -ReportPath $script:reportPath
    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="2" failures="0" skipped="1" time="0.100" />'
    { Get-MaesterAssessmentEvidence -Output @($result1) -JunitPath $script:junitPath -ReportPath $script:reportPath } |
      Should -Throw '*assessment.coreNotExecuted*'

    $spoofedCore = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed' -Source 'Custom'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed')
    )
    $result2 = New-Maester300Result -Tests $spoofedCore -ReportPath $script:reportPath
    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="2" failures="0" skipped="0" time="0.100" />'
    { Get-MaesterAssessmentEvidence -Output @($result2) -JunitPath $script:junitPath -ReportPath $script:reportPath } |
      Should -Throw '*assessment.coreNotExecuted*'
  }

  It 'rejects unexpected ErrorRecord on native checks and unclassified ErrorRecord on Pester checks' {
    $nativeWithErr = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Failed' -ErrorRecord @([pscustomobject]@{ FullyQualifiedErrorId = 'RuntimeException' })),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed')
    )
    $result1 = New-Maester300Result -Tests $nativeWithErr -ReportPath $script:reportPath
    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="2" failures="1" skipped="0" time="0.100" />'
    { Get-MaesterAssessmentEvidence -Output @($result1) -JunitPath $script:junitPath -ReportPath $script:reportPath } |
      Should -Throw '*assessment.unclassifiedFailure*'

    $pesterUnclassified = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed'),
      (New-NativeRow -Id 'CUSTOM.1' -Result 'Failed' -Format 'Pester' -Source 'Custom' -ErrorRecord @([pscustomobject]@{ FullyQualifiedErrorId = 'IOException' }))
    )
    $result2 = New-Maester300Result -Tests $pesterUnclassified -ReportPath $script:reportPath
    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="3" failures="1" skipped="0" time="0.100" />'
    { Get-MaesterAssessmentEvidence -Output @($result2) -JunitPath $script:junitPath -ReportPath $script:reportPath } |
      Should -Throw '*assessment.unclassifiedFailure*'
  }

  It 'rejects wrong Maester version, JUnit count mismatch, DTD XML, and report path mismatch' {
    $tests = @(
      (New-NativeRow -Id 'MT.1068' -Result 'Passed'),
      (New-NativeRow -Id 'MT.1069' -Result 'Passed')
    )
    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="2" failures="0" skipped="0" time="0.100" />'

    $wrongVersion = New-Maester300Result -Tests $tests -ReportPath $script:reportPath -Version '2.2.0'
    { Get-MaesterAssessmentEvidence -Output @($wrongVersion) -JunitPath $script:junitPath -ReportPath $script:reportPath } |
      Should -Throw '*assessment.resultInvalid*'

    $validResult = New-Maester300Result -Tests $tests -ReportPath $script:reportPath
    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="1" failures="0" skipped="0" time="0.100" />'
    { Get-MaesterAssessmentEvidence -Output @($validResult) -JunitPath $script:junitPath -ReportPath $script:reportPath } |
      Should -Throw '*assessment.junitCountMismatch*'

    Set-Content -LiteralPath $script:junitPath -Value '<!DOCTYPE foo [<!ENTITY xxe "bad">]><testsuites name="Maester" tests="2" failures="0" skipped="0" />'
    { Get-MaesterAssessmentEvidence -Output @($validResult) -JunitPath $script:junitPath -ReportPath $script:reportPath } |
      Should -Throw '*assessment.junitInvalid*'

    Set-Content -LiteralPath $script:junitPath -Value '<testsuites name="Maester" tests="2" failures="0" skipped="0" time="0.100" />'
    $otherReport = Join-Path $script:workDir 'other.html'
    Set-Content -LiteralPath $otherReport -Value '<html>other</html>'
    { Get-MaesterAssessmentEvidence -Output @($validResult) -JunitPath $script:junitPath -ReportPath $otherReport } |
      Should -Throw '*assessment.reportMismatch*'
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
