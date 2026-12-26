#Requires -Version 7.6
Set-StrictMode -Version Latest

function Assert-Maester22EntitlementReads {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$TestsPath,
    [Parameter(Mandatory)][string]$MaesterModuleBase,
    [AllowNull()][AllowEmptyCollection()][object[]]$InvocationErrors
  )

  if (-not $InvocationErrors) { return }
  $suitePath = [IO.Path]::GetFullPath((Join-Path $TestsPath 'Maester/Entra'))
  $modulePath = [regex]::Escape((Join-Path $MaesterModuleBase 'Maester.psm1'))
  $suitePrefix = [regex]::Escape($suitePath + [IO.Path]::DirectorySeparatorChar)
  $pathOptions = if ($IsWindows) { '(?im)' } else { '(?m)' }
  $testName = 'Test-MtEntitlementManagement(?:ValidResourceRoles|DeletedGroups|InactivePolicies|OrphanedResources|ValidApprovers)'
  $wrapperFrame = "$pathOptions^at <ScriptBlock>, $suitePrefix(?<test>$testName)\.Tests\.ps1: line 3\r?$"
  $requestFrame = "$pathOptions^at (?:Invoke-MtGraphRequestCache|Invoke-MtGraphRequest), ${modulePath}: line \d+\r?$"
  $pagingFrame = "$pathOptions^at Complete-Result, ${modulePath}: line \d+\r?$"
  # These exact Maester 2.2.0 lines read a single object the test can report
  # as missing. A missing collection or continuation is incomplete evidence.
  $missingObjectLines = @{
    'Test-MtEntitlementManagementValidResourceRoles' = @(57939, 58018)
    'Test-MtEntitlementManagementDeletedGroups' = @(56733, 56786, 56793, 56854, 56860)
    'Test-MtEntitlementManagementValidApprovers' = @(57616, 57670)
  }

  foreach ($record in $InvocationErrors) {
    if ($record -isnot [Management.Automation.ErrorRecord] -or $record.ScriptStackTrace -cnotmatch $requestFrame) { continue }
    $wrapper = [regex]::Match($record.ScriptStackTrace, $wrapperFrame)
    if (-not $wrapper.Success) { continue }
    $test = $wrapper.Groups['test'].Value
    $exception = $record.Exception
    $status = if ($exception -is [Net.Http.HttpRequestException]) { $exception.StatusCode }
    if ($null -eq $status -and $exception.GetType().FullName -ceq 'Microsoft.Graph.PowerShell.Authentication.Helpers.HttpResponseException') {
      $status = $exception.Response?.StatusCode
    }
    if ($status -eq [Net.HttpStatusCode]::NotFound -and $missingObjectLines.ContainsKey($test) -and
        $record.ScriptStackTrace -cnotmatch $pagingFrame -and
        $record.ScriptStackTrace -cmatch "$pathOptions^at ${test}, ${modulePath}: line (?<line>\d+)\r?$" -and
        [int]$Matches.line -in $missingObjectLines[$test]) { continue }
    throw 'assessment.entitlementReadIncomplete'
  }
}

function Assert-MaesterAssessmentRequests {
  param([string]$TestsPath, [object[]]$InvocationErrors)

  # Match the request site in the verified private suite. The engine gate covers other discovery errors.
  $entraSuiteDirectory = [IO.Path]::GetFullPath((Join-Path $TestsPath 'Maester/Entra'))
  $regexOptions = if ($IsWindows) { '(?im)' } else { '(?m)' }
  $entraCallSite = $regexOptions + [regex]::Escape(", ${entraSuiteDirectory}$([IO.Path]::DirectorySeparatorChar)")
  $requestSite = $entraCallSite + 'Test-EntraRecommendations\.Tests\.ps1: line 13\r?$'
  if (@($InvocationErrors | Where-Object {
    $_ -is [Management.Automation.ErrorRecord] -and $_.ScriptStackTrace -cmatch $requestSite
  }).Count -gt 0) {
    throw 'Maester could not read the Entra recommendations during MT.1024 discovery.'
  }
  # Some entitlement controls catch denied reads and still emit ordinary-looking details.
  # Use the locked test call site and typed HTTP status, preserving actual not-found findings.
  $entitlementCallSite = $entraCallSite + 'Test-MtEntitlementManagement(?:DeletedGroups|InactivePolicies|OrphanedResources|ValidApprovers|ValidResourceRoles)\.Tests\.ps1: line 3\r?$'
  foreach ($requestError in $InvocationErrors) {
    if ($requestError -isnot [Management.Automation.ErrorRecord] -or $requestError.ScriptStackTrace -cnotmatch $entitlementCallSite) {
      continue
    }
    $exception = $requestError.Exception
    if ($exception -isnot [Net.Http.HttpRequestException]) { continue }
    $status = $exception.StatusCode
    if ($null -eq $status -and $exception.GetType().FullName -ceq 'Microsoft.Graph.PowerShell.Authentication.Helpers.HttpResponseException') {
      $status = $exception.Response?.StatusCode
    }
    if ($status -in [Net.HttpStatusCode]::Unauthorized, [Net.HttpStatusCode]::Forbidden) {
      throw 'A locked Maester entitlement control encountered an unauthorized or forbidden Graph read.'
    }
  }
  $maester = (Get-Command Invoke-Maester -ErrorAction SilentlyContinue)?.Module
  if ($maester -and $maester.Version -eq [version]'2.2.0') {
    Assert-Maester22EntitlementReads -TestsPath $TestsPath -MaesterModuleBase $maester.ModuleBase -InvocationErrors $InvocationErrors
  }
}

function Assert-MaesterAuthorizationSensitiveFinding {
  param([Parameter(Mandatory)]$Test)

  # These locked checks write policy details after evaluating the setting.
  # A failed Pester assertion alone cannot establish that the read completed.
  $testId = $test.PSObject.Properties['Id']?.Value
  if ($testId -is [string] -and $testId -cmatch '\AMT\.(?:1024(?:\.[A-Za-z0-9_.-]+)?|1070|110[6-9]|1110)\z') {
    $detail = $test.PSObject.Properties['ResultDetail']?.Value
    if ($detail -isnot [Collections.IDictionary] -or $detail['TestResult'] -isnot [string] -or
        [string]::IsNullOrWhiteSpace($detail['TestResult']) -or
        -not [string]::IsNullOrEmpty($detail['TestSkipped']) -or
        -not [string]::IsNullOrEmpty($detail['SkippedReason'])) {
      throw 'A Maester Failed row lacked completed policy evidence for an authorization-sensitive control.'
    }
  }
}

function Assert-MaesterPesterSuiteHealth {
  param([Parameter(Mandatory)][Xml.XmlElement]$Result)

  # Pester can report an execution failure on a suite without a test case.
  # Maester's structured result and converted JUnit can omit that failed suite.
  if ($Result.SelectSingleNode(".//test-suite[failure or @runstate='NotRunnable' or @result='Error'] | .//error")) {
    throw 'Pester reported a discovery or suite execution error.'
  }
}

function Get-MaesterHostedExclusions {
  param(
    [Parameter(Mandatory)][string]$CatalogPath,
    [bool]$IncludeAzure,
    [bool]$IncludeExchange,
    [bool]$IncludeTeams,
    [switch]$IncludeAdditionalGraphChecks
  )

  $catalog = Get-Content -LiteralPath $CatalogPath -Raw | ConvertFrom-Json -ErrorAction Stop
  if ($catalog.CatalogVersion -cne '3.0.0' -or !$catalog.Tests.Count) { throw 'assessment.catalogInvalid' }
  # Drift requires separately reviewed baseline data. Leave the general run on
  # Maester's built-in selection, including the host's enabled workloads.
  $excluded = @('MT.1060')
  if (-not $IncludeAdditionalGraphChecks) {
    $excluded += @('CIS.M365.5.3.2', 'CIS.M365.5.3.3') + (1238..1251 | ForEach-Object { "MT.$_" })
  }
  $disabledServices = @(
    if (-not $IncludeAzure) { 'Azure' }
    if (-not $IncludeExchange) { 'ExchangeOnline'; 'SecurityCompliance' }
    if (-not $IncludeTeams) { 'Teams' }
  )
  foreach ($test in $catalog.Tests) {
    if (@($test.Service | Where-Object { $_ -cin $disabledServices }).Count) {
      $excluded += $test.Id
      if ($test.InstanceSource) { $excluded += "$($test.Id).*" }
    }
  }
  $excluded | Sort-Object -Unique
}

function Invoke-MaesterHostedAssessment {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$OutputDirectory,
    [Parameter(Mandatory)][string]$JUnitPath,
    [bool]$IncludeAzure,
    [bool]$IncludeExchange,
    [bool]$IncludeTeams,
    [switch]$IncludeAdditionalGraphChecks,
    [string]$CatalogPath = (Join-Path (Get-Module Maester).ModuleBase 'Maester.TestCatalog.json')
  )

  $ErrorActionPreference = 'Stop'
  $coreIds = @('MT.1068', 'MT.1069')
  $excluded = @(Get-MaesterHostedExclusions -CatalogPath $CatalogPath -IncludeAzure $IncludeAzure `
    -IncludeExchange $IncludeExchange -IncludeTeams $IncludeTeams -IncludeAdditionalGraphChecks:$IncludeAdditionalGraphChecks)
  Write-Host "Maester 3.0 built-in assessment. Azure=$IncludeAzure, Exchange=$IncludeExchange, Teams=$IncludeTeams, additional Graph checks=$IncludeAdditionalGraphChecks."

  $output = Get-Item -LiteralPath $OutputDirectory -Force
  if ($output -isnot [IO.DirectoryInfo] -or $output.LinkType -or @(Get-ChildItem -LiteralPath $OutputDirectory -Force).Count) {
    throw 'assessment.outputDirectoryInvalid'
  }
  $OutputDirectory = $output.FullName
  $enginePath = Join-Path $OutputDirectory 'pester-engine.nunit3.xml'
  $testRoot = (New-Item -ItemType Directory -Path (Join-Path $OutputDirectory 'no-custom-tests')).FullName
  $parameters = @{
    Path = $testRoot
    Config = @{}
    ExcludeTestId = $excluded
    OutputFolder = $OutputDirectory
    OutputFolderFileName = 'assessment'
    PesterConfiguration = @{ TestResult = @{ Enabled = $true; OutputFormat = 'NUnit3'; OutputPath = $enginePath } }
    SkipGraphConnect = $true
    SkipPack = $true
    SkipVersionCheck = $true
    DisableTelemetry = $true
    NonInteractive = $true
    PassThru = $true
    ErrorAction = 'Continue'
  }
  $previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
  try {
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [Management.Automation.Language.NullString]::Value, 'Process')
    $run = @(Maester\Invoke-Maester @parameters 2>&1)
  } finally {
    $restoredDriftRoot = if ($null -eq $previousDriftRoot) { [Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoredDriftRoot, 'Process')
  }
  if ($run.Count -ne 1 -or $run[0] -is [Management.Automation.ErrorRecord]) { throw 'assessment.invocationErrors' }
  $result = $run[0]
  if ($result.CatalogVersion -cne '3.0.0' -or $result.SchemaVersion -cne '2.1' -or
      $result.EndOfJson -cne 'EndOfJson' -or $result.Selection.DryRun -ne $false) {
    throw 'assessment.resultInvalid'
  }

  # Native-only runs need no raw Pester file. Any Pester discovery must have
  # independent evidence rather than relying on Maester's converted JUnit.
  $rows = @($result.Tests)
  if (Test-Path -LiteralPath $enginePath) {
    $engine = [Xml.XmlDocument]::new()
    $engine.XmlResolver = $null
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $reader = [Xml.XmlReader]::Create($enginePath, $settings)
    try { $engine.Load($reader) } finally { $reader.Dispose() }
    if ($engine.DocumentElement.LocalName -cne 'test-run' -or
        $engine.SelectSingleNode("//test-suite[failure or @runstate='NotRunnable' or @result='Error'] | //error")) {
      throw 'assessment.pesterEngineFailure'
    }
  }
  $counts = [ordered]@{ TotalCount = $rows.Count }
  foreach ($state in 'Passed','Failed','Investigate','Skipped','NotRun','Error') {
    $key = $state + 'Count'
    $counts[$key] = @($rows | Where-Object Result -CEQ $state).Count
    if ($result.$key -ne $counts[$key]) { throw 'assessment.countMismatch' }
  }
  if ($result.TotalCount -ne $rows.Count -or $counts.ErrorCount -or
      ($counts.Values | Measure-Object -Sum).Sum -ne 2 * $rows.Count) {
    throw 'assessment.executionErrors'
  }
  $selectedRows = @($rows | Where-Object Result -CNE 'NotRun')
  if (@($selectedRows | Where-Object Format -CEQ 'Pester').Count -and
      -not (Test-Path -LiteralPath $enginePath -PathType Leaf)) {
    throw 'assessment.pesterEngineMissing'
  }
  $excludedMatchers = @($excluded | ForEach-Object { [WildcardPattern]::new($_, 'IgnoreCase') })
  foreach ($row in $selectedRows) {
    if ($row.Result -cin @('Passed', 'Failed', 'Investigate') -and $excludedMatchers.Where({ $_.IsMatch($row.Id) }, 'First').Count) {
      throw 'assessment.selectionMismatch'
    }
  }
  if (($counts.PassedCount + $counts.FailedCount + $counts.InvestigateCount) -le $coreIds.Count) {
    throw 'assessment.coverageIncomplete'
  }
  $core = [ordered]@{}
  foreach ($id in $coreIds) {
    $row = @($selectedRows | Where-Object Id -CEQ $id)
    if ($row.Count -ne 1 -or $row[0].Result -cnotin @('Passed', 'Failed')) { throw 'assessment.coreNotExecuted' }
    $core[$id] = $row[0].Result
  }

  $reportPath = Join-Path $OutputDirectory 'assessment.html'
  $file = Get-Item -LiteralPath $reportPath -Force
  if ($result.OutputFiles.OutputHtmlFile -cne $reportPath -or $file -isnot [IO.FileInfo] -or $file.LinkType -or !$file.Length) {
    throw 'assessment.reportOutputInvalid'
  }
  $null = & (Get-Module Maester) {
    param($Result, $Path)
    Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
  } $result $JUnitPath
  [pscustomobject]@{
    Result = $result
    ReportPath = $reportPath
    Evidence = [ordered]@{
      Outcome = 'Completed'; Counts = $counts; CoreCases = $core
      JunitErrors = 0; JunitTests = $selectedRows.Count
      ReportSha256 = (Get-FileHash -LiteralPath $reportPath).Hash.ToLowerInvariant()
      JunitSha256 = (Get-FileHash -LiteralPath $JUnitPath).Hash.ToLowerInvariant()
    }
  }
}

Export-ModuleMember -Function Get-MaesterHostedExclusions, Invoke-MaesterHostedAssessment, Assert-MaesterAssessmentRequests, Assert-MaesterAuthorizationSensitiveFinding, Assert-MaesterPesterSuiteHealth
