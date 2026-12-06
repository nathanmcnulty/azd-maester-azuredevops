#Requires -Version 7.4
Set-StrictMode -Version Latest

# Deliberately separate framework health from policy compliance. These are two
# unconditional native Entra core controls in the locked Maester 3.0.0 catalog
# that require only Policy.Read.All (Minimal profile), not a full coverage claim.
$script:CoreCases = [ordered]@{
  'MT.1068' = 'tests/maester/entra/Test.MT.1068.ps1'
  'MT.1069' = 'tests/maester/entra/Test.MT.1069.ps1'
}

function Get-EvidenceCount {
  param($Value)
  if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string] -or
      $Value -isnot [ValueType] -or $Value -lt 0 -or $Value -gt [int]::MaxValue -or
      [decimal]$Value -ne [math]::Truncate([decimal]$Value)) {
    throw 'assessment.invalidCount'
  }
  [int]$Value
}

function Get-MaesterEvidenceSource {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$ScriptsRoot,
    [Parameter(Mandatory)][string]$LockPath
  )

  [ordered]@{
    RunnerSha256      = (Get-FileHash -LiteralPath (Join-Path $ScriptsRoot 'Invoke-MaesterAzureDevOpsRun.ps1') -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    GateSha256        = (Get-FileHash -LiteralPath (Join-Path $ScriptsRoot 'Maester.AssessmentEvidence.psm1') -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    InstallerSha256   = (Get-FileHash -LiteralPath (Join-Path $ScriptsRoot 'Install-LockedModules.ps1') -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    PackageLockSha256 = (Get-FileHash -LiteralPath $LockPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
  }
}

function Get-MaesterAssessmentEvidence {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Output,
    [Parameter(Mandatory)][string]$JunitPath,
    [Parameter(Mandatory)][string]$ReportPath
  )

  $ErrorActionPreference = 'Stop'

  # Ignore incidental success-stream strings, but never select one of multiple
  # result objects. Never infer health from HTML or JUnit alone.
  $results = @($Output | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Tests'] })
  if ($results.Count -ne 1) { throw 'assessment.resultMissingOrAmbiguous' }
  $result = $results[0]

  if (-not $result.PSObject.Properties['EndOfJson'] -or
      $result.EndOfJson -isnot [string] -or $result.EndOfJson -cne 'EndOfJson' -or
      -not $result.PSObject.Properties['CurrentVersion'] -or
      ($result.CurrentVersion -isnot [string] -and $result.CurrentVersion -isnot [version]) -or
      [string]$result.CurrentVersion -cne '3.0.0') {
    throw 'assessment.resultInvalid'
  }

  $tests = @($result.Tests)
  foreach ($test in $tests) {
    if ($null -eq $test -or -not $test.PSObject.Properties['Result'] -or $test.Result -isnot [string]) {
      throw 'assessment.resultInvalid'
    }
  }

  $counts = [ordered]@{}
  foreach ($state in 'Passed', 'Failed', 'Error', 'Investigate', 'Skipped', 'NotRun') {
    $name = $state + 'Count'
    if (-not $result.PSObject.Properties[$name]) { throw 'assessment.countMismatch' }
    $counts[$name] = Get-EvidenceCount $result.$name
    if ($counts[$name] -ne @($tests | Where-Object Result -CEQ $state).Count) {
      throw 'assessment.countMismatch'
    }
  }
  if (-not $result.PSObject.Properties['TotalCount']) { throw 'assessment.countMismatch' }
  $counts.TotalCount = Get-EvidenceCount $result.TotalCount
  $sum = 0L
  foreach ($state in 'Passed', 'Failed', 'Error', 'Investigate', 'Skipped', 'NotRun') {
    $sum += $counts[$state + 'Count']
  }
  if ($sum -ne $counts.TotalCount -or $tests.Count -ne $counts.TotalCount -or $sum -eq 0) {
    throw 'assessment.countMismatch'
  }

  # In Maester 3.0.0, native runtime/permission exceptions produce typed Error
  # rows that are projected as JUnit <skipped>. Fail here before trusting JUnit
  # or promoting reports.
  if ($counts.ErrorCount -ne 0) { throw 'assessment.maesterErrors' }

  foreach ($test in $tests) {
    if (-not $test.PSObject.Properties['ErrorRecord']) { throw 'assessment.errorRecordsMissing' }
    $records = @($test.ErrorRecord | Where-Object { $null -ne $_ })
    $format = if ($test.PSObject.Properties['Format'] -and $null -ne $test.Format) { [string]$test.Format } else { '' }
    if ($format -ceq 'Native') {
      # Native Maester 3.0.0 checks return boolean false for policy findings
      # (empty ErrorRecord) and classify exceptions as Result='Error'.
      if ($records.Count -ne 0) { throw 'assessment.unclassifiedFailure' }
    }
    else {
      $allowed = switch ($test.Result) {
        'Failed' { @('PesterAssertionFailed') }
        'Skipped' { @('PesterTestSkipped') }
        'Investigate' { @('PesterAssertionFailed', 'PesterTestSkipped', 'PesterTestInconclusive') }
        default { @() }
      }
      if ($test.Result -ceq 'Failed' -and $records.Count -eq 0) {
        throw 'assessment.unclassifiedFailure'
      }
      foreach ($record in $records) {
        if (-not $record.PSObject.Properties['FullyQualifiedErrorId'] -or
            $record.FullyQualifiedErrorId -isnot [string] -or
            $record.FullyQualifiedErrorId -cnotin $allowed) {
          throw 'assessment.unclassifiedFailure'
        }
      }
    }
  }

  $core = [ordered]@{}
  foreach ($id in $script:CoreCases.Keys) {
    $matches = @($tests | Where-Object { $_.PSObject.Properties['Id'] -and $_.Id -ceq $id })
    $expectedFile = $script:CoreCases[$id]
    if ($matches.Count -ne 1) { throw 'assessment.coreNotExecuted' }
    $row = $matches[0]
    $rowSource = if ($row.PSObject.Properties['Source']) { [string]$row.Source } else { '' }
    $rowFormat = if ($row.PSObject.Properties['Format']) { [string]$row.Format } else { '' }
    $rowFile = if ($row.PSObject.Properties['ScriptBlockFile']) { ([string]$row.ScriptBlockFile).Replace('\', '/') } else { '' }
    if ($row.Result -cnotin @('Passed', 'Failed') -or
        $rowSource -cne 'Maester' -or
        $rowFormat -cne 'Native' -or
        $rowFile -cne $expectedFile) {
      throw 'assessment.coreNotExecuted'
    }
    $core[$id] = $row.Result
  }

  if (-not (Test-Path -LiteralPath $JunitPath -PathType Leaf)) {
    throw 'assessment.junitInvalid'
  }

  $reader = $null
  $junit = @{}
  try {
    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersFromEntities = 0
    $reader = [System.Xml.XmlReader]::Create($JunitPath, $settings)
    $doc = [System.Xml.XmlDocument]::new()
    $doc.XmlResolver = $null
    $doc.Load($reader)
    $root = $doc.DocumentElement
    if ($null -eq $root -or $root.LocalName -cne 'testsuites') {
      throw 'assessment.junitInvalid'
    }
    foreach ($name in 'tests', 'failures', 'skipped') {
      $n = 0
      if (-not $root.HasAttribute($name) -or
          $root.GetAttribute($name) -cnotmatch '^(0|[1-9][0-9]*)\z' -or
          -not [int]::TryParse($root.GetAttribute($name), [ref]$n)) {
        throw 'assessment.junitInvalid'
      }
      $junit[$name] = $n
    }
    if ($root.HasAttribute('errors')) {
      $errCount = 0
      if ($root.GetAttribute('errors') -cnotmatch '^(0|[1-9][0-9]*)\z' -or
          -not [int]::TryParse($root.GetAttribute('errors'), [ref]$errCount)) {
        throw 'assessment.junitInvalid'
      }
      $junit['errors'] = $errCount
    }
    else {
      $junit['errors'] = 0
    }
  }
  catch {
    throw 'assessment.junitInvalid'
  }
  finally {
    if ($null -ne $reader) { $reader.Dispose() }
  }

  if ($junit.errors -ne 0) { throw 'assessment.junitErrors' }

  # Maester 3.0.0 omits NotRun rows from JUnit and projects Passed/Failed/
  # Skipped/Investigate into tests, failures, and skipped.
  $expectedJunitTests = $counts.TotalCount - $counts.NotRunCount
  if ($junit.tests -ne $expectedJunitTests -or
      $junit.failures -lt $counts.FailedCount -or
      $junit.failures -gt ($counts.FailedCount + $counts.InvestigateCount) -or
      $junit.skipped -lt $counts.SkippedCount -or
      $junit.skipped -gt ($counts.SkippedCount + $counts.InvestigateCount) -or
      (($junit.failures - $counts.FailedCount) + ($junit.skipped - $counts.SkippedCount)) -gt $counts.InvestigateCount -or
      ($junit.failures + $junit.skipped) -gt $junit.tests) {
    throw 'assessment.junitCountMismatch'
  }

  if (-not $result.PSObject.Properties['OutputFiles'] -or
      $null -eq $result.OutputFiles -or
      -not $result.OutputFiles.PSObject.Properties['OutputHtmlFile'] -or
      [string]::IsNullOrWhiteSpace([string]$result.OutputFiles.OutputHtmlFile) -or
      [System.IO.Path]::GetFullPath([string]$result.OutputFiles.OutputHtmlFile) -cne [System.IO.Path]::GetFullPath($ReportPath)) {
    throw 'assessment.reportMismatch'
  }
  if (-not (Test-Path -LiteralPath $ReportPath -PathType Leaf) -or (Get-Item -LiteralPath $ReportPath).Length -le 0) {
    throw 'assessment.reportMissing'
  }

  [ordered]@{
    Outcome        = 'Completed'
    MaesterVersion = '3.0.0'
    Counts         = $counts
    CoreCases      = $core
    JunitTests     = $junit.tests
    JunitFailures  = $junit.failures
    JunitSkipped   = $junit.skipped
    JunitErrors    = $junit.errors
    ReportSha256   = (Get-FileHash -LiteralPath $ReportPath -Algorithm SHA256).Hash.ToLowerInvariant()
    JunitSha256    = (Get-FileHash -LiteralPath $JunitPath -Algorithm SHA256).Hash.ToLowerInvariant()
  }
}

# Verify least-privilege capabilities from the connected Graph SDK context.
# An absent context is a blocker rather than evidence that a scope is absent.
function Get-MaesterRuntimeCapabilities {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowNull()]$Context,
    [bool]$IncludeMailSend = $false,
    [bool]$IncludeReportSettingsWrite = $false
  )

  if ($null -eq $Context -or -not $Context.PSObject.Properties['Scopes'] -or
      @($Context.Scopes).Count -eq 0) {
    throw 'assessment.capabilityEvidenceUnavailable'
  }

  foreach ($scope in @($Context.Scopes)) {
    if ($scope -isnot [string] -or [string]::IsNullOrWhiteSpace($scope)) {
      throw 'assessment.capabilityEvidenceUnavailable'
    }
  }

  $hasMailSend = 'Mail.Send' -in $Context.Scopes
  $hasReportSettingsWrite = 'ReportSettings.ReadWrite.All' -in $Context.Scopes

  if ($hasReportSettingsWrite -and -not $IncludeReportSettingsWrite) {
    throw 'assessment.reportSettingsWriteRequiresExplicitOptIn'
  }
  if ($IncludeMailSend -and -not $hasMailSend) {
    throw 'assessment.mailSendCapabilityMissing'
  }
  if ($IncludeReportSettingsWrite -and -not $hasReportSettingsWrite) {
    throw 'assessment.reportSettingsWriteCapabilityMissing'
  }

  [ordered]@{
    ScopeEvidence               = 'ConnectedGraphSdkContext'
    ObservedScopeCount          = @($Context.Scopes | Sort-Object -Unique).Count
    MailSendEnabled             = $IncludeMailSend
    MailSendObserved            = $hasMailSend
    ReportSettingsWriteEnabled  = $IncludeReportSettingsWrite
    ReportSettingsWriteObserved = $hasReportSettingsWrite
    Coverage                    = 'Partial; connected scopes and healthy execution are not complete workload coverage'
  }
}

Export-ModuleMember -Function Get-MaesterEvidenceSource, Get-MaesterAssessmentEvidence, Get-MaesterRuntimeCapabilities
