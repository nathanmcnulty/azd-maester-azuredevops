BeforeAll {
  Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/PipelineValidation.Core.psm1') -Force
  function global:Invoke-ADOPSRestMethod {
    param([string]$Method, [string]$Uri)
    if ($Uri -match '/timeline\?') { return [pscustomobject]@{ records = $script:records } }
    if ($Uri -match '/artifacts\?') { return [pscustomobject]@{ value = $script:artifacts } }
    if ($Uri -eq 'https://logs/runner') { return $script:runnerLog }
    if ($Uri -eq 'https://logs/tests') { return $script:testLog }
    throw "Unexpected test URI: $Uri"
  }
  function New-TimelineTask($name, $result, $logUrl) {
    [pscustomobject]@{ type = 'Task'; name = $name; state = 'completed'; result = $result; log = [pscustomobject]@{ url = $logUrl } }
  }
}

Describe 'Failed Maester pipeline classification' {
  BeforeEach {
    $script:records = @(
      ([pscustomobject]@{ type = 'Job'; name = 'MaesterRun'; state = 'completed'; result = 'failed' }),
      (New-TimelineTask 'Checkout' 'succeeded' ''),
      (New-TimelineTask 'Run Maester' 'failed' 'https://logs/runner'),
      (New-TimelineTask 'Publish Maester Html Report' 'succeeded' ''),
      (New-TimelineTask 'Publish Pester Test Results' 'succeeded' 'https://logs/tests')
    )
    $script:artifacts = @([pscustomobject]@{ name = 'TestResults' })
    $script:runnerLog = 'AZD_MAESTER_RESULT=FINDINGS;FAILED=3'
    $script:testLog = 'There are one or more test failures detected in result files'
  }

  It 'accepts a completed run whose sole task failures are recorded test findings' {
    $script:runnerLog = '2026-10-03 11:00:00 AZD_MAESTER_RESULT=FINDINGS;FAILED=3'
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeTrue
  }

  It 'rejects a report publication failure even when the Maester log has findings' {
    $script:records[3].result = 'failed'
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
  }

  It 'rejects a second unrelated failed task' {
    $script:records += New-TimelineTask 'Upload output' 'failed' ''
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
  }

  It 'rejects an unrelated NUnit publisher failure' {
    $script:records[4].result = 'failed'
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
  }

  It 'rejects an additional failed job with no task record' {
    $script:records += [pscustomobject]@{ type = 'Job'; name = 'OtherJob'; state = 'completed'; result = 'failed' }
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
  }

  It 'rejects a missing artifact or missing runner finding marker' {
    $script:artifacts = @()
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
    $script:artifacts = @([pscustomobject]@{ name = 'TestResults' })
    $script:runnerLog = 'AzurePowerShell failed to import a module'
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
  }

  It 'rejects incomplete, ambiguous, and skipped task timelines' {
    $script:records[2].state = 'inProgress'
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
    $script:records[2].state = 'completed'
    $script:records += New-TimelineTask 'Run Maester' 'succeeded' ''
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
    $script:records = @($script:records | Select-Object -First 5)
    $script:records[1].result = 'skipped'
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
  }
}

AfterAll { Remove-Item Function:\Invoke-ADOPSRestMethod -ErrorAction SilentlyContinue }

Describe 'Maester assessment outcome boundary' {
  BeforeAll {
    $runnerPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($runnerPath, [ref]$null, [ref]$parseErrors)
    $parseErrors | Should -BeNullOrEmpty
    $functionAst = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-VerifiedMaesterFindingCount'
    }, $true)
    . ([scriptblock]::Create($functionAst.Extent.Text))
    Import-Module (Join-Path (Split-Path $runnerPath) 'Maester.AssessmentAuthorization.psm1') -Force
    $outputInitializer = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Initialize-MaesterPipelineOutputFolder'
    }, $true)
    . ([scriptblock]::Create($outputInitializer.Extent.Text))
    $policyAst = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.IfStatementAst] -and $node.Extent.Text.StartsWith('if ($failureCount -gt 0)')
    }, $true)
    $policyDecision = [scriptblock]::Create($policyAst.Extent.Text)
  }

  BeforeEach {
    $path = Join-Path $TestDrive 'result.xml'
    $assessment = [pscustomobject]@{
      Result = 'Passed'; TotalCount = 1; PassedCount = 1; FailedCount = 0; ErrorCount = 0
      InvestigateCount = 0; SkippedCount = 0; NotRunCount = 0; CurrentVersion = '2.2.0'; EndOfJson = 'EndOfJson'
      Tests = @([pscustomobject]@{ Result = 'Passed'; ErrorRecord = @() })
    }
    Set-Content -LiteralPath $path -Value '<test-results failures="0" errors="0" />'
  }

  It 'distinguishes the MT.1024 request from unrelated or empty discovery at <Site>' -ForEach @(
    @{ Site = 'exact-401'; Expected = '*could not read the Entra recommendations*'; File = 'Test-EntraRecommendations.Tests.ps1'; Folder = 'Maester/Entra'; Line = 13; Status = 401; Blocked = $true }
    @{ Site = 'exact-403'; Expected = '*could not read the Entra recommendations*'; File = 'Test-EntraRecommendations.Tests.ps1'; Folder = 'Maester/Entra'; Line = 13; Status = 403; Blocked = $true }
    @{ Site = 'empty-foreach'; File = 'Test-EntraRecommendations.Tests.ps1'; Folder = 'Maester/Entra'; Line = 11; Status = 0; Blocked = $false }
    @{ Site = 'foreign-file'; File = 'Test-EntraRecommendations.Tests.ps1'; Folder = 'Other/Entra'; Line = 13; Status = 401; Blocked = $false }
    @{ Site = 'entitlement-403'; Expected = '*unauthorized or forbidden Graph read*'; Folder = 'Maester/Entra'; File = 'Test-MtEntitlementManagementValidResourceRoles.Tests.ps1'; Line = 3; Status = 403; Blocked = $true }
    @{ Site = 'entitlement-404'; Folder = 'Maester/Entra'; File = 'Test-MtEntitlementManagementDeletedGroups.Tests.ps1'; Line = 3; Status = 404; Blocked = $false }
    @{ Site = 'unrelated-403'; Folder = 'Maester/Entra'; File = 'Test-Unrelated.Tests.ps1'; Line = 3; Status = 403; Blocked = $false }
  ) {
    $testRoot = Join-Path $TestDrive $Site
    $directory = Join-Path $testRoot $Folder
    $null = New-Item -ItemType Directory -Path $directory -Force
    $file = Join-Path $directory $File
    $failure = if ($Status) { 'throw [Net.Http.HttpRequestException]::new("Synthetic denial", $null, [Net.HttpStatusCode]{0})' -f $Status }
    else { 'throw [ArgumentException]::new("Empty ForEach", "ForEach")' }
    Set-Content -LiteralPath $file -Value (@('# Fixture') * ($Line - 1) + $failure)
    function Invoke-DiscoveryFixture {
      [CmdletBinding()]
      param([string]$Path)
      try { & $Path } catch {}
    }
    Invoke-DiscoveryFixture -Path $file -ErrorVariable capturedErrors
    @($capturedErrors).Count | Should -BeGreaterThan 0
    if ($Blocked) {
      { Assert-MaesterAssessmentRequests -TestsPath $testRoot -InvocationErrors $capturedErrors } |
        Should -Throw $Expected
    }
    else {
      { Assert-MaesterAssessmentRequests -TestsPath $testRoot -InvocationErrors $capturedErrors } |
        Should -Not -Throw
    }
  }

  It 'accepts a completed clean assessment and its NUnit evidence' {
    Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 0 -ResultPath $path | Should -Be 0
  }

  It 'treats authenticated policy assertions according to FailOnTestFailures=<Fail>' -ForEach @(
    @{ Fail = $false }
    @{ Fail = $true }
  ) {
    $errorRecord = [Management.Automation.ErrorRecord]::new([Exception]::new('Synthetic assertion'), 'PesterAssertionFailed', 'InvalidResult', $null)
    $assessment.Result = 'Failed'
    $assessment.FailedCount = 1
    $assessment.TotalCount = 2
    $assessment.Tests += [pscustomobject]@{ Result = 'Failed'; ErrorRecord = @($errorRecord) }
    Set-Content -LiteralPath $path -Value '<test-results failures="1" errors="0" />'
    $failureCount = Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 1 -ResultPath $path
    $failureCount | Should -Be 1
    $failOnTestFailuresBool = $Fail
    $messages = [Collections.Generic.List[string]]::new()
    try {
      & $policyDecision 6>&1 3>&1 | ForEach-Object { $messages.Add([string]$_) }
      $threw = $false
    } catch {
      $threw = $true
      $_.Exception.Message | Should -Match 'Maester test\(s\) failed'
    }
    $threw | Should -Be $Fail
    ($messages -match 'AZD_MAESTER_RESULT=FINDINGS;FAILED=1').Count | Should -Be ([int]$Fail)
  }

  It 'rejects a provider error even if the NUnit result presents it as a failed test' {
    $assessment.Result = 'Failed'
    $assessment.ErrorCount = 1
    $assessment.Tests[0] = [pscustomobject]@{
      Result = 'Error'
      ErrorRecord = @([Management.Automation.ErrorRecord]::new([System.Net.Http.HttpRequestException]::new('Synthetic provider failure'), 'ProviderFailure', 'ConnectionError', $null))
    }
    Set-Content -LiteralPath $path -Value '<test-results failures="1" errors="0" />'
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 1 -ResultPath $path } | Should -Throw '*1 structured execution error*'
  }

  It 'rejects a provider error projected as a policy failure even beside a valid assertion' {
    $assertion = [Management.Automation.ErrorRecord]::new([Exception]::new('Synthetic assertion'), 'PesterAssertionFailed', 'InvalidResult', $null)
    $provider = [Management.Automation.ErrorRecord]::new([Net.Http.HttpRequestException]::new('Synthetic authorization error'), 'ProviderFailure', 'PermissionDenied', $null)
    $assessment.Result = 'Failed'
    $assessment.PassedCount = 0
    $assessment.FailedCount = 1
    $assessment.Tests[0] = [pscustomobject]@{ Result = 'Failed'; ErrorRecord = @($assertion, $provider) }
    Set-Content -LiteralPath $path -Value '<test-results failures="1" errors="0" />'
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 1 -ResultPath $path } |
      Should -Throw '*execution error in an assessment row*'
  }

  It 'checks completion detail for <Id> with <Detail>' -ForEach @(
    @{ Id = 'MT.1024.synthetic'; Detail = 'operational'; Blocked = $true }
    @{ Id = 'MT.1070'; Detail = 'operational'; Blocked = $true }
    @{ Id = 'MT.1106'; Detail = 'missing'; Blocked = $true }
    @{ Id = 'MT.1107'; Detail = 'missing'; Blocked = $true }
    @{ Id = 'MT.1108'; Detail = 'missing'; Blocked = $true }
    @{ Id = 'MT.1109'; Detail = 'missing'; Blocked = $true }
    @{ Id = 'MT.1110'; Detail = 'missing'; Blocked = $true }
    @{ Id = 'MT.1070'; Detail = 'ordinary'; Blocked = $false }
    @{ Id = 'MT.1024.synthetic'; Detail = 'ordinary'; Blocked = $false }
    @{ Id = 'MT.10240.synthetic'; Detail = 'missing'; Blocked = $false }
    @{ Id = 'MT.11060'; Detail = 'missing'; Blocked = $false }
    @{ Id = 'MT.1005'; Detail = 'missing'; Blocked = $false }
  ) {
    $assertion = [Management.Automation.ErrorRecord]::new([Exception]::new('Synthetic assertion'), 'PesterAssertionFailed', 'InvalidResult', $null)
    $assessment.Result = 'Failed'
    $assessment.PassedCount = 0
    $assessment.FailedCount = 1
    $assessment.Tests[0] = [pscustomobject]@{
      Id = $Id
      Result = 'Failed'
      ErrorRecord = @($assertion)
      ResultDetail = switch -CaseSensitive ($Detail) {
        'operational' { @{
          TestSkipped = 'Error'
          SkippedReason = 'An error occurred while running the test. Status: 401 (Unauthorized)'
          TestResult = 'Error. An error occurred while running the test.'
        } }
        'ordinary' { @{
          TestSkipped = ''
          SkippedReason = $null
          TestResult = 'Policy permits unauthorized devices and a catalog name contains Forbidden.'
        } }
      }
    }
    Set-Content -LiteralPath $path -Value '<testsuites failures="1" errors="0" />'
    if ($Blocked) {
      { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 1 -ResultPath $path } |
        Should -Throw '*lacked completed policy evidence*'
    }
    else {
      Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 1 -ResultPath $path | Should -Be 1
    }
  }

  It 'reports only a bounded count when an otherwise clean result is accompanied by errors' {
    $provider = [Management.Automation.ErrorRecord]::new([Exception]::new('private synthetic response'), 'ProviderFailure', 'PermissionDenied', $null)
    { Get-VerifiedMaesterFindingCount -Output @($assessment, $provider) -PesterExitCode 0 -ResultPath $path } |
      Should -Throw 'Maester emitted 1 execution error record(s) on the error stream.'
  }

  It 'rejects an incomplete or unpinned summary and inconsistent skip counts' {
    $assessment.CurrentVersion = '2.3.0'
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 0 -ResultPath $path } | Should -Throw '*complete locked assessment*'
    $assessment.CurrentVersion = '2.2.0'
    $assessment.EndOfJson = $null
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 0 -ResultPath $path } | Should -Throw '*complete locked assessment*'
    $assessment.EndOfJson = 'EndOfJson'
    $assessment.SkippedCount = 1
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 0 -ResultPath $path } | Should -Throw '*do not reconcile*'
  }

  It 'rejects failed tests without affirmative assertion records' {
    $assessment.Result = 'Failed'
    $assessment.FailedCount = 1
    $assessment.PassedCount = 0
    $assessment.Tests[0].Result = 'Failed'
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 1 -ResultPath $path } | Should -Throw '*without a policy assertion*'
  }

  It 'rejects a Pester block or container failure even with a zero Maester ErrorCount' {
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 1 -ResultPath $path } | Should -Throw '*do not reconcile*'
  }

  It 'rejects missing, malformed, and inconsistent result artifacts' {
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 0 -ResultPath (Join-Path $TestDrive 'missing.xml') } |
      Should -Throw '*not generated*'
    Set-Content -LiteralPath $path -Value '<unknown />'
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 0 -ResultPath $path } | Should -Throw '*does not reconcile*'
    Set-Content -LiteralPath $path -Value '<test-results failures="0" errors="1" />'
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 0 -ResultPath $path } | Should -Throw '*does not reconcile*'
  }

  It 'accepts a fresh output directory and refuses stale XML or HTML before a new invocation' {
    $output = Join-Path $TestDrive 'fresh-output'
    Initialize-MaesterPipelineOutputFolder -Path $output | Should -BeExactly $output
    Set-Content -LiteralPath (Join-Path $output 'test-results.xml') '<test-results failures="0" errors="0" />'
    Set-Content -LiteralPath (Join-Path $output 'assessment.html') 'previous report'
    { Initialize-MaesterPipelineOutputFolder -Path $output } | Should -Throw '*empty, ordinary directory*'
    Get-Content -LiteralPath (Join-Path $output 'assessment.html') | Should -BeExactly 'previous report'
  }

  It 'keeps task failures fatal and publishes only the exact current NUnit path' {
    $template = Get-Content (Join-Path $PSScriptRoot '../pipelines/template-maester.yml') -Raw
    $template | Should -Not -Match 'powerShellIgnoreLASTEXITCODE|continueOnError'
    $template | Should -Match "testResultsFiles: 'test-results\.xml'"
    $template | Should -Match 'failTaskOnMissingResultsFile: true'
    $template | Should -Match 'failTaskOnFailureToPublishResults: true'
    $template | Should -Match "MaesterDiagnosticOutputReady: 'false'"
    [regex]::Matches($template, [regex]::Escape("condition: and(always(), eq(variables['MaesterDiagnosticOutputReady'], 'true'))")).Count |
      Should -Be 2
  }
}


Describe 'Verified report archive and latest' {
  It 'preserves the prior latest content when archive upload fails' {
    $source = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    $ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$null, [ref]$null)
    $block = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.IfStatementAst] -and
        $node.Extent.Text.StartsWith('if (-not [string]::IsNullOrWhiteSpace($StorageAccountName))') -and
        $node.Extent.Text.Contains('Set-AzStorageBlobContent')
    }, $true)
    $publishStorage = [scriptblock]::Create($block.Extent.Text)
    function New-AzStorageContext { param($StorageAccountName, [switch]$UseConnectedAccount) 'fixture-context' }
    function Set-AzStorageBlobContent {
      [CmdletBinding()]
      param($File, $Container, $Blob, $Context, [switch]$Force)
      if ($Container -eq 'archive') { throw 'synthetic archive write failed' }
      Copy-Item -LiteralPath $File -Destination $verifiedLatest -Force
    }

    $verifiedLatest = Join-Path $TestDrive 'existing-latest.html'
    $latestHtmlPath = Join-Path $TestDrive 'new-report.html'
    $archiveGzipPath = Join-Path $TestDrive 'new-report.html.gz'
    $StorageAccountName = 'privatefixture'
    Set-Content -LiteralPath $verifiedLatest 'last verified report'
    Set-Content -LiteralPath $latestHtmlPath 'new verified report'
    $useMaester300 = $false
    { & $publishStorage } | Should -Throw '*synthetic archive write failed*'
    Get-Content -LiteralPath $verifiedLatest | Should -BeExactly 'last verified report'
  }
}

Describe 'Maester 3.0 report publication boundaries' {
  BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    $script:reportEvidenceModule = Import-Module (Join-Path $root 'scripts/Maester.Assessment300.psm1') -Force -PassThru
    & $script:reportEvidenceModule {
      function script:Get-AzStorageContainer {
        [CmdletBinding()] param($Context, $Name)
        throw 'Unexpected storage container read.'
      }
      function script:Get-AzStorageBlobContent {
        [CmdletBinding()] param($Context, $Container, $Blob, $Destination, [switch]$Force)
        throw 'Unexpected storage content read.'
      }
    }
    $source = Join-Path $root 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    $ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$null, [ref]$null)
    $compress = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Compress-FileToGzip'
    }, $true)
    . ([scriptblock]::Create($compress.Extent.Text))
    $reportSelection = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.IfStatementAst] -and
        $node.Clauses.Count -eq 2 -and $node.Clauses[1].Item1.Extent.Text -ceq '$useMaester300' -and
        $node.Clauses[1].Item2.Extent.Text.Contains('Get-MaesterAssessmentEvidence')
    }, $true)
    $statements = $reportSelection.Parent.Statements
    $start = $statements.IndexOf($reportSelection)
    $end = $start
    while ($end -lt $statements.Count -and $statements[$end].Extent.Text -cne '$maester300OutputVerified = $useMaester300') { $end++ }
    if ($start -lt 0 -or $end -ge $statements.Count) { throw 'The actual runner report-to-publication block was not found.' }
    $script:publishAssessment = [scriptblock]::Create(($statements[$start..($end + 1)].Extent.Text -join [Environment]::NewLine))
    $script:reportFixtureModule = New-Module -ScriptBlock {
      function Export-MtTestResultXml { param($MaesterResults, $Path) }
    }
  }

  AfterAll { Remove-Module $script:reportEvidenceModule -Force }

  It 'binds the actual 3.0 caller to validated bytes when <Case>' -ForEach @(
    @{ Case = 'the files stay unchanged'; Expected = ''; Calls = 'write:archive,read:archive,write:latest,read:latest' }
    @{ Case = 'HTML drifts before compression'; Expected = 'assessment.reportStagingMismatch'; Calls = '' }
    @{ Case = 'the compressed file drifts during archive upload'; Expected = 'assessment.reportReadbackMismatch:archive'; Calls = 'write:archive,read:archive' }
    @{ Case = 'HTML drifts after archive readback'; Expected = 'assessment.reportStagingMismatch'; Calls = 'write:archive,read:archive' }
    @{ Case = 'gzip drifts after archive readback'; Expected = 'assessment.archiveStagingMismatch'; Calls = 'write:archive,read:archive' }
    @{ Case = 'raw engine drifts before staging'; Expected = 'assessment.artifactMismatch'; Calls = '' }
    @{ Case = 'staged JSON drifts after archive readback'; Expected = 'assessment.artifactMismatch'; Calls = 'write:archive,read:archive' }
    @{ Case = 'archive read is uncertain'; Expected = 'uncertain archive'; Calls = 'write:archive,read:archive' }
    @{ Case = 'latest write is uncertain'; Expected = 'uncertain latest'; Calls = 'write:archive,read:archive,write:latest' }
    @{ Case = 'latest read is uncertain'; Expected = 'uncertain latest'; Calls = 'write:archive,read:archive,write:latest,read:latest' }
    @{ Case = 'latest readback has different bytes'; Expected = 'assessment.reportReadbackMismatch:latest'; Calls = 'write:archive,read:archive,write:latest,read:latest' }
    @{ Case = 'the report artifact drifts after latest readback'; Expected = 'assessment.reportStagingMismatch'; Calls = 'write:archive,read:archive,write:latest,read:latest' }
    @{ Case = 'gzip drifts after latest readback'; Expected = 'assessment.archiveStagingMismatch'; Calls = 'write:archive,read:archive,write:latest,read:latest' }
    @{ Case = 'archive readback has different bytes'; Expected = 'assessment.reportReadbackMismatch:archive'; Calls = 'write:archive,read:archive' }
  ) {
    $outputFolder = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $latestHtmlPath = Join-Path $outputFolder 'latest.html'
    $originalHtmlPath = Join-Path $outputFolder 'assessment.html'
    $original = [Text.Encoding]::UTF8.GetBytes('<html>approved fixture</html>')
    $changed = [Text.Encoding]::UTF8.GetBytes('<html>changed fixture</html>')
    $originalDigest = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($original))
    [IO.File]::WriteAllBytes($originalHtmlPath, $original)
    $catalog300 = @()
    $engineSha256 = $originalDigest
    foreach ($name in 'assessment.json','assessment-junit.xml','pester-engine.xml') {
      [IO.File]::WriteAllBytes((Join-Path $outputFolder $name), $original)
    }
    if ($Case -ceq 'raw engine drifts before staging') { [IO.File]::WriteAllBytes((Join-Path $outputFolder 'pester-engine.xml'), $changed) }
    $global:Maester300ReportFixture = @{
      Staged = Join-Path $outputFolder 'verified/assessment.json'
      Case = $Case; Changed = $changed; Report = $originalHtmlPath; Latest = $latestHtmlPath; Archive = $null
      Calls = [Collections.Generic.List[string]]::new(); Blobs = @{ latest = [Text.Encoding]::UTF8.GetBytes('previous latest') }
    }
    $oldTf = $env:TF_BUILD
    $env:TF_BUILD = 'true'
    $EnableApprovedDrift = $false
    $useMaester300 = $true
    $includeWebAppBool = $false
    $StorageAccountName = 'isolated'
    $runId = [guid]::NewGuid().ToString('D')
    $TenantId = '11111111-1111-4111-8111-111111111111'
    $enabledWorkloads = @('Graph')
    $assessmentOutput = @(@{ Fixture = $true })
    $maesterModule = $script:reportFixtureModule
    $maester300OutputVerified = $false
    function Get-MaesterAssessmentEvidence {
      param($Output, $RunId, $OutputDirectory, $JunitPath, $ExpectedTenantIds, $EnabledWorkloads, $Catalog, [ref]$VerifiedReportBytes)
      $VerifiedReportBytes.Value = $original
      @{ Counts = @{ FailedCount = 0 }; RunId = $RunId; ReportSha256 = $originalDigest; JsonSha256 = $originalDigest; JunitSha256 = $originalDigest }
    }
    function Assert-Maester300PrivateAdoProject {
      if ($Case -ceq 'HTML drifts before compression') { [IO.File]::WriteAllBytes($latestHtmlPath, $changed) }
    }
    function New-AzStorageContext { param($StorageAccountName, [switch]$UseConnectedAccount) 'fixture-context' }
    function Set-AzStorageBlobContent {
      [CmdletBinding()]
      param($File, $Container, $Blob, $Context, [switch]$Force)
      $f = $global:Maester300ReportFixture
      $f.Calls.Add("write:$Container")
      if ($Container -ceq 'archive') {
        $f.Archive = $File
        if ($f.Case -ceq 'the compressed file drifts during archive upload') { [IO.File]::WriteAllBytes($File, $f.Changed) }
      }
      $f.Blobs[$Container] = [IO.File]::ReadAllBytes($File)
      if ($Container -ceq 'latest' -and $f.Case -ceq 'latest write is uncertain') { throw 'uncertain latest' }
    }
    Mock Get-AzStorageContainer -ModuleName Maester.Assessment300 { [pscustomobject]@{ PublicAccess = 'None' } }
    Mock Get-AzStorageBlobContent -ModuleName Maester.Assessment300 {
      $f = $global:Maester300ReportFixture
      $f.Calls.Add("read:$Container")
      if ($f.Case -ceq "$Container read is uncertain") { throw "uncertain $Container" }
      if ($Container -ceq 'archive' -and $f.Case -ceq 'staged JSON drifts after archive readback') { [IO.File]::WriteAllBytes($f.Staged, $f.Changed) }
      $bytes = if ($f.Case -ceq "$Container readback has different bytes") { $f.Changed } else { $f.Blobs[$Container] }
      [IO.File]::WriteAllBytes($Destination, $bytes)
      if ($Container -ceq 'archive') {
        if ($f.Case -ceq 'HTML drifts after archive readback') { [IO.File]::WriteAllBytes($f.Latest, $f.Changed) }
        if ($f.Case -ceq 'gzip drifts after archive readback') { [IO.File]::WriteAllBytes($f.Archive, $f.Changed) }
      } else {
        if ($f.Case -ceq 'the report artifact drifts after latest readback') { [IO.File]::WriteAllBytes($f.Report, $f.Changed) }
        if ($f.Case -ceq 'gzip drifts after latest readback') { [IO.File]::WriteAllBytes($f.Archive, $f.Changed) }
      }
    }
    try {
      if ($Expected) {
        { . $script:publishAssessment } | Should -Throw "*$Expected*"
        $maester300OutputVerified | Should -BeFalse
      } else {
        $messages = (. $script:publishAssessment 6>&1) -join [Environment]::NewLine
        $messages | Should -Match ([regex]::Escape("Maester300OutputDirectory;isReadOnly=true]$($artifact300.Directory)"))
        $messages | Should -Match ([regex]::Escape("Maester300RunId;isReadOnly=true]$runId"))
        $messages | Should -Match ([regex]::Escape("Maester300ManifestSha256;isReadOnly=true]$($artifact300.ManifestSha256)"))
        $messages | Should -Match 'Maester300OutputReady;isReadOnly=true\]true'
        $maester300OutputVerified | Should -BeTrue
        $f = $global:Maester300ReportFixture
        [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($f.Blobs.latest)) | Should -BeExactly $originalDigest
        $stream = [IO.MemoryStream]::new([byte[]]$f.Blobs.archive)
        $gzip = [IO.Compression.GZipStream]::new($stream, [IO.Compression.CompressionMode]::Decompress)
        $html = [IO.MemoryStream]::new()
        try {
          $gzip.CopyTo($html)
          [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($html.ToArray())) | Should -BeExactly $originalDigest
        } finally { $html.Dispose(); $gzip.Dispose(); $stream.Dispose() }
      }
      if ($Calls -notmatch 'write:latest') {
        [Text.Encoding]::UTF8.GetString($global:Maester300ReportFixture.Blobs.latest) | Should -BeExactly 'previous latest'
      }
      ($global:Maester300ReportFixture.Calls -join ',') | Should -BeExactly $Calls
    } finally {
      $env:TF_BUILD = $oldTf
      Remove-Variable Maester300ReportFixture -Scope Global
    }
  }
}

Describe 'Manual Maester 3.0 pipeline artifact handoff' {
  BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    $template = (Get-Content (Join-Path $root 'pipelines/template-maester.yml') -Raw).Replace([string][char]13, '')
    $steps = $template.Substring($template.LastIndexOf('if eq(parameters.maesterVersion')) -split '(?m)^    - '
    function Invoke-VerificationStep($Step, $Binding) {
      $body = [regex]::Match($Step, '(?s)^pwsh: \|\n(.*?)\n      name:').Groups[1].Value
      if (!$body) { throw 'Missing inline pipeline script.' }
      $old = @($env:MAESTER300OUTPUTDIRECTORY, $env:MAESTER300RUNID, $env:MAESTER300MANIFESTSHA256)
      Push-Location $root
      try {
        $env:MAESTER300OUTPUTDIRECTORY = $Binding.Directory
        $env:MAESTER300RUNID = $Binding.RunId
        $env:MAESTER300MANIFESTSHA256 = $Binding.ManifestSha256
        & ([scriptblock]::Create($body)) 6>&1
      } finally {
        $env:MAESTER300OUTPUTDIRECTORY, $env:MAESTER300RUNID, $env:MAESTER300MANIFESTSHA256 = $old
        Pop-Location
      }
    }
    Import-Module (Join-Path $root 'scripts/Maester.Assessment300.psm1') -Force
  }
  BeforeEach {
    $id = [guid]::NewGuid().ToString('D')
    $work = (New-Item -ItemType Directory -Path (Join-Path $TestDrive $id)).FullName
    $archive = "maester-report-20261223-123456-$id.html.gz"
    $digests = @{}
    foreach ($file in 'assessment.html','assessment.json','assessment-junit.xml','pester-engine.xml',$archive,'assessment.md') {
      $path = Join-Path $work $file
      [IO.File]::WriteAllText($path, "fixture $file")
      $digests[$file] = (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant()
    }
    Copy-Item (Join-Path $work 'assessment.html') (Join-Path $work 'latest.html')
    $ev = @{ RunId = $id; ReportSha256 = $digests['assessment.html']; JsonSha256 = $digests['assessment.json']; JunitSha256 = $digests['assessment-junit.xml'] }
    $files = @{ ArchivePath = Join-Path $work $archive; ArchiveSha256 = $digests[$archive] }
    $binding = New-Maester300Artifact -Evidence $ev -EngineSha256 $digests['pester-engine.xml'] -OutputDirectory $work -ReportFiles $files
  }
  It 'requires a successful adjacent verification for each publisher even on policy findings' {
    $steps.Count | Should -Be 5
    $steps[1] | Should -Match "name: VerifyReport\n      condition: and\(always\(\), eq\(variables\['Maester300OutputReady'\], 'true'\)\)"
    $steps[2] | Should -Match '^publish: \$\(Maester300OutputDirectory\)'
    $steps[3] | Should -Match 'name: VerifyEngine'
    $steps[4] | Should -Match '^task: PublishTestResults@2'
    $steps[4] | Should -Match 'searchFolder: ''\$\(Maester300OutputDirectory\)'''
    $steps[4] | Should -Match "testResultsFiles: 'pester-engine.xml'"
    foreach ($i in 2,3,4) {
      $check = if ($i -eq 4) { 'VerifyEngine' } else { 'VerifyReport' }
      $steps[$i] | Should -Match ([regex]::Escape("condition: and(always(), eq(variables['Maester300OutputReady'], 'true'), eq(variables['$check.verified'], 'true'))"))
    }
    Test-Path (Join-Path $binding.Directory 'assessment.md') | Should -BeFalse
    foreach ($i in 1,3) {
      (Invoke-VerificationStep $steps[$i] $binding).ToString() | Should -Match 'variable=verified;isOutput=true;isReadOnly=true\]true'
    }
  }
  It 'rejects late <Change> at both real verification steps' -ForEach @(
    'assessment.html','assessment.json','pester-engine.xml','assessment-junit.xml','latest.html','archive',
    'manifest.json','extra','nested','missing','wrong run','link'
  ).ForEach({ @{ Change = $_ } }) {
    $dir = $binding.Directory
    $report = Join-Path $dir 'assessment.html'
    switch ($Change) {
      'missing' { Remove-Item -LiteralPath $report }
      'wrong run' { $binding.RunId = [guid]::NewGuid().ToString('D') }
      'nested' { $null = New-Item -ItemType Directory -Path (Join-Path $dir 'extra') }
      'link' {
        Remove-Item -LiteralPath $report
        $null = New-Item -ItemType HardLink -Path $report -Target (Join-Path $work 'assessment.html')
      }
      'archive' { [IO.File]::AppendAllText((Join-Path $dir $archive), 'changed') }
      default { [IO.File]::AppendAllText((Join-Path $dir $Change), 'changed') }
    }
    foreach ($i in 1,3) {
      { Invoke-VerificationStep $steps[$i] $binding } | Should -Throw '*assessment.artifactMismatch*'
    }
  }
}
