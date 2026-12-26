# First exercise the fixed registry, including attempts to replay a real fixture packet.
foreach ($field in $subject.Keys) {
  $changed = Get-ReviewSubject 0
  if ($field -ceq 'workloads') { $changed.workloads += 'Teams' }
  elseif ($field -ceq 'commit') { $changed.commit = 'eabe204993a57b65f1fd0c222ca6853764681a5a' }
  elseif ($field -ceq 'ref') { $changed.ref = $subject.ref.ToUpperInvariant() }
  else { $changed[$field] += 'x' }
  Assert-Blocked "changed $field" { Read-ReviewDecisions $changed 0 $profile $directory } 'review.subject'
}
Assert-Blocked 'cross-mask packet' { Read-ReviewDecisions (Get-ReviewSubject 1) 1 $profile $directory } 'review.digest'
$copy = "$Workspace/modified"
Copy-Item -LiteralPath $directory -Destination $copy -Recurse
Add-Content "$copy/packet.json" ' '
Assert-Blocked 'changed packet' { Read-ReviewDecisions $subject 0 $profile $copy } 'review.digest'
$first = $profile.Rules.controls[0].id
$proofPath = "$directory/$first.proof"
$proof = Read-ReviewBytes $proofPath
[IO.File]::WriteAllText($proofPath, 'changed')
Assert-Blocked 'artifact changed' { Read-ReviewDecisions $subject 0 $profile $directory } 'review.manual'
Remove-Item -LiteralPath $proofPath
Assert-Blocked 'artifact missing' { Read-ReviewDecisions $subject 0 $profile $directory } 'review.directory'
$null = New-Item -ItemType SymbolicLink -Path $proofPath -Target "$copy/$first.proof"
Assert-Blocked 'artifact link' { Read-ReviewDecisions $subject 0 $profile $directory } 'review.file'
Remove-Item -LiteralPath $proofPath
[IO.File]::WriteAllBytes($proofPath, $proof)

# Simulate even a trusted issuer signing invalid content. Pins are local to this call.
function Test-InvalidPacket($Name, $Mutation, $Expected) {
  $bad = "$Workspace/bad-$Name"
  Copy-Item -LiteralPath $directory -Destination $bad -Recurse
  $packet = Get-Content "$bad/packet.json" -Raw | ConvertFrom-Json -AsHashtable
  $record = Get-Content "$bad/$first.json" -Raw | ConvertFrom-Json -AsHashtable
  & $Mutation
  Write-ReviewJson "$bad/$first.json" $record
  $packet.decisions[0].evidenceSha256 = Get-RecordHash $record
  Write-ReviewJson "$bad/packet.json" $packet
  if ($Name -ceq 'duplicateKey') {
    $raw = (Get-ReviewJson $packet).Insert(1, '"owner":"other",')
    [IO.File]::WriteAllText("$bad/packet.json", $raw)
  }
  $testPin = Get-ReviewHash (Read-ReviewBytes "$bad/packet.json")
  function Get-ReviewPacketPin { $testPin }
  Assert-Blocked $Name { Read-ReviewDecisions $subject 0 $profile $bad } $Expected
}
Test-InvalidPacket duplicateKey {} 'review.encoding'
Test-InvalidPacket owner { $packet.owner = 'other' } 'review.packet'
Test-InvalidPacket scope { $packet.subject.scope = 'foreign' } 'review.packet'
Test-InvalidPacket extra { $packet['other'] = 'x' } 'review.shape'
Test-InvalidPacket profile { $packet.profile = 'other' } 'review.packet'
Test-InvalidPacket fewer { $packet.decisions = $packet.decisions[0..4] } 'review.packet'
Test-InvalidPacket conditional { $packet.decisions[1].id = 'EIDSCA.AP08' } 'review.decision'
Test-InvalidPacket substitutePester { $packet.decisions[1].id = 'FIXTURE.1001' } 'review.decision'
Test-InvalidPacket duplicateId { $packet.decisions[1].id = $first } 'review.decision'
Test-InvalidPacket wrongDisposition { $packet.decisions[1].disposition = 'Retirement' } 'review.decision'
Test-InvalidPacket successor { $packet.decisions[3].target = 'unreviewed' } 'review.target'
Test-InvalidPacket pending { $packet.decisions[0].state = 'Pending' } 'review.decision'
Test-InvalidPacket sharedRef { $packet.decisions[1].approvalRef = $packet.decisions[0].approvalRef } 'review.decision'
Test-InvalidPacket gap { $record.finding = 'Gap' } 'review.manual'
Test-InvalidPacket sameOwner { $record.assessor = $packet.owner } 'review.manual'
Test-InvalidPacket foreignProof { $record.binding = Get-RecordHash (Get-ReviewSubject 7) } 'review.manual'
Test-InvalidPacket wrongControl { $record.id = 'EIDSCA.AP08' } 'review.evidence'
Test-InvalidPacket reusedProof {
  $second = $packet.decisions[1].id
  Copy-Item "$bad/$second.proof" "$bad/$first.proof" -Force
  $record.artifactSha256 = Get-ReviewHash (Read-ReviewBytes "$bad/$first.proof")
} 'review.manual'

# Reader and profile are copied only for destructive negative controls.
Copy-Item "$PSScriptRoot/Review.ps1" "$copy/Review.ps1"
Copy-Item "$PSScriptRoot/profile.v1.json" "$copy/profile.v1.json"
Add-Content "$copy/profile.v1.json" ' '
Assert-Blocked 'portable bytes changed' { . "$copy/Review.ps1"; Get-ReviewProfile $archive } 'review.profile'
Assert-Blocked 'foreign archive' { Get-ReviewProfile "$copy/profile.v1.json" } 'review.engine'
$options.SyntheticLicense = @($licenses.Where({ $_ -cne 'ATP_ENTERPRISE' }))
Assert-Blocked 'ATP prerequisite' { New-AdoReview @options -OptIn } 'review.planner/CISA.MS.EXO.16.2/Skipped/LicenseNotFound'

# Enabled services must remain prerequisites even with perfect license input.
$tenantWithoutGraph = [pscustomobject]@{
  Platform = 'Linux'
  Services = [pscustomobject]@{ Graph = $false; ActiveDirectory = $false; AzureDevOps = $false; GitHub = $false; SharePointOnline = $false }
  Licenses = [pscustomobject]@{ State = 'Known'; ServicePlanNames = $licenses; ServicePlanIds = @(); SkuIds = @() }
}
$off = Get-Maester300ExcludedTestIdsForDisabledWorkloads -Catalog $catalog
Assert-Blocked 'Graph disconnected' { Get-AdoReviewPlan $catalog $tenantWithoutGraph $subject.runId $off } 'review.planner/*/Skipped/ServiceNotConnected'
