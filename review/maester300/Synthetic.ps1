# Deterministic test data. Trusted packet hashes live separately in the test harness.
function Write-ReviewJson($Path, $Value) {
  [IO.File]::WriteAllText($Path, (Get-ReviewJson $Value))
}

function New-SyntheticPacket($Subject, $Profile, $Directory) {
  $null = New-Item -ItemType Directory -Path $Directory
  $binding = Get-RecordHash $Subject
  $decisions = @(foreach ($control in $Profile.Rules.controls) {
    $id = $control.id
    $kind = switch ($id) {
      'CISA.MS.EXO.17.2' { 'Successor' }
      'CISA.MS.EXO.2.1' { 'Retirement' }
      'CISA.MS.AAD.5.4' { 'Retirement' }
      default { 'Manual' }
    }
    $target = if ($kind -ceq 'Successor') { 'SYNTHETIC.17' } else { 'None' }
    $approval = "fixture-$($Subject.build)-$id"
    $proof = [Text.Encoding]::UTF8.GetBytes("Synthetic evidence only $binding $id $kind $target")
    [IO.File]::WriteAllBytes("$Directory/$id.proof", $proof)
    $record = [ordered]@{
      schema = 'ado65-manual-v1'; binding = $binding; id = $id; approvalRef = $approval
      disposition = $kind; target = $target; assessor = 'synthetic-assessor'; finding = 'Met'
      artifactRef = "proof-$($Subject.build)-$id"; artifactSha256 = Get-ReviewHash $proof
    }
    Write-ReviewJson "$Directory/$id.json" $record
    [ordered]@{
      id = $id; state = 'SyntheticApproved'; approvalRef = $approval; disposition = $kind
      target = $target; evidenceSha256 = Get-RecordHash $record
    }
  })
  $packet = [ordered]@{
    schema = 'ado65-synthetic-v1'; profile = $Profile.Hash; subject = $Subject
    owner = 'synthetic-independent-owner'; decisions = $decisions
  }
  Write-ReviewJson "$Directory/packet.json" $packet
}

function Assert-Blocked([string]$Name, [scriptblock]$Action, [string]$Expected) {
  try { $null = & $Action }
  catch {
    if ($_.Exception.Message -cnotlike $Expected) { throw }
    Write-Host "REJECT $Name | $($_.Exception.Message)"
    return
  }
  throw "Unexpected acceptance of $Name"
}
