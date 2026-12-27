Describe 'Deployable Maester 3.0 assessments' {
  BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $repo 'scripts/Maester.AssessmentAuthorization.psm1') -Force
    $catalogPath = Join-Path $TestDrive 'Maester.TestCatalog.json'
    @{
      CatalogVersion = '3.0.0'
      Tests = @(
        @{ Id = 'MT.1024'; Service = @('Graph'); InstanceSource = 'Recommendation' }
        @{ Id = 'MT.1068'; Service = @('Graph'); InstanceSource = $null }
        @{ Id = 'MT.1069'; Service = @('Graph'); InstanceSource = $null }
        @{ Id = 'MT.1238'; Service = @('Graph'); InstanceSource = $null }
        @{ Id = 'AZ.Fixture'; Service = @('Azure'); InstanceSource = 'Inventory' }
        @{ Id = 'EXO.Fixture'; Service = @('ExchangeOnline'); InstanceSource = $null }
        @{ Id = 'TEAMS.Fixture'; Service = @('Teams'); InstanceSource = $null }
      )
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $catalogPath
    $mockMaester = New-Module -Name Maester -ScriptBlock {
      function Invoke-Maester {
        [CmdletBinding()]
        param(
          $Path, $Config, [string[]]$TestId, [string[]]$ExcludeTestId, $OutputFolder, $OutputFolderFileName, $PesterConfiguration,
          [switch]$SkipGraphConnect, [switch]$SkipPack, [switch]$SkipVersionCheck,
          [switch]$DisableTelemetry, [switch]$NonInteractive, [switch]$PassThru
        )
        if (!$SkipPack -or !$SkipGraphConnect -or !$DisableTelemetry -or !$NonInteractive -or
            (Get-ChildItem -LiteralPath $Path -Force) -or $PesterConfiguration.TestResult.OutputFormat -cne 'NUnit3') {
          throw 'Unexpected assessment options'
        }
        if ($TestId.Count) { throw 'Hosted assessment narrowed the catalog with TestId.' }
        $global:HostedMaesterFixture.Excluded = $ExcludeTestId
        $report = Join-Path $OutputFolder "$OutputFolderFileName.html"
        '<html>fixture</html>' | Set-Content -LiteralPath $report
        if ($global:HostedMaesterFixture.Incomplete) {
          '<test-run><test-suite runstate="NotRunnable" result="Failed"><failure /></test-suite></test-run>' |
            Set-Content -LiteralPath $PesterConfiguration.TestResult.OutputPath
        }
        [pscustomobject]@{
          CurrentVersion = [version]'3.0.0'; CatalogVersion = '3.0.0'; SchemaVersion = '2.1'; EndOfJson = 'EndOfJson'
          Selection = [pscustomobject]@{ DryRun = $false }
          OutputFiles = [pscustomobject]@{ OutputHtmlFile = $report }
          Tests = @(
            [pscustomobject]@{ Id = 'MT.1068'; Format = 'Native'; Result = 'Passed' }
            [pscustomobject]@{ Id = 'MT.1069'; Format = 'Native'; Result = 'Failed' }
            [pscustomobject]@{ Id = 'MT.1024.fixture'; Format = 'Native'; Result = 'Passed' }
            [pscustomobject]@{ Id = 'MT.1238'; Format = 'Native'; Result = 'NotRun' }
          )
          TotalCount = 4; PassedCount = 2; FailedCount = 1; InvestigateCount = 0
          SkippedCount = 0; NotRunCount = 1; ErrorCount = 0
        }
      }
      function Export-MtTestResultXml {
        param($MaesterResults, $Path, $Format)
        '<testsuites tests="3"><testsuite><testcase/><testcase/><testcase><failure/></testcase></testsuite></testsuites>' |
          Set-Content -LiteralPath $Path
      }
      Export-ModuleMember -Function Invoke-Maester
    } | Import-Module -PassThru
  }
  BeforeEach {
    $global:HostedMaesterFixture = @{ Incomplete = $false; Excluded = @() }
    $output = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $junit = Join-Path $output 'test-results.xml'
  }
  AfterAll {
    Remove-Module -ModuleInfo $mockMaester
    Remove-Variable -Name HostedMaesterFixture -Scope Global -ErrorAction SilentlyContinue
  }

  It 'keeps broad Graph coverage and enabled connectors while excluding mapped permission gaps' {
    $result = Invoke-MaesterHostedAssessment -OutputDirectory $output -JUnitPath $junit -CatalogPath $catalogPath -IncludeExchange $true -IncludeTeams $true
    $global:HostedMaesterFixture.Excluded | Should -Contain 'MT.1238'
    $global:HostedMaesterFixture.Excluded | Should -Contain 'CIS.M365.5.3.2'
    $global:HostedMaesterFixture.Excluded | Should -Contain 'MT.1060'
    $global:HostedMaesterFixture.Excluded | Should -Contain 'MT.1060.*'
    $global:HostedMaesterFixture.Excluded | Should -Contain 'AZ.Fixture.*'
    $global:HostedMaesterFixture.Excluded | Should -Not -Contain 'EXO.Fixture'
    $global:HostedMaesterFixture.Excluded | Should -Not -Contain 'TEAMS.Fixture'
    $global:HostedMaesterFixture.Excluded | Should -Not -Contain 'MT.1024'
    $result.Evidence.Counts.PassedCount | Should -Be 2
    $result.Evidence.Counts.FailedCount | Should -Be 1
    $result.Evidence.JunitTests | Should -Be 3
    $junit | Should -Exist
  }

  It 'includes the access review and app protection tests only when opted in' {
    $null = Invoke-MaesterHostedAssessment -OutputDirectory $output -JUnitPath $junit -CatalogPath $catalogPath -IncludeAdditionalGraphChecks -IncludeAzure $true
    $global:HostedMaesterFixture.Excluded | Should -Not -Contain 'CIS.M365.5.3.2'
    $global:HostedMaesterFixture.Excluded | Should -Not -Contain 'MT.1251'
    $global:HostedMaesterFixture.Excluded | Should -Not -Contain 'AZ.Fixture'
    $global:HostedMaesterFixture.Excluded | Should -Contain 'MT.1060'
    $global:HostedMaesterFixture.Excluded | Should -Contain 'MT.1060.*'
    $global:HostedMaesterFixture.Excluded | Should -Contain 'EXO.Fixture'
  }

  It 'rejects a discovery failure visible only in raw NUnit before exporting results' {
    $global:HostedMaesterFixture.Incomplete = $true
    { Invoke-MaesterHostedAssessment -OutputDirectory $output -JUnitPath $junit -CatalogPath $catalogPath } |
      Should -Throw '*assessment.pesterEngineFailure*'
    $junit | Should -Not -Exist
  }
}
