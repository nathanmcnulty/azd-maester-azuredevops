# Exercise the shipped ADO module on the small Graph fixture, never the deployable runner.
$ids = @('MT.1068','MT.1069','MT.1070','MT.1024','MT.1059','MT.1033','DISA.V-267303','EIDSCA.AP08')
$audited = $profile.Rules.controls.id
$fixture = @($catalog.Tests.Where({ $_.Id -cin $ids }))
$withSix = @($catalog.Tests.Where({ $_.Id -cin ($ids + $audited) }))
if ($fixture.Count -ne 8 -or $withSix.Count -ne 14) { throw 'fixture.membership' }
$baseline = Get-Maester300ExcludedTestIdsForDisabledWorkloads -Catalog $catalog
if ($baseline.Count -ne 201 -or @($withSix.Id.Where({ $_ -cin $baseline })).Count) { throw 'fixture.selection' }

# Negative controls have their own run IDs and no synthetic approval.
$runId = [guid]::NewGuid().ToString('D')
$active = $withSix.Id
if ($Case -ceq 'Handoff') {
  $review = New-AdoReview @options -OptIn
  $runId = $review.Subject.runId
  $active = @($withSix.Id.Where({ $_ -cnotin $review.Decisions.id }))
  if ($active.Count -ne 8 -or 'EIDSCA.AP08' -cnotin $active) { throw 'fixture.delta' }
} elseif ($Case -ceq 'Conditional') {
  # Isolate the conditional skip from the inherent failures.
  $active = $fixture.Id
}

$custom = New-Item -ItemType Directory -Path "$Workspace/witness/Custom"
@'
Describe 'Independent ADO rehearsal witness' {
  It 'FIXTURE.1001: Synthetic policy finding' { $false | Should -BeTrue }
}
'@ | Set-Content -LiteralPath "$custom/Fixture.Tests.ps1"
Set-Content -LiteralPath "$Workspace/witness/maester300-pester-ids.json" -Value '["FIXTURE.1001"]'
$witness = Get-Maester300CustomProfile -ProjectRoot "$Workspace/witness"
if ($witness.ExpectedPesterIds.Count -ne 1 -or $witness.ExpectedPesterIds[0] -cne 'FIXTURE.1001') { throw 'fixture.witness' }
$output = (New-Item -ItemType Directory -Path "$Workspace/output").FullName
$parameters = @{
  Path = $witness.TestsPath
  Config = @{ Metadata = @{ RunId = $runId }; Environment = @{ Licenses = @('ATP_ENTERPRISE') } }
  ExcludeTestId = @($catalog.Tests.Id.Where({ $_ -cnotin $active }))
  SkipPack = $true; SkipGraphConnect = $true; NonInteractive = $true; NoLogo = $true
  DisableTelemetry = $true; SkipVersionCheck = $true; OutputMode = 'Plain'; WarningAction = 'SilentlyContinue'
}
$capture = $engineHash = $null
$invoke = @{
  Parameters = $parameters; OutputDirectory = $output; ExpectedPesterIds = $witness.ExpectedPesterIds
  VerifiedNativePlan = [ref]$capture; VerifiedEngineSha256 = [ref]$engineHash
}
$result = Invoke-Maester300WithEngineEvidence @invoke
$junit = "$output/assessment-junit.xml"
& $module {
  param($Rows, $Path)
  Export-MtTestResultXml -MaesterResults $Rows -Path $Path -Format JUnitXml -ErrorAction Stop
} $result $junit
$gate = @{
  Output = @($result); NativePlan = $capture; RunId = $runId; OutputDirectory = $output; JunitPath = $junit
  ExpectedTenantIds = @($subject.tenant); EnabledWorkloads = @('Graph')
}
if ($capture.RunId -cne $runId -or $capture.Controls.Count -ne 914 -or $result.ErrorCount -or
    $result.Tests.Count -ne 916 -or (Get-ReviewHash (Read-ReviewBytes "$output/pester-engine.xml")) -cne $engineHash) {
  throw 'fixture.capture'
}
Write-Host "run=$runId nativePlan=914 projectedRows=916 NUnit3=$engineHash"
foreach ($id in ($audited + 'EIDSCA.AP08')) {
  $row = $result.Tests.Where({ $_.Id -ceq $id })
  $decision = $capture.Controls[$id]
  Write-Host "$id | $($decision.Disposition) | $($row[0].Result) | $($row[0].ReasonCode)"
  if ($row.Count -ne 1 -or $row[0].Format -cne 'Native') { throw 'fixture.row' }
  if ($id -cnotin $active) {
    if ($decision.Disposition -cne 'NotRun' -or $decision.Reason -cne 'ExcludedById' -or
        $row[0].Result -cne 'NotRun' -or $row[0].ReasonCode -cne 'ExcludedById') { throw 'fixture.exclusion' }
  } elseif ($decision.Disposition -cne 'Run') { throw 'fixture.prerequisite' }
  elseif ($id -cin $audited -or $Case -ceq 'Conditional') {
    if ($row[0].Result -cne 'Skipped' -or $row[0].ReasonCode -cne 'TestSkipped') { throw 'fixture.skip' }
  } elseif ($row[0].Result -cne 'Passed') { throw 'fixture.conditional' }
}
if ($Case -cne 'Handoff') {
  Assert-Blocked "strict $Case" { Get-MaesterAssessmentEvidence @gate -Catalog $withSix } 'assessment.unclassifiedFailure'
} else {
  # Prove the real gate still rejects exemptions in its Graph membership.
  Assert-Blocked 'unchanged Graph gate including six' { Get-MaesterAssessmentEvidence @gate -Catalog $withSix } 'assessment.workloadNotExecuted:Graph'
  Assert-Blocked 'full catalog' { Get-MaesterAssessmentEvidence @gate -Catalog $catalog } 'assessment.workloadNotExecuted:Graph'
  . "$PSScriptRoot/Handoff.ps1"
}
