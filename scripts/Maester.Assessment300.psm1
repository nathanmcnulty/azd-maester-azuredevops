#Requires -Version 7.6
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

function Get-Maester300CatalogTests {
  param($Catalog)

  if ($null -eq $Catalog) { $Catalog = Get-Maester300PinnedCatalog }
  if ($Catalog -is [array]) { return $Catalog }
  if ($Catalog.PSObject.Properties['Tests']) { return @($Catalog.Tests) }
  throw 'assessment.v3.invalidCatalog'
}

# Snapshot the exact catalog packaged in the locked Maester 3.0.0 nupkg
# before invoking any tests. Selection and reconciliation share these bytes.
function Get-Maester300PinnedCatalog {
  $module = @(Get-Module -Name Maester)
  if ($module.Count -ne 1 -or $module[0].Version -ne [version]'3.0.0') { throw 'assessment.v3.invalidModule' }
  $catalog = Assert-RegularArtifactBytes -Path (Join-Path $module[0].ModuleBase 'Maester.TestCatalog.json') `
    -ExpectedSha256Hex 'DC4546EECD832CA249893D7FF64211AA89FFCF7DB6FEF7194CB0300964AAED0A' -FailureCode 'assessment.v3.invalidCatalog'
  return ([Text.Encoding]::UTF8.GetString($catalog.Bytes).TrimStart([char]0xFEFF) | ConvertFrom-Json -ErrorAction Stop)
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
  if ($file -isnot [IO.FileInfo] -or $file.LinkType -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Length -le 0) {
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

function Assert-Maester300FamilyRows {
  param($Rows, [string]$Parent, [string[]]$ExpectedIds)
  $expected = [Collections.Generic.HashSet[string]]::new($ExpectedIds, [StringComparer]::Ordinal)
  if ($expected.Count -eq 0 -or $expected.Count -ne $ExpectedIds.Count) { throw 'assessment.familyExpansionInvalid' }
  # A prefix can identify an unexpected extra row. It never proves membership.
  foreach ($candidate in $Rows) {
    if (($candidate.Id -ieq $Parent -or $candidate.Id.StartsWith("$Parent.", [StringComparison]::OrdinalIgnoreCase) -or
        ($candidate.PSObject.Properties['ParentId'] -and $candidate.ParentId -ieq $Parent)) -and
        -not $expected.Contains($candidate.Id)) { throw 'assessment.familyMembershipMismatch' }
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
    [ref]$VerifiedJunitBytes,
    $NativePlan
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
  if ($null -ne $NativePlan -and -not $equals.Equals($NativePlan.RunId, $RunId)) { throw 'assessment.nativePlanMismatch' }
  if (-not $EnabledWorkloads) { throw 'assessment.invalidWorkloads' }
  $catalogTests = @(Get-Maester300CatalogTests -Catalog $Catalog)
  # Never infer exclusions from returned rows, skip reasons or run metadata.
  $excluded = Get-Maester300ExcludedTestIdsForDisabledWorkloads -Catalog $catalogTests `
    -IncludeExchange ('ExchangeOnline' -cin $EnabledWorkloads -or 'SecurityCompliance' -cin $EnabledWorkloads) -IncludeTeams ('Teams' -cin $EnabledWorkloads) `
    -IncludeAzure ('Azure' -cin $EnabledWorkloads)
  foreach ($id in $excluded) {
    $row = $null
    if ($rowsById.TryGetValue($id, [ref]$row) -and $row.Result -cnotin 'Skipped','NotRun') {
      throw 'assessment.excludedControlExecuted'
    }
  }
  foreach ($entry in $catalogTests) {
    if ($entry.Id -cin $excluded -and $entry.PSObject.Properties['InstanceSource'] -and $entry.InstanceSource) {
      Assert-Maester300FamilyRows -Rows $rowsById.Values -Parent $entry.Id -ExpectedIds @($entry.Id)
    }
  }
  foreach ($workload in $EnabledWorkloads) {
    $executedForWorkload = [Collections.Generic.HashSet[string]]::new($equals)
    foreach ($entry in $catalogTests) {
      if ($entry.Format -cne 'Native' -or $workload -cnotin $entry.Service -or $entry.Id -cin $excluded) { continue }
      $ids = @($entry.Id)
      $empty = $false
      $isFamily = $entry.PSObject.Properties['InstanceSource'] -and $entry.InstanceSource
      if ($null -ne $NativePlan) {
        $decision = $null
        if (-not $NativePlan.Controls.TryGetValue($entry.Id, [ref]$decision) -or
            ($isFamily -and [string]$decision.InstanceSource -cne [string]$entry.InstanceSource) -or
            (-not $isFamily -and $decision.InstanceSource)) {
          throw 'assessment.nativePlanMismatch'
        }
        # Only the pinned default omissions qualify. Exact ID selection can
        # opt such a control back in. Never waive a skip or config omission.
        if ($decision.Disposition -ceq 'NotRun' -and -not $decision.ExactlyNamed -and
            (($decision.Reason -ceq 'Preview' -and $entry.Lifecycle -ceq 'Preview') -or
             ($decision.Reason -ceq 'LongRunning' -and $entry.LongRunning -eq $true))) {
          if ($isFamily) { Assert-Maester300FamilyRows -Rows $rowsById.Values -Parent $entry.Id -ExpectedIds $ids }
          $omitted = $null
          if ($rowsById.TryGetValue($entry.Id, [ref]$omitted) -and
              ($omitted.Result -cne 'NotRun' -or $omitted.ReasonCode -cne $decision.Reason)) {
            throw 'assessment.nativePlanMismatch'
          }
          continue
        }
        if ($decision.Disposition -cne 'Run') { throw "assessment.workloadNotExecuted:$workload" }
      }
      if ($isFamily) {
        $family = $null
        if ($null -eq $NativePlan -or -not $NativePlan.Families.TryGetValue($entry.Id, [ref]$family) -or
            -not $family.Complete) { throw 'assessment.familyExpansionInvalid' }
        $empty = $family.Empty
        if (-not $empty) { $ids = $family.Ids }
        Assert-Maester300FamilyRows -Rows $rowsById.Values -Parent $entry.Id -ExpectedIds $ids
      }
      foreach ($id in $ids) {
        $row = $null
        if (-not $rowsById.TryGetValue($id, [ref]$row) -or -not $equals.Equals($row.Id, $id) -or
            -not $equals.Equals($row.Format, 'Native') -or
            -not $row.PSObject.Properties['Source'] -or -not $equals.Equals($row.Source, $entry.Source) -or
            -not $row.PSObject.Properties['ScriptBlockFile'] -or $row.ScriptBlockFile -isnot [string] -or
            -not $equals.Equals($row.ScriptBlockFile.Replace('\', '/'), $entry.File.Replace('\', '/'))) {
          throw "assessment.workloadNotExecuted:$workload"
        }
        if (-not $isFamily -and (($row.PSObject.Properties['ParentId'] -and $null -ne $row.ParentId) -or
            ($row.PSObject.Properties['InstanceId'] -and $null -ne $row.InstanceId))) { throw 'assessment.familyMembershipMismatch' }
        if ($isFamily) {
          if (-not $row.PSObject.Properties['ParentId'] -or -not $equals.Equals($row.ParentId, $entry.Id) -or
              -not $row.PSObject.Properties['InstanceId']) { throw 'assessment.familyMembershipMismatch' }
          if ($empty) {
            if ($null -ne $row.InstanceId -or $row.Result -cne 'Skipped' -or $row.ReasonCode -cne 'NoInstances') {
              throw 'assessment.familyMembershipMismatch'
            }
            continue
          }
          if (-not $equals.Equals($row.InstanceId, $id)) { throw 'assessment.familyMembershipMismatch' }
        }
        if ($row.Result -cnotin 'Passed','Failed' -or -not $executedForWorkload.Add($row.Id)) {
          throw "assessment.workloadNotExecuted:$workload"
        }
      }
    }
    if ($executedForWorkload.Count -eq 0) { throw "assessment.workloadCatalogEmpty:$workload" }
    $sortedIds = @($executedForWorkload | Sort-Object)
    $workloads[$workload] = [ordered]@{
      ExecutedCount  = $sortedIds.Count
      SampleControls = @($sortedIds | Select-Object -First 5)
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

function Read-MaesterAssessmentXml {
  param([Parameter(Mandatory)][byte[]]$Bytes)
  $stream = [IO.MemoryStream]::new($Bytes, $false)
  $reader = $null
  try {
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 16777216
    $reader = [Xml.XmlReader]::Create($stream, $settings)
    $document = [Xml.XmlDocument]::new()
    $document.XmlResolver = $null
    $document.Load($reader)
    return $document.DocumentElement
  }
  catch { throw 'assessment.engineEvidenceInvalid' }
  finally { if ($null -ne $reader) { $reader.Dispose() }; $stream.Dispose() }
}

function Get-MaesterXmlCounts {
  param([Parameter(Mandatory)][Xml.XmlElement]$Root, [string[]]$Attributes)
  $counts = [ordered]@{}
  foreach ($name in $Attributes) {
    $number = 0
    if (-not $Root.HasAttribute($name) -or $Root.GetAttribute($name) -cnotmatch '^(0|[1-9][0-9]*)\z' -or
        -not [int]::TryParse($Root.GetAttribute($name), [ref]$number)) { throw 'assessment.engineEvidenceInvalid' }
    $counts[$name] = $number
  }
  return $counts
}

function Assert-MaesterPesterEngineEvidence {
  param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows)
  $file = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  if ($file -isnot [IO.FileInfo] -or $file.Length -eq 0 -or
      ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'assessment.engineEvidenceInvalid'
  }
  $bytes = [IO.File]::ReadAllBytes($file.FullName)
  $root = Read-MaesterAssessmentXml -Bytes $bytes
  if ($null -eq $root -or $root.get_Name() -cne 'test-run') { throw 'assessment.engineEvidenceInvalid' }

  # Pester 6.2 records failed discovery on a container and setup/teardown
  # errors on a suite. A regular assertion fails a test case instead.
  if ($root.SelectSingleNode('.//test-suite/failure | .//error')) { throw 'assessment.pesterEngineFailure' }
  $counts = Get-MaesterXmlCounts -Root $root -Attributes 'total','passed','failed','skipped','inconclusive'
  $expected = [ordered]@{ Passed = 0; Failed = 0; Skipped = 0; NotRun = 0; Investigate = 0 }
  foreach ($row in $Rows) {
    if ($row.Format -ceq 'Pester') {
      if ($row.Result -cnotin @('Passed', 'Failed', 'Skipped', 'NotRun', 'Investigate')) {
        throw 'assessment.pesterEngineCountMismatch'
      }
      $expected[$row.Result]++
    }
  }
  $executed = $expected.Passed + $expected.Failed + $expected.Skipped + $expected.Investigate
  if (($counts.passed + $counts.failed) -eq 0 -or $counts.total -ne $executed -or $root.SelectNodes('.//test-case').Count -ne $counts.total -or
      $counts.passed -lt $expected.Passed -or $counts.failed -lt $expected.Failed -or
      ($counts.skipped + $counts.inconclusive) -lt $expected.Skipped -or
      ($counts.passed + $counts.failed + $counts.skipped + $counts.inconclusive) -ne $counts.total) {
    throw 'assessment.pesterEngineCountMismatch'
  }
  return [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes))
}


function ConvertFrom-Maester300PesterProfile {
  param([Parameter(Mandatory)][byte[]]$Bytes)

  $document = $null
  try {
    # JsonDocument rejects comments and trailing commas by default. Keep
    # identical UTF-8 and array semantics for staged and checked-out bytes.
    $document = [Text.Json.JsonDocument]::Parse([ReadOnlyMemory[byte]]::new($Bytes))
    $root = $document.RootElement
    if ($root.ValueKind -ne 'Array' -or $root.GetArrayLength() -eq 0) { throw }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $ids = foreach ($element in $root.EnumerateArray()) {
      if ($element.ValueKind -ne 'String') { throw }
      $id = $element.GetString()
      if ($id -cnotmatch '\A[a-zA-Z][a-zA-Z0-9_-]*(\.[a-zA-Z0-9_-]+)+\z' -or !$seen.Add($id)) { throw }
      $id
    }
    return ,([string[]]$ids)
  } catch { throw 'assessment.expectedPesterIdsInvalid' }
  finally { if ($document) { $document.Dispose() } }
}

function Get-Maester300CustomProfile {
  param([Parameter(Mandatory)][string]$ProjectRoot)

  $root = Get-Item -LiteralPath (Join-Path $ProjectRoot 'Custom') -Force -ErrorAction SilentlyContinue
  $manifest = Get-Item -LiteralPath (Join-Path $ProjectRoot 'maester300-pester-ids.json') -Force -ErrorAction SilentlyContinue
  if ($root -isnot [IO.DirectoryInfo] -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      $manifest -isnot [IO.FileInfo] -or ($manifest.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'assessment.customProfileRequired: Commit a Custom folder and maester300-pester-ids.json to opt in.'
  }
  $files = @(Get-ChildItem -LiteralPath $root.FullName -Recurse -Force -ErrorAction Stop)
  if (@($files | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count -gt 0 -or
      @($files | Where-Object { $_ -is [IO.FileInfo] -and $_.Name -like '*.Tests.ps1' }).Count -eq 0) {
    throw 'assessment.customProfileInvalid'
  }

  $ids = ConvertFrom-Maester300PesterProfile -Bytes ([IO.File]::ReadAllBytes($manifest.FullName))
  [pscustomobject]@{ TestsPath = $root.FullName; ExpectedPesterIds = [string[]]$ids }
}

function Invoke-Maester300WithEngineEvidence {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][hashtable]$Parameters,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string[]]$ExpectedPesterIds,
    [ref]$VerifiedEngineSha256,
    [ref]$VerifiedNativePlan
  )

  $directory = Get-Item -LiteralPath $OutputDirectory -Force -ErrorAction Stop
  if ($directory -isnot [IO.DirectoryInfo] -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      @(Get-ChildItem -LiteralPath $OutputDirectory -Force -ErrorAction Stop).Count -ne 0) {
    throw 'assessment.outputNotFresh'
  }
  $witness = Join-Path $OutputDirectory 'pester-engine.xml'
  $pester = New-PesterConfiguration
  $pester.TestResult.Enabled = $true
  $pester.TestResult.OutputFormat = 'NUnit3'
  $pester.TestResult.OutputPath = $witness
  $pester.Output.CIFormat = 'None'

  if ($null -eq $VerifiedNativePlan) {
    $output = @(Maester\Invoke-Maester @Parameters -PesterConfiguration $pester -OutputFolder $OutputDirectory -OutputFolderFileName assessment -PassThru 2>&1)
  } else {
    # The locked engine expands a family only at execution. Observe its plan and
    # expansion in this invocation's local scope. Forward the original arguments
    # unchanged, never replay discovery and never retain tenant objects.
    $VerifiedNativePlan.Value = $null
    $capture = @{
      RunId = $Parameters.Config.Metadata.RunId
      Controls = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
      Families = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    }
    $module = Get-Module Maester
    if (@($module).Count -ne 1 -or $module.Version -ne [version]'3.0.0') { throw 'assessment.v3.invalidModule' }
    $output = @(& $module {
      param($capture, $options, $config, $folder)
      $invokePlan = (Get-Command Invoke-MtNativePlan -CommandType Function).ScriptBlock
      $expandFamily = (Get-Command Expand-MtTestFamily -CommandType Function).ScriptBlock
      function Invoke-MtNativePlan {
        param($Plan, $RunConfig, $Selection, $Verbosity)
        foreach ($item in $Plan) {
          if ($item.Test.BuiltIn) {
            $capture.Controls.Add($item.Test.Id, @{
              Disposition = $item.Disposition
              Reason = $item.ReasonCode
              ExactlyNamed = $item.ExactlyNamed
              InstanceSource = $item.Test.InstanceSource
            })
          }
        }
        & $invokePlan @PSBoundParameters
      }
      function Expand-MtTestFamily {
        param($PlanRow, $Module, $RunConfig, $Selection)
        $expanded = & $expandFamily @PSBoundParameters
        if ($PlanRow.Test.BuiltIn) {
          $parent = $PlanRow.Test.Id
          $ids = [string[]]@(foreach ($instance in $expanded.Instances) { "$parent.$($instance.Id)" })
          # An instance disabled by config, an error or a provider skip must
          # never shrink membership, even if every remaining child passes.
          $empty = $ids.Count -eq 0 -and $expanded.Rows.Count -eq 1 -and
            $expanded.Rows[0].Id -ceq $parent -and $expanded.Rows[0].Result -ceq 'Skipped' -and
            $expanded.Rows[0].ReasonCode -ceq 'NoInstances'
          $capture.Families.Add($parent, @{
            Ids = $ids
            Empty = $empty
            Complete = $empty -or ($ids.Count -gt 0 -and $expanded.Rows.Count -eq 0)
          })
        }
        return $expanded
      }
      Invoke-Maester @options -PesterConfiguration $config -OutputFolder $folder -OutputFolderFileName assessment -PassThru
    } $capture $Parameters $pester $OutputDirectory 2>&1)
    if ($capture.Controls.Count -eq 0) { throw 'assessment.nativePlanMissing' }
  }
  if (@($output | Where-Object { $_ -is [Management.Automation.ErrorRecord] }).Count -gt 0) {
    throw 'assessment.emittedError'
  }
  if ($output.Count -ne 1 -or $null -eq $output[0] -or
      -not $output[0].PSObject.Properties['Tests'] -or $output[0].Tests -isnot [array]) {
    throw 'assessment.resultMissingOrAmbiguous'
  }

  $engineHash = Assert-MaesterPesterEngineEvidence -Path $witness -Rows $output[0].Tests
  if ($PSBoundParameters.ContainsKey('ExpectedPesterIds')) {
    $expected = [Collections.Generic.HashSet[string]]::new([string[]]$ExpectedPesterIds, [StringComparer]::Ordinal)
    $executed = @($output[0].Tests | Where-Object { $_.Format -ceq 'Pester' -and $_.Result -cin @('Passed', 'Failed') })
    $actual = [string[]]@($executed | ForEach-Object { $_.Id })
    if ($expected.Count -eq 0 -or $actual.Count -ne $expected.Count -or -not $expected.SetEquals($actual)) {
      throw 'assessment.pesterMembershipMismatch'
    }
  }
  $allowedFiles = @('assessment.html', 'assessment.json', 'assessment.md', 'assessment-summary.md', 'pester-engine.xml')
  foreach ($file in Get-ChildItem -LiteralPath $OutputDirectory -Force -ErrorAction Stop) {
    if ($file -isnot [IO.FileInfo] -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $file.Name -cnotin $allowedFiles) {
      throw 'assessment.unexpectedOutput'
    }
  }
  if ($null -ne $VerifiedNativePlan) { $VerifiedNativePlan.Value = $capture }
  if ($null -ne $VerifiedEngineSha256) { $VerifiedEngineSha256.Value = $engineHash }
  return $output[0]
}

function Assert-Maester300GraphContext {
  param($Context)

  if ($null -eq $Context -or -not $Context.PSObject.Properties['Scopes'] -or
      @($Context.Scopes).Count -eq 0 -or
      @($Context.Scopes | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
    throw 'assessment.capabilityEvidenceUnavailable'
  }
  if ('ReportSettings.ReadWrite.All' -in $Context.Scopes) {
    throw 'assessment.reportSettingsWriteRequiresExplicitOptIn'
  }
}

function Assert-Maester300PrivateAdoProject {
  $collection = $null
  $projectId = [guid]::Empty
  if (-not [uri]::TryCreate($env:SYSTEM_COLLECTIONURI, [UriKind]::Absolute, [ref]$collection) -or
      $collection.Scheme -cne 'https' -or -not $collection.IsDefaultPort -or
      $collection.UserInfo -or $collection.Query -or $collection.Fragment -or
      ($collection.Host -cne 'dev.azure.com' -and $collection.Host -cnotmatch '^[a-z0-9-]+\.visualstudio\.com$') -or
      -not [guid]::TryParseExact($env:SYSTEM_TEAMPROJECTID, 'D', [ref]$projectId) -or
      $projectId -eq [guid]::Empty -or [string]::IsNullOrWhiteSpace($env:SYSTEM_ACCESSTOKEN)) {
    throw 'assessment.projectPrivacyUnverified'
  }
  $uri = "$($collection.AbsoluteUri.TrimEnd('/'))/_apis/projects/${projectId}?api-version=7.1"
  $project = Invoke-RestMethod -Method Get -Uri $uri -Authentication Bearer `
    -Token (ConvertTo-SecureString $env:SYSTEM_ACCESSTOKEN -AsPlainText -Force) -MaximumRedirection 0 -ErrorAction Stop
  $returnedProjectId = [guid]::Empty
  if ($null -eq $project -or -not $project.PSObject.Properties['id'] -or
      -not [guid]::TryParseExact($project.id, 'D', [ref]$returnedProjectId) -or $returnedProjectId -ne $projectId -or
      -not $project.PSObject.Properties['visibility'] -or $project.visibility -ine 'private') {
    throw 'assessment.projectPrivacyUnverified'
  }
}

function Get-Maester300ArchiveTarget {
  param([string]$Name, [string]$TenantId, [string]$SubscriptionId)

  # Compare the runner arguments with setup's literal task environment, not
  # another expansion of the pipeline variables.
  $resource = $env:MAESTER300_ARCHIVE_ID
  $exact = [StringComparer]::Ordinal
  foreach ($value in $TenantId, $SubscriptionId) {
    $parsed = [guid]::Empty
    if ($value.Length -ne 36 -or -not [guid]::TryParseExact($value, 'D', [ref]$parsed) -or $parsed -eq [guid]::Empty) {
      throw 'assessment.archiveBindingInvalid'
    }
  }
  if ($Name -cnotmatch '^[a-z0-9]{3,24}\z' -or -not $exact.Equals($Name, $env:MAESTER300_ARCHIVE_NAME) -or
      -not $exact.Equals($TenantId, $env:MAESTER300_ARCHIVE_TENANT) -or
      -not $exact.Equals($SubscriptionId, $env:MAESTER300_ARCHIVE_SUBSCRIPTION) -or
      $resource -cnotmatch "^/subscriptions/$SubscriptionId/resourceGroups/[a-zA-Z0-9_.()-]{1,90}(?<!\.)/providers/Microsoft\.Storage/storageAccounts/$Name\z") {
    throw 'assessment.archiveBindingInvalid'
  }
  [pscustomobject]@{
    Name = $Name
    TenantId = $TenantId
    SubscriptionId = $SubscriptionId
    ResourceId = $resource
    Endpoint = "https://$Name.blob.core.windows.net/"
  }
}

function Assert-Maester300PrivateArchive {
  param([Parameter(Mandatory)]$Target)
  $ErrorActionPreference = 'Stop'
  $bound = Get-Maester300ArchiveTarget -Name $Target.Name -TenantId $Target.TenantId -SubscriptionId $Target.SubscriptionId
  $exact = [StringComparer]::Ordinal
  if (-not $exact.Equals($bound.ResourceId, $Target.ResourceId) -or -not $exact.Equals($bound.Endpoint, $Target.Endpoint)) {
    throw 'assessment.archiveBindingInvalid'
  }
  $context = Get-AzContext -ErrorAction Stop
  $guidEquals = [StringComparer]::OrdinalIgnoreCase
  if (-not $guidEquals.Equals($context.Tenant.Id, $bound.TenantId) -or
      -not $guidEquals.Equals($context.Subscription.Id, $bound.SubscriptionId)) {
    throw 'assessment.archiveContextMismatch'
  }
  $arm = @{
    Method = 'Get'
    Authentication = 'Bearer'
    Token = (Get-AzAccessToken -ResourceUrl 'https://management.azure.com/' -TenantId $bound.TenantId -AsSecureString -ErrorAction Stop).Token
    MaximumRedirection = 0
    MaximumRetryCount = 0
    ErrorAction = 'Stop'
  }
  $root = 'https://management.azure.com'
  $subscription = Invoke-RestMethod @arm -Uri "$root/subscriptions/$($bound.SubscriptionId)?api-version=2022-12-01"
  if ($null -eq $subscription -or $subscription.GetType() -ne [System.Management.Automation.PSCustomObject] -or
      -not $guidEquals.Equals($subscription.subscriptionId, $bound.SubscriptionId) -or
      -not $guidEquals.Equals($subscription.tenantId, $bound.TenantId) -or -not $exact.Equals($subscription.state, 'Enabled')) {
    throw 'assessment.archiveSubscriptionMismatch'
  }
  $account = Invoke-RestMethod @arm -Uri "$root$($bound.ResourceId)?api-version=2023-05-01"
  if ($null -eq $account -or $account.GetType() -ne [System.Management.Automation.PSCustomObject] -or
      -not $exact.Equals($account.id, $bound.ResourceId) -or
      -not $exact.Equals($account.type, 'Microsoft.Storage/storageAccounts') -or -not $exact.Equals($account.name, $bound.Name) -or
      $account.properties.allowBlobPublicAccess -isnot [bool] -or $account.properties.allowBlobPublicAccess -or
      -not $exact.Equals($account.properties.primaryEndpoints.blob, $bound.Endpoint)) {
    throw 'assessment.archiveAccountMismatch'
  }
  $containerId = "$($bound.ResourceId)/blobServices/default/containers/archive"
  $container = Invoke-RestMethod @arm -Uri "$root$($containerId)?api-version=2023-05-01"
  if ($null -eq $container -or $container.GetType() -ne [System.Management.Automation.PSCustomObject] -or
      -not $exact.Equals($container.id, $containerId) -or
      -not $exact.Equals($container.name, 'archive') -or
      -not $exact.Equals($container.type, 'Microsoft.Storage/storageAccounts/blobServices/containers') -or
      -not $exact.Equals($container.properties.publicAccess, 'None')) {
    throw 'assessment.archiveContainerMismatch'
  }
}

function Publish-Maester300Archive {
  param([Parameter(Mandatory)]$Target, [hashtable]$ReportFiles, [hashtable]$Artifact)
  $ErrorActionPreference = 'Stop'
  $runId = $Artifact.RunId
  $blob = [IO.Path]::GetFileName($ReportFiles.ArchivePath)
  if ($runId -cnotmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\z' -or
      $blob -cnotmatch "^maester-report-[0-9]{8}-[0-9]{6}-$runId\.html\.gz\z") {
    throw 'assessment.archiveBindingInvalid'
  }

  $token = (Get-AzAccessToken -ResourceUrl 'https://storage.azure.com/' -TenantId $Target.TenantId -AsSecureString -ErrorAction Stop).Token
  Assert-Maester300PrivateArchive -Target $Target
  Assert-Maester300PublicationFiles @ReportFiles
  Assert-Maester300Artifact @Artifact
  # Send the checked byte array, never reopen the file for the upload.
  $snapshot = Assert-RegularArtifactBytes -Path $ReportFiles.ArchivePath -ExpectedSha256Hex $ReportFiles.ArchiveSha256 -FailureCode 'assessment.archiveStagingMismatch'
  $request = @{
    Uri = "$($Target.Endpoint)archive/$blob"
    Authentication = 'Bearer'
    Token = $token
    MaximumRedirection = 0
    MaximumRetryCount = 0
    SkipHttpErrorCheck = $true
    ErrorAction = 'Stop'
  }
  $headers = @{
    'x-ms-version' = '2021-12-02'
    'x-ms-date' = [datetime]::UtcNow.ToString('R')
    'x-ms-client-request-id' = $runId
    'x-ms-blob-type' = 'BlockBlob'
    'If-None-Match' = '*'
  }

  # Retain a reconciliation key in the job log even if the worker dies or the
  # runner deletes its private staging folder. Never log tokens or response text.
  $binding = "$($Target.TenantId)|$($Target.ResourceId)/blobServices/default/containers/archive"
  $receipt = [ordered]@{
    runId = $runId
    targetSha256 = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($binding)))
    blob = "archive/$blob"
    sha256 = $snapshot.Sha256
    outcome = 'attempt'
    putStatus = $null
    etag = $null
    getStatus = $null
    readSha256 = $null
  }
  Write-Host "MAESTER300_ARCHIVE=$(ConvertTo-Json $receipt -Compress)"
  $receipt.outcome = 'writeUnknown'
  try {
    $created = Invoke-WebRequest @request -Method Put -Headers $headers -ContentType 'application/gzip' -Body $snapshot.Bytes
    if ($created.StatusCode -isnot [int]) { throw 'assessment.archiveWriteUnverified' }
    $receipt.putStatus = $created.StatusCode
    if ($receipt.putStatus -in 409,412) {
      $receipt.outcome = 'collision'
      throw 'assessment.archiveCollision'
    }
    if ($receipt.putStatus -ne 201) { throw 'assessment.archiveWriteUnverified' }
    $tags = @($created.Headers['ETag'])
    if ($tags.Count -ne 1 -or $tags[0] -isnot [string] -or $tags[0] -cnotmatch '^"0x[0-9a-fA-F]{1,32}"\z') { throw 'assessment.archiveWriteUnverified' }
    $receipt.etag = $tags[0]
    $receipt.outcome = 'readbackUnknown'
    $readHeaders = @{
      'x-ms-version' = '2021-12-02'
      'x-ms-date' = [datetime]::UtcNow.ToString('R')
      'If-Match' = $receipt.etag
    }
    $read = Invoke-WebRequest @request -Method Get -Headers $readHeaders
    if ($read.StatusCode -isnot [int]) { throw 'assessment.archiveReadbackUnverified' }
    $receipt.getStatus = $read.StatusCode
    $readTags = @($read.Headers['ETag'])
    if ($receipt.getStatus -ne 200 -or $readTags.Count -ne 1 -or -not [StringComparer]::Ordinal.Equals($readTags[0], $receipt.etag)) {
      throw 'assessment.archiveReadbackUnverified'
    }
    $actual = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($read.RawContentStream.ToArray()))
    $receipt.readSha256 = $actual
    if ($actual -cne $snapshot.Sha256) {
      $receipt.outcome = 'digestMismatch'
      throw 'assessment.reportReadbackMismatch:archive'
    }
    $receipt.outcome = 'verified'
  } catch {
    # A lost acknowledgement is not evidence of absence. No retry, alternate
    # name, overwrite, rollback or automatic adoption of a preexisting object.
    switch ($receipt.outcome) {
      'collision' { throw 'assessment.archiveCollision' }
      'digestMismatch' { throw 'assessment.reportReadbackMismatch:archive' }
      'readbackUnknown' { throw 'assessment.archiveReadbackUnverified' }
      default { throw 'assessment.archiveWriteUnverified' }
    }
  } finally {
    Write-Host "MAESTER300_ARCHIVE=$(ConvertTo-Json $receipt -Compress)"
  }
}

function Assert-Maester300FileDigest {
  param([string]$Path, [string]$ExpectedSha256, [string]$FailureCode)

  $file = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  if ($file -isnot [IO.FileInfo] -or $file.LinkType -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Length -le 0 -or
      -not [string]::Equals((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop).Hash,
        $ExpectedSha256, [StringComparison]::OrdinalIgnoreCase)) {
    throw $FailureCode
  }
}

function Assert-Maester300PublicationFiles {
  param([string]$ReportPath, [string]$LatestPath, [string]$ReportSha256, [string]$ArchivePath, [string]$ArchiveSha256)

  Assert-Maester300FileDigest -Path $ReportPath -ExpectedSha256 $ReportSha256 -FailureCode 'assessment.reportStagingMismatch'
  Assert-Maester300FileDigest -Path $LatestPath -ExpectedSha256 $ReportSha256 -FailureCode 'assessment.reportStagingMismatch'
  if ($ArchivePath) {
    Assert-Maester300FileDigest -Path $ArchivePath -ExpectedSha256 $ArchiveSha256 -FailureCode 'assessment.archiveStagingMismatch'
  }
}

function New-Maester300ReportArchive {
  param([byte[]]$ReportBytes, [string]$ExpectedReportSha256, [string]$ArchivePath)

  # Derive the archive and its digest from verified memory, never from a
  # staged path that may have changed after validation.
  if (-not $ReportBytes -or [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($ReportBytes)) -cne $ExpectedReportSha256) {
    throw 'assessment.reportStagingMismatch'
  }
  $stream = [IO.MemoryStream]::new()
  try {
    $gzip = [IO.Compression.GZipStream]::new($stream, [IO.Compression.CompressionMode]::Compress, $true)
    try { $gzip.Write($ReportBytes, 0, $ReportBytes.Length) }
    finally { $gzip.Dispose() }
    $archive = $stream.ToArray()
    $archiveSha256 = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($archive))
    [IO.File]::WriteAllBytes($ArchivePath, $archive)
    return $archiveSha256
  }
  finally { $stream.Dispose() }
}

# Only verified files enter this directory. Maester's Markdown and any other
# working files remain outside the path consumed by the pipeline tasks.
function New-Maester300Artifact {
  [CmdletBinding()]
  param($Evidence, [string]$EngineSha256, [string]$OutputDirectory, $ReportFiles)

  $archiveName = [IO.Path]::GetFileName($ReportFiles.ArchivePath)
  $files = [ordered]@{
    'assessment.html' = $Evidence.ReportSha256
    'assessment.json' = $Evidence.JsonSha256
    'assessment-junit.xml' = $Evidence.JunitSha256
    'pester-engine.xml' = $EngineSha256
    'latest.html' = $Evidence.ReportSha256
    $archiveName = $ReportFiles.ArchiveSha256
  }
  $directory = Join-Path $OutputDirectory 'verified'
  $null = New-Item -ItemType Directory -Path $directory -ErrorAction Stop
  foreach ($name in $files.Keys) {
    $snapshot = Assert-RegularArtifactBytes -Path (Join-Path $OutputDirectory $name) `
      -ExpectedSha256Hex $files[$name] -FailureCode 'assessment.artifactMismatch'
    [IO.File]::WriteAllBytes((Join-Path $directory $name), $snapshot.Bytes)
  }
  $manifest = [ordered]@{ RunId = $Evidence.RunId; Files = $files } | ConvertTo-Json -Compress
  $bytes = [Text.Encoding]::UTF8.GetBytes($manifest)
  [IO.File]::WriteAllBytes((Join-Path $directory 'manifest.json'), $bytes)
  return @{
    Directory = $directory
    RunId = $Evidence.RunId
    ManifestSha256 = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes))
  }
}

function Assert-Maester300Artifact {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][string]$RunId,
    [Parameter(Mandatory)][string]$ManifestSha256
  )
  $ErrorActionPreference = 'Stop'
  $root = Get-Item -LiteralPath $Directory -Force
  $failure = 'assessment.artifactMismatch'
  if ($root -isnot [IO.DirectoryInfo] -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      $RunId -cnotmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z') { throw $failure }
  $snapshot = Assert-RegularArtifactBytes -Path (Join-Path $Directory 'manifest.json') `
    -ExpectedSha256Hex $ManifestSha256 -FailureCode $failure
  $manifest = [Text.Encoding]::UTF8.GetString($snapshot.Bytes) | ConvertFrom-Json -AsHashtable
  if (-not [StringComparer]::Ordinal.Equals($RunId, $manifest.RunId) -or
      $manifest.Files -isnot [Collections.IDictionary] -or $manifest.Files.Count -ne 6) { throw $failure }

  $expected = [Collections.Generic.HashSet[string]]::new([string[]]@(
    'assessment.html', 'assessment.json', 'assessment-junit.xml', 'pester-engine.xml', 'latest.html'
  ), [StringComparer]::Ordinal)
  $archives = @($manifest.Files.Keys | Where-Object { $_ -cmatch "^maester-report-[0-9]{8}-[0-9]{6}-$RunId\.html\.gz\z" })
  if ($archives.Count -ne 1) { throw $failure }
  $null = $expected.Add($archives[0])
  if (-not $expected.SetEquals([string[]]$manifest.Files.Keys)) { throw $failure }
  $null = $expected.Add('manifest.json')
  $entries = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction Stop)
  if ($entries.Count -ne $expected.Count -or -not $expected.SetEquals([string[]]$entries.Name)) { throw $failure }
  foreach ($name in $manifest.Files.Keys) {
    Assert-Maester300FileDigest -Path (Join-Path $Directory $name) -ExpectedSha256 $manifest.Files[$name] -FailureCode $failure
  }
}

Export-ModuleMember -Function ConvertFrom-Maester300PesterProfile, New-Maester300Artifact, Assert-Maester300Artifact, Get-Maester300PinnedCatalog, Assert-Maester300GraphContext, Assert-Maester300PrivateAdoProject, Get-Maester300ArchiveTarget, Assert-Maester300PrivateArchive, Publish-Maester300Archive, Assert-Maester300PublicationFiles, New-Maester300ReportArchive, Get-Maester300ExcludedTestIdsForDisabledWorkloads, Get-Maester300CustomProfile, Get-MaesterAssessmentEvidence, Invoke-Maester300WithEngineEvidence
