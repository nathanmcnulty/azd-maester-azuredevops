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
    $runner = Join-Path $PSScriptRoot '../scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    $ast = [Management.Automation.Language.Parser]::ParseFile($runner, [ref]$null, [ref]$null)
    $initializer = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Initialize-MaesterPipelineOutputFolder'
    }, $true)
    . ([scriptblock]::Create($initializer.Extent.Text))
  }

  It 'accepts a fresh output directory and refuses stale XML or HTML before a new invocation' {
    $output = Join-Path $TestDrive 'fresh-output'
    Initialize-MaesterPipelineOutputFolder -Path $output | Should -BeExactly $output
    Set-Content -LiteralPath (Join-Path $output 'test-results.xml') '<test-results failures="0" errors="0" />'
    Set-Content -LiteralPath (Join-Path $output 'assessment.html') 'previous report'
    { Initialize-MaesterPipelineOutputFolder -Path $output } | Should -Throw '*empty, ordinary directory*'
    Get-Content -LiteralPath (Join-Path $output 'assessment.html') | Should -BeExactly 'previous report'
  }

  It 'keeps task failures fatal and publishes only the exact current JUnit path' {
    $template = Get-Content (Join-Path $PSScriptRoot '../pipelines/template-maester.yml') -Raw
    $template | Should -Not -Match 'powerShellIgnoreLASTEXITCODE|continueOnError'
    $template | Should -Match 'testResultsFormat: JUnit'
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
    { & $publishStorage } | Should -Throw '*synthetic archive write failed*'
    Get-Content -LiteralPath $verifiedLatest | Should -BeExactly 'last verified report'
  }
}
