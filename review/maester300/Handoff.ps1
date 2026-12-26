# Test-only Graph projection. The production catalog gate must already have rejected
# this run. No verified directory from here is ever a pipeline publication input.
function Assert-FixtureProjection($Result, $Plan, $Review) {
  if ($Plan.RunId -cne $Review.Subject.runId -or $Result.RunMetadata.RunId -cne $Plan.RunId -or
      $Plan.Controls.Count -ne 914 -or $Plan.Families.Count -ne 2 -or $Result.Tests.Count -ne 916) { throw 'fixture.run' }
  $rows = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  foreach ($row in $Result.Tests) { $rows.Add($row.Id, $row) }
  $customRow = $rows['FIXTURE.1001']
  if (-not $customRow -or $customRow.Format -cne 'Pester' -or $customRow.Source -cne 'Custom' -or
      $customRow.ScriptBlockFile -cne "$custom/Fixture.Tests.ps1" -or $customRow.Result -cne 'Failed') {
    throw 'fixture.custom'
  }
  foreach ($entry in $catalog.Tests) {
    $decision = $Plan.Controls[$entry.Id]
    $reason = if ($entry.Id -cnotin $ids) { 'ExcludedById' }
      elseif ($entry.Id -ceq 'DISA.V-267303') { 'Preview' }
      elseif ($entry.Id -ceq 'MT.1033') { 'LongRunning' }
      else { $null }
    $status = if ($reason) { 'NotRun' } else { 'Run' }
    if (-not $decision -or $decision.ExactlyNamed -or $decision.Disposition -cne $status -or
        $decision.Reason -cne $reason -or [string]$decision.InstanceSource -cne [string]$entry.InstanceSource) {
      throw "fixture.plan/$($entry.Id)"
    }
    $members = @($entry.Id)
    if ($entry.Id -ceq 'MT.1024') {
      $family = $Plan.Families[$entry.Id]
      $members = @('MT.1024.one','MT.1024.two')
      if (-not $family.Complete -or $family.Empty -or ($family.Ids -join ',') -cne ($members -join ',')) { throw 'fixture.children' }
    }
    if ($entry.Id -ceq 'MT.1059') {
      $family = $Plan.Families[$entry.Id]
      if (-not $family.Complete -or -not $family.Empty -or $family.Ids.Count) { throw 'fixture.empty' }
      $reason = 'NoInstances'
    }
    foreach ($member in $members) {
      $row = $rows[$member]
      $parent = if ($entry.InstanceSource) { $entry.Id }
      $instance = if ($member -cne $entry.Id) { $member }
      $outcome = if ($reason -ceq 'NoInstances') { 'Skipped' } elseif ($reason) { 'NotRun' } else { 'Passed' }
      if (-not $row -or $row.Format -cne 'Native' -or $row.Source -cne $entry.Source -or
          $row.ScriptBlockFile -cne $entry.File -or $row.Result -cne $outcome -or
          -not [object]::Equals($row.ReasonCode, $reason) -or -not [object]::Equals($row.ParentId, $parent) -or
          -not [object]::Equals($row.InstanceId, $instance)) { throw "fixture.row/$member" }
    }
  }
}

Assert-FixtureProjection $result $capture $review
$disk = Get-Content -LiteralPath "$output/assessment.json" -Raw | ConvertFrom-Json
Assert-FixtureProjection $disk $capture $review
$witnessXml = [xml][IO.File]::ReadAllText("$output/pester-engine.xml")
$cases = $witnessXml.SelectNodes('//test-case')
if ($cases.Count -ne 1 -or $cases[0].GetAttribute('methodname') -cne 'FIXTURE.1001: Synthetic policy finding' -or
    $cases[0].GetAttribute('result') -cne 'Failed') { throw 'fixture.witnessMismatch' }

# Same unchanged ADO assessment and handoff helpers as the existing bounded qualification fixture.
$otherRun = $gate.Clone()
$otherRun.RunId = (Get-ReviewSubject 1).runId
Assert-Blocked 'wrong assessment run' { Get-MaesterAssessmentEvidence @otherRun -Catalog $fixture } 'assessment.runIdMismatch'
$report = $null
$evidence = Get-MaesterAssessmentEvidence @gate -Catalog $fixture -VerifiedReportBytes ([ref]$report)
if ($evidence.Workloads.Graph.ExecutedCount -ne 6 -or $evidence.Counts.FailedCount -ne 1 -or
    $evidence.Counts.PassedCount -ne 6 -or $evidence.Counts.SkippedCount -ne 1) { throw 'fixture.tally' }
$files = @{
  ReportPath = "$output/assessment.html"; ReportSha256 = $evidence.ReportSha256
  LatestPath = "$output/latest.html"; ArchivePath = "$output/maester-report-20260101-000000-$runId.html.gz"
}
# This file is private to a new, disposable output directory.
[IO.File]::WriteAllBytes($files.LatestPath, $report)
$files.ArchiveSha256 = New-Maester300ReportArchive -ReportBytes $report -ExpectedReportSha256 $files.ReportSha256 -ArchivePath $files.ArchivePath
Assert-Maester300PublicationFiles @files
$artifact = New-Maester300Artifact -Evidence $evidence -EngineSha256 $engineHash -OutputDirectory $output -ReportFiles $files
Assert-Maester300Artifact @artifact

# Keep the decision receipt outside the six-file artifact. The caller separately
# retains its digest, never supplied by the files being checked.
$receipt = [ordered]@{
  Schema = 'ado65-rehearsal-v1'; ReviewOnly = $true; CoverageClaim = $false
  Subject = $review.Subject; ProfileSha256 = $review.ProfileSha256; PacketSha256 = $review.PacketSha256
  PlanSha256 = $review.PlanSha256; BoundedNativeIds = $ids
  RunId = $artifact.RunId; ManifestSha256 = $artifact.ManifestSha256
  WitnessId = 'FIXTURE.1001'; WitnessSha256 = $engineHash
  ExecutedNative = $evidence.Workloads.Graph.ExecutedCount; ReportSha256 = $files.ReportSha256
}
$receiptPin = Get-RecordHash $receipt
$receiptPath = "$Workspace/handoff.json"
Write-ReviewJson $receiptPath $receipt

function Assert-FixtureHandoff {
  $saved = Read-ReviewRecord $receiptPath $receiptPin
  $bound = Read-ReviewDecisions $subject 0 (Get-ReviewProfile $archive) $directory
  if ((Get-RecordHash $saved.Subject) -cne $bound.Binding -or $saved.RunId -cne $bound.Subject.runId -or
      $saved.PacketSha256 -cne $bound.PacketSha256 -or $saved.ProfileSha256 -cne $bound.ProfileSha256 -or
      $saved.PlanSha256 -cne $review.PlanSha256 -or $saved.WitnessSha256 -cne $engineHash -or
      $saved.WitnessId -cne 'FIXTURE.1001' -or $saved.CoverageClaim -or -not $saved.ReviewOnly) {
    throw 'fixture.binding'
  }
  Assert-Maester300Artifact -Directory $artifact.Directory -RunId $saved.RunId -ManifestSha256 $saved.ManifestSha256
}
Assert-FixtureHandoff
Write-Host "Bounded Graph only | native=6 separate Pester finding=1 verified files=6 manifest=$($artifact.ManifestSha256) receipt=$receiptPin"

$child = $disk.Tests.Where({ $_.Id -ceq 'MT.1024.one' })[0]
$child.ParentId = 'MT.1059'
Assert-Blocked 'wrong family' { Assert-FixtureProjection $disk $capture $review } 'fixture.row/MT.1024.one'
$child.ParentId = 'MT.1024'
$marker = $disk.Tests.Where({ $_.Id -ceq 'CISA.MS.EXO.14.4' })[0]
$marker.ReasonCode = 'TestSkipped'
Assert-Blocked 'changed exclusion' { Assert-FixtureProjection $disk $capture $review } 'fixture.row/CISA.MS.EXO.14.4'
$marker.ReasonCode = 'ExcludedById'
$disk.Tests.Where({ $_.Id -ceq 'FIXTURE.1001' })[0].Id = 'FIXTURE.1002'
Assert-Blocked 'custom ID substitution' { Assert-FixtureProjection $disk $capture $review } 'fixture.custom'
$swap = Get-Content $receiptPath -Raw | ConvertFrom-Json -AsHashtable
$swap.Subject.build = 'another'
Write-ReviewJson $receiptPath $swap
Assert-Blocked 'changed receipt' { Assert-FixtureHandoff } 'review.digest'
Write-ReviewJson $receiptPath $receipt
$proofPath = "$directory/$($audited[0]).proof"
$proofBytes = Read-ReviewBytes $proofPath
try {
  [IO.File]::AppendAllText($proofPath, 'x')
  Assert-Blocked 'proof changed after assessment' { Assert-FixtureHandoff } 'review.manual'
} finally { [IO.File]::WriteAllBytes($proofPath, $proofBytes) }
foreach ($file in Get-ChildItem -LiteralPath $artifact.Directory -File) {
  $original = [IO.File]::ReadAllBytes($file.FullName)
  try {
    [IO.File]::AppendAllText($file.FullName, 'x')
    Assert-Blocked "changed $($file.Name)" { Assert-FixtureHandoff } 'assessment.artifactMismatch'
  } finally { [IO.File]::WriteAllBytes($file.FullName, $original) }
}
Assert-FixtureHandoff
