BeforeAll {
  $repoRoot = Split-Path $PSScriptRoot -Parent
  Import-Module (Join-Path $repoRoot 'scripts/PipelineValidation.Core.psm1') -Force
  Import-Module (Join-Path $repoRoot 'scripts/Maester.AssessmentEvidence.psm1') -Force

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

  It 'accepts a completed run whose sole task failures are recorded test findings matching receipt count' {
    $script:records = @(
      ([pscustomobject]@{ type = 'Job'; name = 'MaesterRun'; state = 'completed'; result = 'failed' }),
      (New-TimelineTask 'Checkout' 'succeeded' ''),
      (New-TimelineTask 'Verify PowerShell baseline' 'succeeded' ''),
      (New-TimelineTask 'Run Maester' 'failed' 'https://logs/runner'),
      (New-TimelineTask 'Publish Maester Html Report' 'succeeded' ''),
      (New-TimelineTask 'Publish Pester Test Results' 'succeeded' 'https://logs/tests')
    )
    $script:runnerLog = '2026-10-03 11:00:00 AZD_MAESTER_RESULT=FINDINGS;FAILED=3'
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 -ExpectedFailedCount 3 | Should -BeTrue
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 -ExpectedFailedCount 5 | Should -BeFalse
  }

  It 'rejects a report publication failure even when the Maester log has findings' {
    $script:records[3].result = 'failed'
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
  }

  It 'rejects a second unrelated failed task' {
    $script:records += New-TimelineTask 'Upload output' 'failed' ''
    Test-ExpectedMaesterFinding -Organization org -Project project -RunId 42 | Should -BeFalse
  }

  It 'rejects an unrelated test publisher failure' {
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

Describe 'Pipeline definition, build commit, receipt, artifact, and JUnit ingestion binding' {
  It 'binds pipeline definition to exact repository ID and YAML path' {
    $def = [pscustomobject]@{
      id            = 17
      configuration = [pscustomobject]@{
        type       = 'yaml'
        path       = '/azure-pipelines.yml'
        repository = [pscustomobject]@{ type = 'azureReposGit'; id = 'repo-guid-1' }
      }
    }
    Assert-PipelineDefinitionBinding -Definition $def -ExpectedPipelineId '17' -ExpectedRepositoryId 'repo-guid-1' -ExpectedYamlPath '/azure-pipelines.yml' | Should -BeTrue
    { Assert-PipelineDefinitionBinding -Definition $def -ExpectedPipelineId '17' -ExpectedRepositoryId 'other-repo' -ExpectedYamlPath '/azure-pipelines.yml' } | Should -Throw '*definitionRepositoryMismatch*'
    { Assert-PipelineDefinitionBinding -Definition $def -ExpectedPipelineId '17' -ExpectedRepositoryId 'repo-guid-1' -ExpectedYamlPath '/old-220.yml' } | Should -Throw '*definitionYamlPathMismatch*'
  }

  It 'binds build to exact generated commit SHA, repository, definition, and branch' {
    $commit = 'a' * 40
    $oldCommit = 'b' * 40
    $build = [pscustomobject]@{
      id            = 99
      definition    = [pscustomobject]@{ id = 17 }
      repository    = [pscustomobject]@{ id = 'repo-guid-1' }
      sourceVersion = $commit
      sourceBranch  = 'refs/heads/main'
    }
    $bound = Assert-PipelineBuildBinding -Build $build -ExpectedRunId '99' -ExpectedPipelineId '17' -ExpectedRepositoryId 'repo-guid-1' -ExpectedCommitSha $commit -ExpectedBranch 'main'
    $bound.SourceCommitSha | Should -Be $commit

    $queueBody = New-PipelineRunRequestBody -Branch 'main' -CommitSha $commit | ConvertFrom-Json
    $queueBody.resources.repositories.self.refName | Should -Be 'refs/heads/main'
    $queueBody.resources.repositories.self.version | Should -Be $commit
    { New-PipelineRunRequestBody -Branch 'main' -CommitSha 'not-a-sha' } | Should -Throw '*validation.invalidCommitSha*'

    { Assert-PipelineBuildBinding -Build $build -ExpectedRunId '99' -ExpectedPipelineId '17' -ExpectedRepositoryId 'repo-guid-1' -ExpectedCommitSha $oldCommit -ExpectedBranch 'main' } |
      Should -Throw '*validation.commitMismatch*'
  }

  It 'verifies ADO Test Management JUnit ingestion bound to exact build, resolves omitted zero counters via detailed results, and rejects None' {
    $runs = @([pscustomobject]@{
        id                 = 501
        state              = 'Completed'
        build              = [pscustomobject]@{ id = '99' }
        buildConfiguration = [pscustomobject]@{ id = 99; buildUri = 'vstfs:///Build/Build/99' }
        totalTests         = 42
        passedTests        = 39
        unanalyzedTests    = 3
        notApplicableTests = 0
        incompleteTests    = 0
      })
    $ing = Assert-BuildTestRunIngestion -TestRuns $runs -ExpectedBuildId '99' -ExpectedTotalTests 42 -ExpectedPassedTests 39 -ExpectedFailedTests 3 -ExpectedSkippedTests 0
    $ing.IngestedTotalTests | Should -Be 42
    $ing.IngestedPassedTests | Should -Be 39
    $ing.IngestedFailedTests | Should -Be 3

    # Reject missing runs, count mismatch, foreign build, and zero-expected vs reported failures
    { Assert-BuildTestRunIngestion -TestRuns @() -ExpectedBuildId '99' -ExpectedTotalTests 42 -ExpectedFailedTests 3 } | Should -Throw '*validation.junitNotIngested*'
    { Assert-BuildTestRunIngestion -TestRuns $runs -ExpectedBuildId '99' -ExpectedTotalTests 40 -ExpectedFailedTests 3 } | Should -Throw '*validation.junitCountMismatch*'
    { Assert-BuildTestRunIngestion -TestRuns $runs -ExpectedBuildId '100' -ExpectedTotalTests 42 -ExpectedFailedTests 3 } | Should -Throw '*validation.junitBuildMismatch*'
    { Assert-BuildTestRunIngestion -TestRuns $runs -ExpectedBuildId '99' -ExpectedTotalTests 42 -ExpectedPassedTests 42 -ExpectedFailedTests 0 } | Should -Throw '*validation.junitFailureCountMismatch*'

    # Omitted zero unanalyzedTests resolved via build-bound detailed test results
    $omittedZeroRun = @([pscustomobject]@{
        id                 = 502
        state              = 'Completed'
        build              = [pscustomobject]@{ id = '99' }
        buildConfiguration = [pscustomobject]@{ id = 99; buildUri = 'vstfs:///Build/Build/99' }
        totalTests         = 2
        passedTests        = 2
      })
    Test-BuildTestRunNeedsDetailedResults -TestRun $omittedZeroRun[0] | Should -BeTrue
    { Assert-BuildTestRunIngestion -TestRuns $omittedZeroRun -ExpectedBuildId '99' -ExpectedTotalTests 2 -ExpectedPassedTests 2 -ExpectedFailedTests 0 } |
      Should -Throw '*validation.junitOutcomeAmbiguous*'

    $detailedOk = @{
      '502' = @(
        [pscustomobject]@{ testRun = [pscustomobject]@{ id = '502' }; build = [pscustomobject]@{ id = '99' }; outcome = 'Passed' },
        [pscustomobject]@{ testRun = [pscustomobject]@{ id = '502' }; build = [pscustomobject]@{ id = '99' }; outcome = 'Passed' }
      )
    }
    $resolvedIng = Assert-BuildTestRunIngestion -TestRuns $omittedZeroRun -ExpectedBuildId '99' -ExpectedTotalTests 2 -ExpectedPassedTests 2 -ExpectedFailedTests 0 -TestResultsByRunId $detailedOk
    $resolvedIng.IngestedPassedTests | Should -Be 2
    $resolvedIng.IngestedFailedTests | Should -Be 0

    # Reject None outcome in BOTH runStatistics and detailed results (None is not a supported skip)
    $noneStatRun = @([pscustomobject]@{
        id            = 503
        state         = 'Completed'
        build         = [pscustomobject]@{ id = '99' }
        totalTests    = 2
        runStatistics = @(
          [pscustomobject]@{ outcome = 'Passed'; count = 1 },
          [pscustomobject]@{ outcome = 'None'; count = 1 }
        )
      })
    { Assert-BuildTestRunIngestion -TestRuns $noneStatRun -ExpectedBuildId '99' -ExpectedTotalTests 2 -ExpectedPassedTests 1 -ExpectedFailedTests 0 -ExpectedSkippedTests 1 } |
      Should -Throw '*validation.junitUnexpectedOutcome*'

    $detailedWithNone = @{
      '502' = @(
        [pscustomobject]@{ testRun = [pscustomobject]@{ id = '502' }; build = [pscustomobject]@{ id = '99' }; outcome = 'Passed' },
        [pscustomobject]@{ testRun = [pscustomobject]@{ id = '502' }; build = [pscustomobject]@{ id = '99' }; outcome = 'None' }
      )
    }
    { Assert-BuildTestRunIngestion -TestRuns $omittedZeroRun -ExpectedBuildId '99' -ExpectedTotalTests 2 -ExpectedPassedTests 1 -ExpectedFailedTests 0 -ExpectedSkippedTests 1 -TestResultsByRunId $detailedWithNone } |
      Should -Throw '*validation.junitUnexpectedOutcome*'

    # Regression: Passed + NotExecuted with explicit notApplicableTests = 0 must pass
    $notExecutedRun = @([pscustomobject]@{
        id                 = 504
        state              = 'Completed'
        build              = [pscustomobject]@{ id = '99' }
        totalTests         = 3
        passedTests        = 2
        unanalyzedTests    = 0
        notApplicableTests = 0
        runStatistics      = @(
          [pscustomobject]@{ outcome = 'Passed'; count = 2 },
          [pscustomobject]@{ outcome = 'NotExecuted'; count = 1 }
        )
      })
    $neIng = Assert-BuildTestRunIngestion -TestRuns $notExecutedRun -ExpectedBuildId '99' -ExpectedTotalTests 3 -ExpectedPassedTests 2 -ExpectedFailedTests 0 -ExpectedSkippedTests 1
    $neIng.IngestedPassedTests | Should -Be 2
    $neIng.IngestedSkippedTests | Should -Be 1

    # Explicit notApplicableTests = 1 when runStatistics has 0 NotApplicable must still fail
    $badNaRun = @([pscustomobject]@{
        id                 = 505
        state              = 'Completed'
        build              = [pscustomobject]@{ id = '99' }
        totalTests         = 3
        passedTests        = 2
        unanalyzedTests    = 0
        notApplicableTests = 1
        runStatistics      = @(
          [pscustomobject]@{ outcome = 'Passed'; count = 2 },
          [pscustomobject]@{ outcome = 'NotExecuted'; count = 1 }
        )
      })
    { Assert-BuildTestRunIngestion -TestRuns $badNaRun -ExpectedBuildId '99' -ExpectedTotalTests 3 -ExpectedPassedTests 2 -ExpectedFailedTests 0 -ExpectedSkippedTests 1 } |
      Should -Throw '*validation.junitOutcomeMismatch*'
  }

  It 'validates downloaded 3.0 receipt and exact staged artifact files (rejecting unaccepted files)' {
    $dir = Join-Path $TestDrive ("staged-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null

    $htmlBytes = [Text.Encoding]::UTF8.GetBytes('<html><body>verified</body></html>')
    $jsonBytes = [Text.Encoding]::UTF8.GetBytes('{"ok":true}')
    $junitBytes = [Text.Encoding]::UTF8.GetBytes('<testsuites tests="2" failures="0" skipped="0" />')
    $ms = [IO.MemoryStream]::new()
    $gz = [IO.Compression.GzipStream]::new($ms, [IO.Compression.CompressionMode]::Compress, $true)
    $gz.Write($htmlBytes, 0, $htmlBytes.Length); $gz.Dispose()
    $gzBytes = $ms.ToArray(); $ms.Dispose()

    $runId = '22222222-2222-4222-8222-222222222222'
    $archiveName = "maester-report-20261206-120000-$($runId.Replace('-','')).html.gz"
    $now = [datetimeoffset]::UtcNow
    $hash64 = 'a' * 64
    $receiptObj = [ordered]@{
      SchemaVersion   = 1
      Kind            = 'MaesterAzureDevOpsAssessment'
      BuildId         = '99'
      PipelineId      = '17'
      RepositoryId    = 'repo-guid-1'
      SourceCommitSha = ('c' * 40)
      TenantId        = '11111111-1111-4111-8111-111111111111'
      ClientId        = '33333333-3333-4333-8333-333333333333'
      SubscriptionId  = '44444444-4444-4444-8444-444444444444'
      StartedAt       = $now.AddSeconds(-10).ToString('o')
      CompletedAt     = $now.ToString('o')
      Source          = [ordered]@{ RunnerSha256 = $hash64; GateSha256 = $hash64; InstallerSha256 = $hash64; PackageLockSha256 = $hash64 }
      Runtime         = [ordered]@{
        PowerShell = '7.4.6'; DotNet = '8.0.10'; Edition = 'Core'; OS = 'Windows'; Architecture = 'X64'
        Modules    = [ordered]@{ Maester = '3.0.0'; Pester = '6.2.0'; 'Microsoft.Graph.Authentication' = '2.41.0' }
      }
      Permissions     = [ordered]@{ ReportSettingsWriteObserved = $false }
      Assessment      = [ordered]@{
        Outcome          = 'Completed'
        MaesterVersion   = '3.0.0'
        RunId            = $runId
        Counts           = [ordered]@{ PassedCount = 2; FailedCount = 0; ErrorCount = 0; InvestigateCount = 0; SkippedCount = 0; NotRunCount = 0; TotalCount = 2 }
        CoreCases        = [ordered]@{ 'MT.1068' = 'Passed'; 'MT.1069' = 'Passed' }
        Workloads        = [ordered]@{ Graph = [ordered]@{ ExecutedCount = 2; SampleControls = @('MT.1068', 'MT.1069') } }
        JunitTests       = 2; JunitFailures = 0; JunitSkipped = 0; JunitErrors = 0
        ReportSha256     = (Get-BytesSha256Hex -Bytes $htmlBytes)
        JsonSha256       = (Get-BytesSha256Hex -Bytes $jsonBytes)
        JunitSha256      = (Get-BytesSha256Hex -Bytes $junitBytes)
        ArchiveGzipSha256 = (Get-BytesSha256Hex -Bytes $gzBytes)
      }
      Publication     = [ordered]@{ Archive = 'Published'; ArchiveBlob = $archiveName; Latest = 'Published'; WebApp = 'Disabled'; Mail = 'Disabled' }
    }
    $receiptJson = $receiptObj | ConvertTo-Json -Depth 10
    $parsed = Assert-MaesterAdoValidationReceipt -Json $receiptJson -ExpectedBuildId '99' -ExpectedPipelineId '17' -ExpectedRepositoryId 'repo-guid-1' -ExpectedCommitSha ('c' * 40) -ExpectedWorkloads @('Graph') -NotBefore $now.AddMinutes(-1) -Now $now
    $parsed.Assessment.RunId | Should -Be $runId

    [IO.File]::WriteAllBytes((Join-Path $dir 'assessment.html'), $htmlBytes)
    [IO.File]::WriteAllBytes((Join-Path $dir 'latest.html'), $htmlBytes)
    [IO.File]::WriteAllBytes((Join-Path $dir 'assessment.json'), $jsonBytes)
    [IO.File]::WriteAllBytes((Join-Path $dir 'test-results.xml'), $junitBytes)
    [IO.File]::WriteAllBytes((Join-Path $dir $archiveName), $gzBytes)
    Set-Content -LiteralPath (Join-Path $dir 'assessment-evidence.json') -Value $receiptJson -Encoding utf8

    Assert-StagedArtifactContents -ArtifactDirectory $dir -Receipt $parsed | Should -BeTrue

    Set-Content -LiteralPath (Join-Path $dir 'unaccepted-extra.txt') -Value 'leak'
    { Assert-StagedArtifactContents -ArtifactDirectory $dir -Receipt $parsed } | Should -Throw '*validation.artifactFileSetMismatch*'
  }
}

Describe 'Maester 3.0.0 runner and pipeline contract' {
  BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $runnerPath = Join-Path $repoRoot 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    $templatePath = Join-Path $repoRoot 'pipelines/template-maester.yml'
    $runnerText = Get-Content -LiteralPath $runnerPath -Raw
    $templateText = Get-Content -LiteralPath $templatePath -Raw
    $tokens = $null; $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($runnerPath, [ref]$tokens, [ref]$parseErrors) | Out-Null
  }

  It 'parses cleanly, binds IncludeAzure/workloads, enforces fail-closed workload auth, and stages only accepted files' {
    $parseErrors.Count | Should -Be 0
    $runnerText | Should -Match "OutputFormat\s*=\s*'JUnitXml'"
    $runnerText | Should -Match 'IncludeAzure'
    $runnerText | Should -Match 'Get-Maester300ExcludedTestIdsForDisabledWorkloads'
    $runnerText | Should -Match 'SkipPack\s*=\s*\$true'
    $runnerText | Should -Match 'DisableTelemetry\s*=\s*\$true'
    $runnerText | Should -Match 'SkipVersionCheck\s*=\s*\$true'
    $runnerText | Should -Match 'PassThru\s*=\s*\$true'
    $runnerText | Should -Match 'NonInteractive\s*=\s*\$true'
    $runnerText | Should -Match 'MAESTER_FOLDER_DRIFT'
    $runnerText | Should -Match 'Assert-PrivateStorageContainer'
    $runnerText | Should -Match 'Send-Maester300Mail'
    $runnerText | Should -Not -Match 'Send-MtMail\s'
    $runnerText | Should -Not -Match 'Exchange-related tests may be skipped'
    $runnerText | Should -Not -Match 'Compliance-related tests may be skipped'
    $runnerText | Should -Not -Match 'Teams-related tests may be skipped'

    $validatorText = Get-Content -LiteralPath (Join-Path $repoRoot 'scripts/Invoke-PipelineValidation.ps1') -Raw
    $validatorText | Should -Match '_apis/test/runs\?buildUri='
    $validatorText | Should -Not -Match '_apis/test/runs\?buildIds='
    $validatorText | Should -Match 'New-PipelineRunRequestBody'
    $evidenceModuleText = Get-Content -LiteralPath (Join-Path $repoRoot 'scripts/Maester.AssessmentEvidence.psm1') -Raw
    $evidenceModuleText | Should -Not -Match '-DateKind'

    # Project privacy verified at publication, staging before storage, archive content verified before latest
    $privacyIdx = $runnerText.IndexOf('Assert-PrivateAdoProjectAtPublication')
    $stageIdx = $runnerText.IndexOf('[IO.File]::WriteAllBytes($stagedReportPath')
    $archiveUploadIdx = $runnerText.IndexOf("Set-AzStorageBlobContent -File `$tempArchiveGzipPath -Container 'archive'")
    $archiveVerifyIdx = $runnerText.IndexOf("Get-AzStorageBlobContent -Container 'archive'")
    $latestUploadIdx = $runnerText.IndexOf("Set-AzStorageBlobContent -File `$tempLatestHtmlPath -Container 'latest'")
    $privacyIdx | Should -BeGreaterThan 0
    $stageIdx | Should -BeGreaterThan $privacyIdx
    $archiveUploadIdx | Should -BeGreaterThan $stageIdx
    $archiveVerifyIdx | Should -BeGreaterThan $archiveUploadIdx
    $latestUploadIdx | Should -BeGreaterThan $archiveVerifyIdx

    # Gate runs before storage, webapp, mail, staging variable, and findings marker
    $gateIndex = $runnerText.IndexOf('Get-MaesterAssessmentEvidence')
    $storageIndex = $runnerText.IndexOf('Set-AzStorageBlobContent')
    $webAppIndex = $runnerText.IndexOf('Publish-AzWebApp')
    $mailIndex = $runnerText.IndexOf('Send-Maester300Mail')
    $acceptVarIndex = $runnerText.IndexOf('MAESTER_EVIDENCE_ACCEPTED]true')
    $markerIndex = $runnerText.IndexOf('AZD_MAESTER_RESULT=FINDINGS')

    $gateIndex | Should -BeGreaterThan 0
    $storageIndex | Should -BeGreaterThan $gateIndex
    $webAppIndex | Should -BeGreaterThan $gateIndex
    $mailIndex | Should -BeGreaterThan $gateIndex
    $acceptVarIndex | Should -BeGreaterThan $mailIndex
    $markerIndex | Should -BeGreaterThan $acceptVarIndex

    # Pipeline YAML maps SYSTEM_ACCESSTOKEN, gates both publishers on MAESTER_EVIDENCE_ACCEPTED, and publishes published-results only
    $templateText | Should -Match 'SYSTEM_ACCESSTOKEN:\s*\$\(System\.AccessToken\)'
    $templateText | Should -Match "MAESTER_EVIDENCE_ACCEPTED:\s*'false'"
    $templateText | Should -Match 'publish:\s*\$\(System\.DefaultWorkingDirectory\)/published-results'
    $templateText | Should -Match "testResultsFiles:\s*'published-results/test-results\.xml'"
    $templateText | Should -Match "eq\(variables\['MAESTER_EVIDENCE_ACCEPTED'\],\s*'true'\)"
    $templateText | Should -Not -Match 'condition:\s*always\(\)'
  }
}
