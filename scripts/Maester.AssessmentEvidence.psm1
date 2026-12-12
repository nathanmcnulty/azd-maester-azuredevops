#Requires -Version 7.4
Set-StrictMode -Version Latest

# Deliberately separate framework health from policy compliance. These are two
# unconditional native Entra core controls in the locked Maester 3.0.0 catalog
# that require only Policy.Read.All (Minimal profile), not a full coverage claim.
$script:CoreCases = [ordered]@{
  'MT.1068' = 'tests/maester/entra/Test.MT.1068.ps1'
  'MT.1069' = 'tests/maester/entra/Test.MT.1069.ps1'
}

$script:Maester300ReportTemplateSha256 = '7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22'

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

function Get-Maester300CatalogTests {
  param($Catalog)

  if ($null -ne $Catalog) {
    if ($Catalog -is [array]) { return $Catalog }
    if ($Catalog.PSObject.Properties['Tests']) { return @($Catalog.Tests) }
    throw 'assessment.v3.invalidCatalog'
  }
  $maester = Get-Module -Name Maester
  if (@($maester).Count -ne 1 -or $maester.Version -ne [version]'3.0.0') {
    throw 'assessment.v3.invalidModule'
  }
  $catalogPath = Join-Path $maester.ModuleBase 'Maester.TestCatalog.json'
  if (-not (Test-Path -LiteralPath $catalogPath -PathType Leaf)) {
    throw 'assessment.v3.missingCatalog'
  }
  $parsed = Get-Content -LiteralPath $catalogPath -Raw -ErrorAction Stop | ConvertFrom-Json
  if ($null -eq $parsed -or -not $parsed.PSObject.Properties['Tests']) {
    throw 'assessment.v3.invalidCatalog'
  }
  return @($parsed.Tests)
}

function Get-Maester300ExcludedTestIdsForDisabledWorkloads {
  [CmdletBinding()]
  param(
    [bool]$IncludeExchange = $false,
    [bool]$IncludeTeams = $false,
    [bool]$IncludeAzure = $false,
    $Catalog = $null
  )

  $excluded = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  # Always isolate drift by default on the normal ADO promotion path.
  $null = $excluded.Add('MT.1060')

  $disabledServices = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  if (-not $IncludeExchange) {
    $null = $disabledServices.Add('ExchangeOnline')
    $null = $disabledServices.Add('SecurityCompliance')
  }
  if (-not $IncludeTeams) {
    $null = $disabledServices.Add('Teams')
  }
  if (-not $IncludeAzure) {
    $null = $disabledServices.Add('Azure')
  }

  if ($disabledServices.Count -gt 0) {
    $catalogTests = Get-Maester300CatalogTests -Catalog $Catalog
    foreach ($entry in $catalogTests) {
      if ($null -eq $entry -or -not $entry.PSObject.Properties['Id'] -or [string]::IsNullOrWhiteSpace([string]$entry.Id)) {
        continue
      }
      $services = @($entry.Service | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
      foreach ($svc in $services) {
        if ($disabledServices.Contains([string]$svc)) {
          $null = $excluded.Add([string]$entry.Id)
          break
        }
      }
    }
  }

  return @($excluded | Sort-Object)
}

function Assert-RegularArtifactBytes {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$ExpectedSha256Hex,
    [Parameter(Mandatory)][string]$FailureCode
  )

  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw $FailureCode
  }
  $file = Get-Item -LiteralPath $Path -ErrorAction Stop
  if ($file -isnot [IO.FileInfo] -or $file.LinkType -or $file.Length -le 0) {
    throw 'assessment.v3.invalidReportFile'
  }
  $bytes = [IO.File]::ReadAllBytes($Path)
  $actualHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
  if (-not [StringComparer]::OrdinalIgnoreCase.Equals($actualHash, $ExpectedSha256Hex)) {
    throw $FailureCode
  }
  return [pscustomobject]@{
    Bytes  = $bytes
    Sha256 = $actualHash.ToLowerInvariant()
  }
}

function Get-MaesterAssessmentEvidence {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Output,
    [Parameter(Mandatory)][string]$RunId,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [Parameter(Mandatory)][string]$JunitPath,
    [string[]]$ExpectedTenantIds = @(),
    [string[]]$EnabledWorkloads = @('Graph'),
    $Catalog = $null,
    [ref]$VerifiedReportBytes,
    [ref]$VerifiedJsonBytes,
    [ref]$VerifiedJunitBytes
  )

  $ErrorActionPreference = 'Stop'

  $equals = [StringComparer]::Ordinal
  $objectType = [System.Management.Automation.PSCustomObject]

  if ($null -eq $Output -or $Output.Count -ne 1 -or $Output[0] -is [Management.Automation.ErrorRecord]) {
    throw 'assessment.resultMissingOrAmbiguous'
  }
  $result = $Output[0]

  if ($null -eq $result -or $result.GetType() -ne $objectType) {
    throw 'assessment.resultInvalid'
  }
  $selectionProp = $result.PSObject.Properties['Selection']
  $runMetaProp = $result.PSObject.Properties['RunMetadata']
  $testsProp = $result.PSObject.Properties['Tests']
  if (-not $selectionProp -or $null -eq $selectionProp.Value -or $selectionProp.Value.GetType() -ne $objectType -or
      -not $runMetaProp -or $null -eq $runMetaProp.Value -or $runMetaProp.Value.GetType() -ne $objectType -or
      -not $testsProp -or $testsProp.Value -isnot [array] -or $testsProp.Value.Rank -ne 1) {
    throw 'assessment.resultInvalid'
  }

  $selection = $selectionProp.Value
  $runMeta = $runMetaProp.Value
  $tests = $testsProp.Value

  foreach ($field in 'SchemaVersion', 'CatalogVersion', 'EndOfJson', 'Result', 'TenantId') {
    $prop = $result.PSObject.Properties[$field]
    if (-not $prop -or $prop.Value -isnot [string]) {
      throw 'assessment.resultInvalid'
    }
  }
  if (-not $result.PSObject.Properties['CurrentVersion'] -or
      ($result.CurrentVersion -isnot [string] -and $result.CurrentVersion -isnot [version]) -or
      [string]$result.CurrentVersion -cne '3.0.0' -or
      -not $equals.Equals($result.SchemaVersion, '2.1') -or
      -not $equals.Equals($result.CatalogVersion, '3.0.0') -or
      -not $equals.Equals($result.EndOfJson, 'EndOfJson') -or
      (-not $equals.Equals($result.Result, 'Passed') -and -not $equals.Equals($result.Result, 'Failed')) -or
      -not $selection.PSObject.Properties['DryRun'] -or $selection.DryRun -isnot [bool] -or $selection.DryRun -or
      -not $result.PSObject.Properties['ExecutedAt'] -or $result.ExecutedAt -isnot [datetime]) {
    throw 'assessment.resultInvalid'
  }

  $runGuid = [guid]::Empty
  $runIdProp = $runMeta.PSObject.Properties['RunId']
  $actualRunId = if ($runIdProp) { $runIdProp.Value } else { $null }
  if ($actualRunId -isnot [string] -or $actualRunId.Length -ne 36 -or
      -not [guid]::TryParseExact($actualRunId, 'D', [ref]$runGuid) -or $runGuid -eq [guid]::Empty -or
      -not $equals.Equals($actualRunId, $RunId)) {
    throw 'assessment.runIdMismatch'
  }

  $tenantGuid = [guid]::Empty
  $hasTenant = $result.TenantId.Length -eq 36 -and
    [guid]::TryParseExact($result.TenantId, 'D', [ref]$tenantGuid) -and $tenantGuid -ne [guid]::Empty
  if (-not $hasTenant -and -not $equals.Equals($result.TenantId, 'TenantId (not connected to Graph)')) {
    throw 'assessment.invalidTenant'
  }
  $contextTenantIds = foreach ($name in 'MgContext', 'TenantContext') {
    $context = $result.PSObject.Properties[$name]
    if ($context -and $null -ne $context.Value) {
      $idProperty = $context.Value.PSObject.Properties['TenantId']
      if ($context.Value.GetType() -ne $objectType -or -not $idProperty) {
        throw 'assessment.invalidTenant'
      }
      , $idProperty.Value
    }
  }
  foreach ($id in @($ExpectedTenantIds) + @($contextTenantIds)) {
    if ($null -eq $id -or $equals.Equals($id, '')) { continue }
    $expectedGuid = [guid]::Empty
    if (-not $hasTenant -or $id -isnot [string] -or $id.Length -ne 36 -or
        -not [guid]::TryParseExact($id, 'D', [ref]$expectedGuid) -or $expectedGuid -ne $tenantGuid) {
      throw 'assessment.tenantMismatch'
    }
  }

  $formats = [Collections.Generic.HashSet[string]]::new([string[]]@('Native', 'Pester'), $equals)
  $states = [Collections.Generic.HashSet[string]]::new([string[]]@('Passed', 'Failed', 'Error', 'Investigate', 'Skipped', 'NotRun'), $equals)
  $counts = [ordered]@{
    PassedCount      = 0
    FailedCount      = 0
    ErrorCount       = 0
    InvestigateCount = 0
    SkippedCount     = 0
    NotRunCount      = 0
    TotalCount       = $tests.Length
  }
  $rowsById = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)

  for ($index = $tests.GetLowerBound(0); $index -le $tests.GetUpperBound(0); $index++) {
    $row = $tests.GetValue($index)
    if ($null -eq $row -or $row.GetType() -ne $objectType) {
      throw 'assessment.invalidRow'
    }
    foreach ($field in 'Id', 'Format', 'Result', 'Block', 'Name') {
      $prop = $row.PSObject.Properties[$field]
      if (-not $prop -or $prop.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($prop.Value)) {
        throw 'assessment.invalidRow'
      }
    }
    if (-not $formats.Contains($row.Format) -or
        -not $states.Contains($row.Result) -or
        -not $rowsById.TryAdd($row.Id, $row)) {
      throw 'assessment.invalidRow'
    }
    foreach ($field in 'ReasonCode', 'ReasonDetail') {
      $prop = $row.PSObject.Properties[$field]
      if (-not $prop -or ($null -ne $prop.Value -and $prop.Value -isnot [string])) {
        throw 'assessment.invalidRow'
      }
    }
    $counts[$row.Result + 'Count']++
  }

  foreach ($name in 'PassedCount', 'FailedCount', 'ErrorCount', 'InvestigateCount', 'SkippedCount', 'NotRunCount', 'TotalCount') {
    if (-not $result.PSObject.Properties[$name]) { throw 'assessment.countMismatch' }
    $declared = Get-EvidenceCount $result.$name
    if ($declared -ne $counts[$name]) {
      throw 'assessment.countMismatch'
    }
  }
  if ($counts.TotalCount -eq 0) {
    throw 'assessment.countMismatch'
  }
  if ($counts.ErrorCount -ne 0) {
    throw 'assessment.maesterErrors'
  }
  if (($counts.PassedCount + $counts.FailedCount + $counts.InvestigateCount) -eq 0) {
    throw 'assessment.noExecutedControls'
  }

  foreach ($row in $rowsById.Values) {
    if ($row.PSObject.Properties['ErrorRecord']) {
      $records = @($row.ErrorRecord | Where-Object { $null -ne $_ })
      if ($equals.Equals($row.Format, 'Native')) {
        if ($records.Count -ne 0) { throw 'assessment.unclassifiedFailure' }
      }
      else {
        $allowed = switch ($row.Result) {
          'Failed' { @('PesterAssertionFailed') }
          'Skipped' { @('PesterTestSkipped') }
          'Investigate' { @('PesterAssertionFailed', 'PesterTestSkipped', 'PesterTestInconclusive') }
          default { @() }
        }
        if ($row.Result -ceq 'Failed' -and $records.Count -eq 0) {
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
    elseif ($equals.Equals($row.Format, 'Pester') -and $equals.Equals($row.Result, 'Failed')) {
      throw 'assessment.errorRecordsMissing'
    }
  }

  $core = [ordered]@{}
  foreach ($id in $script:CoreCases.Keys) {
    $row = $null
    if (-not $rowsById.TryGetValue($id, [ref]$row) -or -not $equals.Equals($row.Id, $id)) {
      throw 'assessment.coreNotExecuted'
    }
    $sourceProp = $row.PSObject.Properties['Source']
    $fileProp = $row.PSObject.Properties['ScriptBlockFile']
    $rowFile = if ($fileProp -and $fileProp.Value -is [string]) { $fileProp.Value.Replace('\', '/') } else { '' }
    if (-not $equals.Equals($row.Format, 'Native') -or
        (-not $equals.Equals($row.Result, 'Passed') -and -not $equals.Equals($row.Result, 'Failed')) -or
        -not $sourceProp -or $sourceProp.Value -isnot [string] -or -not $equals.Equals($sourceProp.Value, 'Maester') -or
        -not $equals.Equals($rowFile, $script:CoreCases[$id])) {
      throw 'assessment.coreNotExecuted'
    }
    $core[$id] = $row.Result
  }

  # Require execution evidence for every enabled workload against the pinned catalog.
  $workloads = [ordered]@{}
  $activeWorkloads = @($EnabledWorkloads | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
  if ($activeWorkloads.Count -gt 0) {
    $catalogTests = Get-Maester300CatalogTests -Catalog $Catalog
    foreach ($workload in $activeWorkloads) {
      $catalogForWorkload = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
      foreach ($entry in $catalogTests) {
        if ($null -ne $entry -and $entry.PSObject.Properties['Id'] -and $entry.Id -is [string] -and @($entry.Service) -contains $workload) {
          $catalogForWorkload[$entry.Id] = $entry
        }
      }
      if ($catalogForWorkload.Count -eq 0) {
        throw "assessment.workloadCatalogEmpty:$workload"
      }
      $executedForWorkload = [Collections.Generic.List[string]]::new()
      foreach ($row in $rowsById.Values) {
        $catEntry = $null
        if (-not $catalogForWorkload.TryGetValue($row.Id, [ref]$catEntry)) { continue }
        if (-not $equals.Equals($row.Result, 'Passed') -and -not $equals.Equals($row.Result, 'Failed')) { continue }
        $sourceProp = $row.PSObject.Properties['Source']
        $fileProp = $row.PSObject.Properties['ScriptBlockFile']
        $expectedSource = [string]$catEntry.Source
        $expectedFile = ([string]$catEntry.File).Replace('\', '/')
        $expectedFormat = if ($catEntry.PSObject.Properties['Format']) { [string]$catEntry.Format } else { '' }
        $actualFile = if ($fileProp -and $fileProp.Value -is [string]) { $fileProp.Value.Replace('\', '/') } else { '' }
        if (-not $sourceProp -or $sourceProp.Value -isnot [string] -or -not $equals.Equals($sourceProp.Value, $expectedSource)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($expectedFormat) -and -not $equals.Equals($row.Format, $expectedFormat)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($expectedFile) -and -not $equals.Equals($actualFile, $expectedFile)) { continue }
        $executedForWorkload.Add($row.Id)
      }
      if ($executedForWorkload.Count -eq 0) {
        throw "assessment.workloadNotExecuted:$workload"
      }
      $sortedIds = @($executedForWorkload | Sort-Object)
      $workloads[$workload] = [ordered]@{
        ExecutedCount  = $sortedIds.Count
        SampleControls = @($sortedIds | Select-Object -First 5)
      }
    }
  }

  # Verify OutputFiles identity.
  $jsonPath = Join-Path $OutputDirectory 'assessment.json'
  $reportPath = Join-Path $OutputDirectory 'assessment.html'
  $outputFilesProp = $result.PSObject.Properties['OutputFiles']
  if (-not $outputFilesProp -or $null -eq $outputFilesProp.Value -or
      $outputFilesProp.Value.GetType() -ne $objectType -or
      $result.PSObject.Properties['Tenants'] -or $result.PSObject.Properties['Attachments']) {
    throw 'assessment.reportMismatch'
  }
  $expectedFiles = @{
    OutputFolder         = $OutputDirectory
    OutputFolderFileName = 'assessment'
    OutputJsonFile       = $jsonPath
    OutputHtmlFile       = $reportPath
  }
  foreach ($name in $expectedFiles.Keys) {
    $field = $outputFilesProp.Value.PSObject.Properties[$name]
    if (-not $field -or $field.Value -isnot [string] -or
        ($name -ne 'OutputFolderFileName' -and [IO.Path]::GetFullPath($field.Value) -cne [IO.Path]::GetFullPath($expectedFiles[$name])) -or
        ($name -eq 'OutputFolderFileName' -and -not $equals.Equals($field.Value, $expectedFiles[$name]))) {
      throw 'assessment.reportMismatch'
    }
  }

  # Bind assessment.json directly to the typed run result.
  $expectedJson = ConvertTo-Json -InputObject $result -Depth 5 -WarningAction SilentlyContinue
  $expectedJsonHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
    [Text.Encoding]::UTF8.GetBytes($expectedJson + [Environment]::NewLine)))
  $verifiedJson = Assert-RegularArtifactBytes -Path $jsonPath -ExpectedSha256Hex $expectedJsonHash -FailureCode 'assessment.jsonMismatch'

  # Bind assessment.html to the pinned Maester 3.0.0 template and exact Get-MtHtmlReport output.
  $maester = Get-Module -Name Maester
  if (@($maester).Count -ne 1 -or $maester.Version -ne [version]'3.0.0' -or
      (Get-FileHash -LiteralPath (Join-Path $maester.ModuleBase 'assets/ReportTemplate.html') -Algorithm SHA256).Hash -cne $script:Maester300ReportTemplateSha256) {
    throw 'assessment.invalidReportTemplate'
  }
  $expectedHtml = Maester\Get-MtHtmlReport -MaesterResults $result -RedactUserIdentity None
  $expectedHtmlHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
    [Text.Encoding]::UTF8.GetBytes($expectedHtml + [Environment]::NewLine)))
  $verifiedReport = Assert-RegularArtifactBytes -Path $reportPath -ExpectedSha256Hex $expectedHtmlHash -FailureCode 'assessment.htmlMismatch'

  # Parse JUnit XML safely and reconcile EVERY emitted <testcase> element and outcome.
  if (-not (Test-Path -LiteralPath $JunitPath -PathType Leaf)) {
    throw 'assessment.junitInvalid'
  }

  $reader = $null
  $junit = @{}
  $emittedCases = [Collections.Generic.List[object]]::new()
  try {
    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersFromEntities = 0
    $settings.MaxCharactersInDocument = 16777216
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

    foreach ($suiteNode in $root.ChildNodes) {
      if ($suiteNode.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
      if ($suiteNode.LocalName -cne 'testsuite') { throw 'assessment.junitInvalid' }
      foreach ($caseNode in $suiteNode.ChildNodes) {
        if ($caseNode.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
        if ($caseNode.LocalName -cne 'testcase') { throw 'assessment.junitInvalid' }
        $caseName = $caseNode.GetAttribute('name')
        $caseClass = $caseNode.GetAttribute('classname')
        if ([string]::IsNullOrWhiteSpace($caseName) -or [string]::IsNullOrWhiteSpace($caseClass)) {
          throw 'assessment.junitInvalid'
        }
        $hasFailure = $false
        $hasSkipped = $false
        $hasError = $false
        foreach ($child in $caseNode.ChildNodes) {
          if ($child.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
          switch ($child.LocalName) {
            'failure' { $hasFailure = $true }
            'skipped' { $hasSkipped = $true }
            'error' { $hasError = $true }
          }
        }
        if ($hasError -or ($hasFailure -and $hasSkipped)) {
          throw 'assessment.junitErrors'
        }
        $caseOutcome = if ($hasFailure) { 'Failure' } elseif ($hasSkipped) { 'Skipped' } else { 'Success' }
        $emittedCases.Add([pscustomobject]@{
            ClassName = $caseClass
            Name      = $caseName
            Outcome   = $caseOutcome
          })
      }
    }
  }
  catch {
    if ($_.Exception.Message -ceq 'assessment.junitErrors') { throw }
    throw 'assessment.junitInvalid'
  }
  finally {
    if ($null -ne $reader) { $reader.Dispose() }
  }

  if ($junit.errors -ne 0) { throw 'assessment.junitErrors' }

  $expectedJunitTests = $counts.TotalCount - $counts.NotRunCount
  $emittedFailureCount = @($emittedCases | Where-Object Outcome -CEQ 'Failure').Count
  $emittedSkippedCount = @($emittedCases | Where-Object Outcome -CEQ 'Skipped').Count
  if ($emittedCases.Count -ne $junit.tests -or
      $emittedFailureCount -ne $junit.failures -or
      $emittedSkippedCount -ne $junit.skipped -or
      $junit.tests -ne $expectedJunitTests -or
      $junit.failures -lt $counts.FailedCount -or
      $junit.failures -gt ($counts.FailedCount + $counts.InvestigateCount) -or
      $junit.skipped -lt $counts.SkippedCount -or
      $junit.skipped -gt ($counts.SkippedCount + $counts.InvestigateCount) -or
      (($junit.failures - $counts.FailedCount) + ($junit.skipped - $counts.SkippedCount)) -gt $counts.InvestigateCount -or
      ($junit.failures + $junit.skipped) -gt $junit.tests) {
    throw 'assessment.junitCountMismatch'
  }

  # Reconcile every non-NotRun row against emitted JUnit <testcase> entries.
  $expectedCaseBuckets = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::Ordinal)
  foreach ($case in $emittedCases) {
    $key = "$($case.ClassName)`0$($case.Name)"
    $bucket = $null
    if (-not $expectedCaseBuckets.TryGetValue($key, [ref]$bucket)) {
      $bucket = [Collections.Generic.List[string]]::new()
      $expectedCaseBuckets[$key] = $bucket
    }
    $bucket.Add($case.Outcome)
  }

  foreach ($row in $rowsById.Values) {
    if ($equals.Equals($row.Result, 'NotRun')) { continue }
    $key = "$($row.Block)`0$($row.Block).$($row.Name)"
    $bucket = $null
    if (-not $expectedCaseBuckets.TryGetValue($key, [ref]$bucket) -or $bucket.Count -eq 0) {
      throw 'assessment.junitCaseMismatch'
    }
    $allowedOutcomes = switch ($row.Result) {
      'Passed' { @('Success') }
      'Failed' { @('Failure') }
      'Skipped' { @('Skipped') }
      'Investigate' { @('Success', 'Failure', 'Skipped') }
      default { @() }
    }
    $matchedIdx = -1
    for ($i = 0; $i -lt $bucket.Count; $i++) {
      if ($bucket[$i] -cin $allowedOutcomes) {
        $matchedIdx = $i
        break
      }
    }
    if ($matchedIdx -lt 0) {
      throw 'assessment.junitCaseMismatch'
    }
    $bucket.RemoveAt($matchedIdx)
  }
  foreach ($remaining in $expectedCaseBuckets.Values) {
    if ($remaining.Count -ne 0) {
      throw 'assessment.junitCaseMismatch'
    }
  }

  # Re-export JUnit via the pinned Maester 3.0.0 writer and verify exact byte agreement.
  $expectedJunitPath = Join-Path $OutputDirectory ([IO.Path]::GetRandomFileName())
  $verifiedJunit = $null
  try {
    & $maester {
      param($Result, $Path)
      Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
    } $result $expectedJunitPath
    $expectedJunitHash = (Get-FileHash -LiteralPath $expectedJunitPath -Algorithm SHA256).Hash
    $verifiedJunit = Assert-RegularArtifactBytes -Path $JunitPath -ExpectedSha256Hex $expectedJunitHash -FailureCode 'assessment.junitMismatch'
  }
  finally {
    if (Test-Path -LiteralPath $expectedJunitPath) {
      Remove-Item -LiteralPath $expectedJunitPath -Force -ErrorAction SilentlyContinue
    }
  }

  if ($null -ne $VerifiedReportBytes) { $VerifiedReportBytes.Value = $verifiedReport.Bytes }
  if ($null -ne $VerifiedJsonBytes) { $VerifiedJsonBytes.Value = $verifiedJson.Bytes }
  if ($null -ne $VerifiedJunitBytes) { $VerifiedJunitBytes.Value = $verifiedJunit.Bytes }

  [ordered]@{
    Outcome        = 'Completed'
    MaesterVersion = '3.0.0'
    RunId          = $actualRunId
    Counts         = $counts
    CoreCases      = $core
    Workloads      = $workloads
    JunitTests     = $junit.tests
    JunitFailures  = $junit.failures
    JunitSkipped   = $junit.skipped
    JunitErrors    = $junit.errors
    ReportSha256   = $verifiedReport.Sha256
    JsonSha256     = $verifiedJson.Sha256
    JunitSha256    = $verifiedJunit.Sha256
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
    Coverage                    = 'Verified against connected Graph scopes and catalog-backed workload execution'
  }
}

function Send-Maester300Mail {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$MaesterResults,
    [Parameter(Mandatory)][string]$Recipient,
    [Parameter(Mandatory)][string]$SenderUserId,
    [string]$Subject = 'Maester Test Results'
  )

  Set-StrictMode -Version Latest
  $ErrorActionPreference = 'Stop'

  $trimmedRecipient = $Recipient.Trim()
  $trimmedSender = $SenderUserId.Trim()
  if ([string]::IsNullOrWhiteSpace($trimmedRecipient)) {
    throw 'assessment.mailRecipientRequired'
  }
  if ([string]::IsNullOrWhiteSpace($trimmedSender)) {
    throw 'assessment.mailSenderRequired'
  }

  # Use Maester's body builder (-CreateBodyOnly) so Test-MtContext -SendMail cannot
  # silently return without reaching Graph transport on app-only identities.
  $mailRequestBody = Maester\Send-MtMail `
    -MaesterResults $MaesterResults `
    -Recipient $trimmedRecipient `
    -UserId $trimmedSender `
    -Subject $Subject `
    -CreateBodyOnly `
    -ErrorAction Stop

  if ($mailRequestBody -isnot [Collections.IDictionary] -or
      -not $mailRequestBody.Contains('message') -or
      $mailRequestBody['message'] -isnot [Collections.IDictionary] -or
      [string]::IsNullOrWhiteSpace([string]$mailRequestBody['message']['subject']) -or
      $null -eq $mailRequestBody['message']['body'] -or
      [string]::IsNullOrWhiteSpace([string]$mailRequestBody['message']['body']['content']) -or
      @($mailRequestBody['message']['toRecipients']).Count -lt 1) {
    throw 'assessment.mailPayloadInvalid'
  }

  # Graph POST /users/{id}/sendMail returns HTTP 202 Accepted, which establishes
  # submission acceptance only (not mailbox delivery). Record 'Accepted' unless
  # separate delivery verification evidence exists.
  $escapedSender = [uri]::EscapeDataString($trimmedSender)
  $sendMailUri = "https://graph.microsoft.com/v1.0/users/$escapedSender/sendMail"
  Invoke-MgGraphRequest -Method POST -Uri $sendMailUri -Body $mailRequestBody -ContentType 'application/json' -ErrorAction Stop | Out-Null

  return [ordered]@{
    Status     = 'Accepted'
    RequestUri = $sendMailUri
  }
}

function Assert-EvidenceObject {
  param($Value, [string[]]$Keys)
  if ($Value -isnot [Collections.IDictionary] -or $Value.get_Count() -ne $Keys.Count) {
    throw 'validation.receiptShape'
  }
  foreach ($key in $Value.Keys) {
    if ($key -cnotin $Keys) { throw 'validation.receiptShape' }
  }
}

function Assert-EvidenceStrings {
  param([Collections.IDictionary]$Value, [string[]]$Keys)
  foreach ($key in $Keys) {
    if ($Value[$key] -isnot [string]) { throw 'validation.receiptScalarRequired' }
  }
}

function ConvertFrom-StrictJsonElement {
  param([Text.Json.JsonElement]$Element)

  switch ($Element.ValueKind) {
    ([Text.Json.JsonValueKind]::Object) {
      $map = [ordered]@{}
      $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($property in $Element.EnumerateObject()) {
        if (-not $seen.Add($property.Name)) { throw 'duplicate' }
        $map[$property.Name] = ConvertFrom-StrictJsonElement -Element $property.Value
      }
      return $map
    }
    ([Text.Json.JsonValueKind]::Array) {
      $list = [Collections.Generic.List[object]]::new()
      foreach ($item in $Element.EnumerateArray()) {
        $list.Add((ConvertFrom-StrictJsonElement -Element $item))
      }
      return ,$list.ToArray()
    }
    ([Text.Json.JsonValueKind]::String) { return $Element.GetString() }
    ([Text.Json.JsonValueKind]::Number) {
      [long]$longVal = 0
      if ($Element.TryGetInt64([ref]$longVal)) { return $longVal }
      return $Element.GetDouble()
    }
    ([Text.Json.JsonValueKind]::True) { return $true }
    ([Text.Json.JsonValueKind]::False) { return $false }
    ([Text.Json.JsonValueKind]::Null) { return $null }
    default { throw 'invalidJsonValueKind' }
  }
}

function Assert-MaesterAdoValidationReceipt {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Json,
    [Parameter(Mandatory)][string]$ExpectedBuildId,
    [string]$ExpectedPipelineId = '',
    [string]$ExpectedRepositoryId = '',
    [string]$ExpectedCommitSha = '',
    [string]$ExpectedTenantId = '',
    [string]$ExpectedClientId = '',
    [string]$ExpectedSubscriptionId = '',
    [Collections.IDictionary]$ExpectedSource = $null,
    [string[]]$ExpectedWorkloads = @('Graph'),
    [bool]$ExpectStorage = $true,
    [bool]$ExpectWebApp = $false,
    [bool]$ExpectMail = $false,
    [datetimeoffset]$NotBefore = ([datetimeoffset]::UtcNow.AddHours(-2)),
    [datetimeoffset]$Now = [datetimeoffset]::UtcNow
  )

  $ErrorActionPreference = 'Stop'
  try {
    if ($Json.Length -gt 65536) { throw 'oversized' }
    $doc = [Text.Json.JsonDocument]::Parse($Json)
    try {
      # Parse directly from System.Text.Json so ISO-8601 strings stay strings under PowerShell 7.4+
      # without relying on PowerShell 7.5-only ConvertFrom-Json date-handling switches.
      $r = ConvertFrom-StrictJsonElement -Element $doc.RootElement
    }
    finally { $doc.Dispose() }
    Assert-EvidenceObject $r @('SchemaVersion', 'Kind', 'BuildId', 'PipelineId', 'RepositoryId', 'SourceCommitSha', 'TenantId', 'ClientId', 'SubscriptionId', 'StartedAt', 'CompletedAt', 'Source', 'Runtime', 'Permissions', 'Assessment', 'Publication')
    Assert-EvidenceStrings $r @('Kind', 'BuildId', 'PipelineId', 'RepositoryId', 'SourceCommitSha', 'TenantId', 'ClientId', 'SubscriptionId', 'StartedAt', 'CompletedAt')
    Assert-EvidenceObject $r.Source @('RunnerSha256', 'GateSha256', 'InstallerSha256', 'PackageLockSha256')
    Assert-EvidenceStrings $r.Source @('RunnerSha256', 'GateSha256', 'InstallerSha256', 'PackageLockSha256')
    Assert-EvidenceObject $r.Runtime @('PowerShell', 'DotNet', 'Edition', 'OS', 'Architecture', 'Modules')
    Assert-EvidenceStrings $r.Runtime @('PowerShell', 'DotNet', 'Edition', 'OS', 'Architecture')
    Assert-EvidenceObject $r.Assessment @('Outcome', 'MaesterVersion', 'RunId', 'Counts', 'CoreCases', 'Workloads', 'JunitTests', 'JunitFailures', 'JunitSkipped', 'JunitErrors', 'ReportSha256', 'JsonSha256', 'JunitSha256', 'ArchiveGzipSha256')
    Assert-EvidenceStrings $r.Assessment @('Outcome', 'MaesterVersion', 'RunId', 'ReportSha256', 'JsonSha256', 'JunitSha256', 'ArchiveGzipSha256')
    Assert-EvidenceObject $r.Assessment.Counts @('PassedCount', 'FailedCount', 'ErrorCount', 'InvestigateCount', 'SkippedCount', 'NotRunCount', 'TotalCount')
    Assert-EvidenceObject $r.Assessment.CoreCases @($script:CoreCases.Keys)
    Assert-EvidenceStrings $r.Assessment.CoreCases @($script:CoreCases.Keys)
    Assert-EvidenceObject $r.Publication @('Archive', 'ArchiveBlob', 'Latest', 'WebApp', 'Mail')
    Assert-EvidenceStrings $r.Publication @('Archive', 'ArchiveBlob', 'Latest', 'WebApp', 'Mail')

    if ((Get-EvidenceCount $r.SchemaVersion) -ne 1 -or
        $r.Kind -cne 'MaesterAzureDevOpsAssessment' -or
        $r.BuildId -cne $ExpectedBuildId) {
      throw 'identity'
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedPipelineId) -and $r.PipelineId -cne $ExpectedPipelineId) { throw 'pipeline' }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedRepositoryId) -and $r.RepositoryId -ine $ExpectedRepositoryId) { throw 'repository' }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedCommitSha) -and $r.SourceCommitSha -ine $ExpectedCommitSha) { throw 'commit' }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedTenantId) -and $r.TenantId -ine $ExpectedTenantId) { throw 'tenant' }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedClientId) -and $r.ClientId -ine $ExpectedClientId) { throw 'client' }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSubscriptionId) -and $r.SubscriptionId -ine $ExpectedSubscriptionId) { throw 'subscription' }

    $started = [datetimeoffset]::ParseExact($r.StartedAt, 'o', [Globalization.CultureInfo]::InvariantCulture)
    $completed = [datetimeoffset]::ParseExact($r.CompletedAt, 'o', [Globalization.CultureInfo]::InvariantCulture)
    if ($started -lt $NotBefore.AddMinutes(-2) -or $completed -lt $started -or $completed -gt $Now.AddMinutes(2)) {
      throw 'time'
    }

    foreach ($name in 'RunnerSha256', 'GateSha256', 'InstallerSha256', 'PackageLockSha256') {
      if ($r.Source[$name] -cnotmatch '^[0-9a-f]{64}\z') { throw 'source' }
      if ($null -ne $ExpectedSource -and $r.Source[$name] -cne $ExpectedSource[$name]) { throw 'source' }
    }

    if ([version]$r.Runtime.PowerShell -lt [version]'7.4') { throw 'runtime' }
    if ($r.Runtime.Modules -isnot [Collections.IDictionary] -or
        $r.Runtime.Modules['Maester'] -cne '3.0.0' -or
        $r.Runtime.Modules['Pester'] -cne '6.2.0' -or
        $r.Runtime.Modules['Microsoft.Graph.Authentication'] -cne '2.41.0') {
      throw 'modules'
    }

    $a = $r.Assessment
    if ($a.Outcome -cne 'Completed' -or $a.MaesterVersion -cne '3.0.0' -or
        (Get-EvidenceCount $a.Counts.ErrorCount) -ne 0 -or (Get-EvidenceCount $a.JunitErrors) -ne 0) {
      throw 'assessment'
    }
    $runGuid = [guid]::Empty
    if ($a.RunId.Length -ne 36 -or -not [guid]::TryParseExact($a.RunId, 'D', [ref]$runGuid) -or $runGuid -eq [guid]::Empty) {
      throw 'runid'
    }

    $sum = 0L
    foreach ($state in 'Passed', 'Failed', 'Error', 'Investigate', 'Skipped', 'NotRun') {
      $sum += Get-EvidenceCount $a.Counts[$state + 'Count']
    }
    if ($sum -ne (Get-EvidenceCount $a.Counts.TotalCount) -or $sum -eq 0) { throw 'counts' }
    if ((Get-EvidenceCount $a.JunitTests) -ne ($a.Counts.TotalCount - $a.Counts.NotRunCount)) { throw 'junit' }
    foreach ($id in $script:CoreCases.Keys) {
      if ($a.CoreCases[$id] -cnotin @('Passed', 'Failed')) { throw 'core' }
    }
    foreach ($hashName in 'ReportSha256', 'JsonSha256', 'JunitSha256', 'ArchiveGzipSha256') {
      if ($a[$hashName] -cnotmatch '^[0-9a-f]{64}\z') { throw 'hash' }
    }

    if ($a.Workloads -isnot [Collections.IDictionary]) { throw 'workloads' }
    foreach ($workload in @($ExpectedWorkloads | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)) {
      if (-not $a.Workloads.Contains($workload)) { throw 'workloads' }
      $wl = $a.Workloads[$workload]
      if ($wl -isnot [Collections.IDictionary] -or (Get-EvidenceCount $wl['ExecutedCount']) -lt 1) { throw 'workloads' }
    }

    if ($r.Permissions -isnot [Collections.IDictionary] -or $r.Permissions['ReportSettingsWriteObserved'] -ne $false) {
      throw 'permissions'
    }

    $expectedStorageState = if ($ExpectStorage) { 'Published' } else { 'Disabled' }
    if ($r.Publication.Archive -cne $expectedStorageState -or $r.Publication.Latest -cne $expectedStorageState) {
      throw 'publication'
    }
    if ($r.Publication.ArchiveBlob -cnotmatch '^maester-report-[0-9]{8}-[0-9]{6}-[0-9a-f]{32}\.html\.gz\z') {
      throw 'publication'
    }
    if ($r.Publication.WebApp -cne $(if ($ExpectWebApp) { 'Published' } else { 'Disabled' })) { throw 'publication' }
    if ($r.Publication.Mail -cne $(if ($ExpectMail) { 'Accepted' } else { 'Disabled' })) { throw 'publication' }

    return $r
  }
  catch {
    throw "validation.receiptInvalidOrMismatched:$($_.Exception.Message)"
  }
}

Export-ModuleMember -Function Get-MaesterEvidenceSource, Get-Maester300ExcludedTestIdsForDisabledWorkloads, Get-MaesterAssessmentEvidence, Get-MaesterRuntimeCapabilities, Send-Maester300Mail, Assert-MaesterAdoValidationReceipt
