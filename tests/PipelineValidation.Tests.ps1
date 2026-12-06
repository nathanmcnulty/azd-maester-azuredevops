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
    $script:records = @(
      ([pscustomobject]@{ type = 'Job'; name = 'MaesterRun'; state = 'completed'; result = 'failed' }),
      (New-TimelineTask 'Checkout' 'succeeded' ''),
      (New-TimelineTask 'Verify PowerShell baseline' 'succeeded' ''),
      (New-TimelineTask 'Run Maester' 'failed' 'https://logs/runner'),
      (New-TimelineTask 'Publish Maester Html Report' 'succeeded' ''),
      (New-TimelineTask 'Publish Pester Test Results' 'succeeded' 'https://logs/tests')
    )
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

Describe 'Maester 3.0.0 runner contract' {
  BeforeAll {
    $runnerPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    $runnerText = Get-Content -LiteralPath $runnerPath -Raw
    $tokens = $null; $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($runnerPath, [ref]$tokens, [ref]$parseErrors) | Out-Null
  }

  It 'parses cleanly and invokes Maester 3.0.0 with isolated catalog, JUnit, and deterministic HTML' {
    $parseErrors.Count | Should -Be 0
    $runnerText | Should -Match "OutputFormat\s*=\s*'JUnitXml'"
    $runnerText | Should -Match 'OutputHtmlFile\s*=\s*\$reportPath'
    $runnerText | Should -Match 'SkipPack\s*=\s*\$true'
    $runnerText | Should -Match 'DisableTelemetry\s*=\s*\$true'
    $runnerText | Should -Match 'SkipVersionCheck\s*=\s*\$true'
    $runnerText | Should -Match 'PassThru\s*=\s*\$true'
    $runnerText | Should -Match 'NonInteractive\s*=\s*\$true'
    $runnerText | Should -Match 'MAESTER_FOLDER_DRIFT'
    $runnerText | Should -Not -Match '-MailRecipient\s'
  }

  It 'runs the assessment evidence gate before report promotion, mail, or findings marker' {
    $gateIndex = $runnerText.IndexOf('Get-MaesterAssessmentEvidence')
    $storageIndex = $runnerText.IndexOf('Set-AzStorageBlobContent')
    $webAppIndex = $runnerText.IndexOf('Publish-AzWebApp')
    $mailIndex = $runnerText.IndexOf('Send-MtMail')
    $markerIndex = $runnerText.IndexOf('AZD_MAESTER_RESULT=FINDINGS')

    $gateIndex | Should -BeGreaterThan 0
    $storageIndex | Should -BeGreaterThan $gateIndex
    $webAppIndex | Should -BeGreaterThan $gateIndex
    $mailIndex | Should -BeGreaterThan $gateIndex
    $markerIndex | Should -BeGreaterThan $gateIndex
  }
}
