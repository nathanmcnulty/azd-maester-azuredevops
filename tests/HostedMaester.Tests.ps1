Describe 'Deployable Maester 3.0 assessments' {
  BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $repo 'scripts/Maester.AssessmentAuthorization.psm1') -Force
    $mockMaester = New-Module -Name Maester -ScriptBlock {
      function Invoke-Maester {
        [CmdletBinding()]
        param(
          $Path, $Config, [string[]]$TestId, $OutputFolder, $OutputFolderFileName, $PesterConfiguration,
          [switch]$SkipGraphConnect, [switch]$SkipPack, [switch]$SkipVersionCheck,
          [switch]$DisableTelemetry, [switch]$NonInteractive, [switch]$PassThru
        )
        if (!$SkipPack -or !$SkipGraphConnect -or !$DisableTelemetry -or !$NonInteractive -or
            (Get-ChildItem -LiteralPath $Path -Force) -or $PesterConfiguration.TestResult.OutputFormat -cne 'NUnit3') {
          throw 'Unexpected assessment options'
        }
        $global:HostedMaesterFixture.Selected = $TestId
        $report = Join-Path $OutputFolder "$OutputFolderFileName.html"
        '<html>fixture</html>' | Set-Content -LiteralPath $report
        if ($global:HostedMaesterFixture.Incomplete) {
          '<test-run><test-suite runstate="NotRunnable" result="Failed"><failure /></test-suite></test-run>' |
            Set-Content -LiteralPath $PesterConfiguration.TestResult.OutputPath
        }
        [pscustomobject]@{
          CatalogVersion = '3.0.0'; SchemaVersion = '2.1'; EndOfJson = 'EndOfJson'
          Selection = [pscustomobject]@{ DryRun = $false }
          OutputFiles = [pscustomobject]@{ OutputHtmlFile = $report }
          Tests = @(
            [pscustomobject]@{ Id = 'MT.1068'; Format = 'Native'; Result = 'Passed' }
            [pscustomobject]@{ Id = 'MT.1069'; Format = 'Native'; Result = 'Failed' }
            [pscustomobject]@{ Id = 'MT.1238'; Format = 'Native'; Result = 'NotRun' }
          )
          TotalCount = 3; PassedCount = 1; FailedCount = 1; InvestigateCount = 0
          SkippedCount = 0; NotRunCount = 1; ErrorCount = 0
        }
      }
      function Export-MtTestResultXml {
        param($MaesterResults, $Path, $Format)
        '<testsuites tests="2"><testsuite><testcase/><testcase><failure/></testcase></testsuite></testsuites>' |
          Set-Content -LiteralPath $Path
      }
      Export-ModuleMember -Function Invoke-Maester
    } | Import-Module -PassThru
  }
  BeforeEach {
    $global:HostedMaesterFixture = @{ Incomplete = $false; Selected = @() }
    $output = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $junit = Join-Path $output 'test-results.xml'
  }
  AfterAll {
    Remove-Module -ModuleInfo $mockMaester
    Remove-Variable -Name HostedMaesterFixture -Scope Global -ErrorAction SilentlyContinue
  }

  It 'uses the authorization policy checks by default and preserves genuine findings' {
    $result = Invoke-MaesterHostedAssessment -OutputDirectory $output -JUnitPath $junit
    ($global:HostedMaesterFixture.Selected -join ',') | Should -BeExactly 'MT.1068,MT.1069'
    $result.Evidence.Counts.FailedCount | Should -Be 1
    $result.Evidence.JunitTests | Should -Be 2
    $junit | Should -Exist
  }

  It 'includes the access review and app protection tests only when opted in' {
    $null = Invoke-MaesterHostedAssessment -OutputDirectory $output -JUnitPath $junit -IncludeAdditionalGraphChecks
    $global:HostedMaesterFixture.Selected.Count | Should -Be 18
    $global:HostedMaesterFixture.Selected | Should -Contain 'CIS.M365.5.3.2'
    $global:HostedMaesterFixture.Selected | Should -Contain 'MT.1251'
  }

  It 'rejects a discovery failure visible only in raw NUnit before exporting results' {
    $global:HostedMaesterFixture.Incomplete = $true
    { Invoke-MaesterHostedAssessment -OutputDirectory $output -JUnitPath $junit } |
      Should -Throw '*assessment.pesterEngineFailure*'
    $junit | Should -Not -Exist
  }
}
