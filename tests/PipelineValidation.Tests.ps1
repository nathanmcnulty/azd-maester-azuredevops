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
      Tests = @([pscustomobject]@{ Result = 'Passed'; ErrorRecord = @() })
    }
    Set-Content -LiteralPath $path -Value '<test-results failures="0" errors="0" />'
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
    { Get-VerifiedMaesterFindingCount -Output @($assessment) -PesterExitCode 1 -ResultPath $path } | Should -Throw '*execution errors*'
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

  It 'keeps task failures fatal and publishes only the exact current JUnit path' {
    $template = Get-Content (Join-Path $PSScriptRoot '../pipelines/template-maester.yml') -Raw
    $template | Should -Not -Match 'powerShellIgnoreLASTEXITCODE|continueOnError'
    $template | Should -Match 'testResultsFormat: JUnit'
    $template | Should -Match '\$\(System.DefaultWorkingDirectory\)/test-results'
    $template | Should -Match "testResultsFiles: 'test-results\.xml'"
    $template | Should -Match 'failTaskOnMissingResultsFile: true'
    $template | Should -Match 'failTaskOnFailureToPublishResults: true'
  }
}
