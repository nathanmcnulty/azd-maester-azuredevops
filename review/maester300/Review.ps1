#Requires -Version 7.6
# Offline design rehearsal only. No runtime entry point or owner authority.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-ReviewHash([byte[]]$Bytes) {
  [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Read-ReviewBytes([string]$Path) {
  $file = Get-Item -Force -LiteralPath $Path -ErrorAction SilentlyContinue
  if ($file -isnot [IO.FileInfo] -or $file.LinkType -or $file.Length -le 0 -or $file.Length -gt 32MB) { throw 'review.file' }
  return ,([IO.File]::ReadAllBytes($file.FullName))
}

function Get-ReviewJson($Value) {
  ConvertTo-Json -InputObject $Value -Depth 12 -Compress -WarningAction Stop
}

function Get-RecordHash($Value) {
  Get-ReviewHash ([Text.Encoding]::UTF8.GetBytes((Get-ReviewJson $Value)))
}

function Read-ReviewRecord([string]$Path, [string]$Digest) {
  $bytes = Read-ReviewBytes $Path
  if ((Get-ReviewHash $bytes) -cne $Digest) { throw 'review.digest' }
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
  $record = ConvertFrom-Json -InputObject $text -AsHashtable -NoEnumerate -DateKind String
  # One exact serialization. Duplicate keys and alternate encodings fail.
  if ($record -isnot [Collections.IDictionary] -or -not [string]::Equals((Get-ReviewJson $record), $text, 'Ordinal')) {
    throw 'review.encoding'
  }
  $record
}

function Assert-ReviewFields($Object, [string[]]$Fields, [string[]]$Nested = @()) {
  if ($Object -isnot [Collections.IDictionary] -or $Object.Count -ne $Fields.Count) { throw 'review.shape' }
  for ($i = 0; $i -lt $Fields.Count; $i++) {
    $name = $Fields[$i]
    if (-not [string]::Equals(@($Object.Keys)[$i], $name, 'Ordinal')) { throw 'review.shape' }
    if ($name -cin $Nested) { continue }
    if ($Object[$name] -isnot [string] -or $Object[$name] -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z') {
      throw 'review.token'
    }
  }
}

function Get-ReviewSubject([int]$Mask) {
  if ($Mask -lt 0 -or $Mask -gt 7) { throw 'review.mask' }
  $enabled = @(
    'Graph'
    if ($Mask -band 2) { 'ExchangeOnline'; 'SecurityCompliance' }
    if ($Mask -band 4) { 'Teams' }
    if ($Mask -band 1) { 'Azure' }
  )
  # Synthetic build coordinates describe the source under review.
  [ordered]@{
    repository = 'nathanmcnulty/azd-maester-azuredevops'
    ref = 'refs/heads/codex/ado-maester300-opt-in-review'
    commit = '49cb690d061daf5d9ff3c1b420b624914b18e3b1'
    project = 'synthetic-ado65'
    definition = '6500'
    build = "6500$Mask"
    attempt = '1'
    runId = "65000000-0000-4000-8000-00000000000$Mask"
    tenant = '11111111-1111-4111-8111-111111111111'
    scope = "ado65-linux-synthetic-mask$Mask"
    workloads = $enabled
  }
}

function Get-ReviewProfile([string]$Archive) {
  $bytes = Read-ReviewBytes "$PSScriptRoot/profile.v1.json"
  $hash = Get-ReviewHash $bytes
  if ($hash -cne '1fb5c39464cafa2cc9a527c2cb8fb9c0eefb5da385f72d28bef3e8e67735ea79') { throw 'review.profile' }
  $profile = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
  $module = Get-Module Maester
  if (@($module).Count -ne 1 -or $module.Version -ne [version]'3.0.0' -or
      (Get-ReviewHash (Read-ReviewBytes $Archive)) -cne $profile.packageSha256 -or
      (Get-ReviewHash (Read-ReviewBytes $module.Path)) -cne $profile.engineSha256 -or
      (Get-ReviewHash (Read-ReviewBytes "$($module.ModuleBase)/Maester.TestCatalog.json")) -cne $profile.catalogSha256) {
    throw 'review.engine'
  }
  [pscustomobject]@{ Hash = $hash; Rules = $profile }
}

# Empty by design. Only the test process supplies synthetic pins.
function Get-ReviewPacketPin([string]$SubjectHash) { throw 'review.unapproved' }

function Read-ReviewDecisions($Subject, [int]$Mask, $Profile, [string]$Directory) {
  $binding = Get-RecordHash (Get-ReviewSubject $Mask)
  if ((Get-RecordHash $Subject) -cne $binding) { throw 'review.subject' }
  $pin = Get-ReviewPacketPin $binding
  $root = Get-Item -Force -LiteralPath $Directory
  if ($root -isnot [IO.DirectoryInfo] -or $root.LinkType -or @(Get-ChildItem -LiteralPath $Directory -Force).Count -ne 13) {
    throw 'review.directory'
  }
  $packet = Read-ReviewRecord "$Directory/packet.json" $pin
  Assert-ReviewFields $packet @('schema','profile','subject','owner','decisions') @('subject','decisions')
  if ($packet.schema -cne 'ado65-synthetic-v1' -or $packet.owner -cne 'synthetic-independent-owner' -or
      $packet.profile -cne $Profile.Hash -or (Get-RecordHash $packet.subject) -cne $binding -or
      $packet.decisions -isnot [array] -or $packet.decisions.Count -ne 6) { throw 'review.packet' }

  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $decisions = @(for ($i = 0; $i -lt 6; $i++) {
    $control = $Profile.Rules.controls[$i]
    $id = $control.id
    $decision = $packet.decisions[$i]
    Assert-ReviewFields $decision @('id','state','approvalRef','disposition','target','evidenceSha256')
    if ($decision.id -cne $id -or $decision.state -cne 'SyntheticApproved' -or
        $decision.disposition -cnotin $control.allowedDispositions -or -not $seen.Add($decision.approvalRef)) {
      throw 'review.decision'
    }
    # Model one exact successor without claiming equivalence.
    $target = if ($decision.disposition -ceq 'Successor' -and $id -ceq 'CISA.MS.EXO.17.2') { 'SYNTHETIC.17' } else { 'None' }
    if ($decision.target -cne $target -or ($decision.disposition -ceq 'Successor' -and $target -ceq 'None')) {
      throw 'review.target'
    }
    $record = Read-ReviewRecord "$Directory/$id.json" $decision.evidenceSha256
    Assert-ReviewFields $record @('schema','binding','id','approvalRef','disposition','target','assessor','finding','artifactRef','artifactSha256')
    if ($record.schema -cne 'ado65-manual-v1' -or $record.binding -cne $binding -or
        $record.assessor -ieq $packet.owner -or $record.finding -cne 'Met' -or
        -not $seen.Add($record.artifactRef) -or -not $seen.Add($record.artifactSha256) -or
        (Get-ReviewHash (Read-ReviewBytes "$Directory/$id.proof")) -cne $record.artifactSha256) { throw 'review.manual' }
    foreach ($name in 'id','approvalRef','disposition','target') {
      if ($record[$name] -cne $decision[$name]) { throw 'review.evidence' }
    }
    $record
  })
  [ordered]@{ Subject = $Subject; Binding = $binding; ProfileSha256 = $Profile.Hash; PacketSha256 = $pin; Decisions = $decisions }
}

function Get-AdoReviewPlan($Catalog, $Tenant, [string]$RunId, [string[]]$Exclusions) {
  # Use Maester's real selection and planner without service discovery.
  $rows = @( & (Get-Module Maester) {
    param($Context, $Id, $Omit)
    $config = Resolve-MtRunConfig -Config @{ Metadata = @{ RunId = $Id } }
    $selection = Resolve-MtSelection -RunConfig $config -ExcludeTestId $Omit
    $defaults = @('Preview','LongRunning','AD')
    Resolve-MtNativePlan -Test @(Get-MtTestCatalog) -Selection $selection -RunConfig $config -TenantContext $Context -ExcludeTag $defaults -AutoExcludedTag $defaults
  } $Tenant $RunId $Exclusions )
  $plan = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  foreach ($row in $rows) {
    if ($row.ExactlyNamed -or -not $row.Test.BuiltIn) { throw 'review.selection' }
    $plan.Add($row.Test.Id, $row)
  }
  if ($plan.Count -ne 914 -or $plan.Count -ne $Catalog.Tests.Count) { throw 'review.count' }
  foreach ($entry in $Catalog.Tests) {
    $row = $plan[$entry.Id]
    if (-not $row -or $row.Test.Source -cne $entry.Source -or $row.Test.File -cne $entry.File -or
        [string]$row.Test.InstanceSource -cne [string]$entry.InstanceSource) { throw 'review.identity' }
    $expected = if ($entry.Id -cin $Exclusions) { 'ExcludedById' }
      elseif ('ActiveDirectory' -cin $entry.Service) { 'OptInServiceNotConnected' }
      elseif ($entry.Lifecycle -ceq 'Preview') { 'Preview' }
      elseif ($entry.LongRunning) { 'LongRunning' }
      elseif (@($entry.Service).Where({ $_ -cin 'AzureDevOps','GitHub','SharePointOnline' }).Count) { 'ServiceNotConnected' }
      else { $null }
    $status = if (-not $expected) { 'Run' } elseif ($expected -ceq 'ServiceNotConnected') { 'Skipped' } else { 'NotRun' }
    if ($row.Disposition -cne $status -or $row.ReasonCode -cne $expected) {
      throw "review.planner/$($entry.Id)/$($row.Disposition)/$($row.ReasonCode)"
    }
  }
  $plan
}

function New-AdoReview {
  [CmdletBinding()]
  param([switch]$OptIn, [int]$Mask, $Subject, [string]$Directory, [string]$Archive, [string[]]$SyntheticLicense)
  if (-not $OptIn) { throw 'review.optInRequired' }
  $profile = Get-ReviewProfile $Archive
  $review = Read-ReviewDecisions $Subject $Mask $profile $Directory
  $catalog = Get-Maester300PinnedCatalog
  $services = [ordered]@{}
  foreach ($service in 'Graph','Azure','ExchangeOnline','SecurityCompliance','Teams','ActiveDirectory','AzureDevOps','GitHub','SharePointOnline') {
    $services[$service] = $service -cin $Subject.workloads
  }
  $tenant = [pscustomobject]@{
    Platform = 'Linux'; Services = [pscustomobject]$services
    Licenses = [pscustomobject]@{ State = 'Known'; ServicePlanNames = $SyntheticLicense; ServicePlanIds = @(); SkuIds = @() }
  }
  $flags = @{ IncludeExchange = [bool]($Mask -band 2); IncludeTeams = [bool]($Mask -band 4); IncludeAzure = [bool]($Mask -band 1) }
  $original = @(Get-Maester300ExcludedTestIdsForDisabledWorkloads -Catalog $catalog @flags)
  foreach ($entry in $catalog.Tests) {
    $disabled = @($entry.Service).Where({ $_ -cin 'Azure','Teams','ExchangeOnline','SecurityCompliance' -and -not $services[$_] })
    if (($entry.Id -cin $original) -ne ($entry.Id -ceq 'MT.1060' -or $disabled.Count -gt 0)) { throw 'review.disabled' }
  }
  $before = Get-AdoReviewPlan $catalog $tenant $Subject.runId $original
  $ids = $profile.Rules.controls.id
  foreach ($control in $profile.Rules.controls) {
    $item = $before[$control.id]
    if ($item.Disposition -cne 'Run' -or $item.Test.InstanceSource -or $item.Test.File -cne $control.file -or
        $item.Test.FunctionName -cne $control.functionName -or $item.Test.Lifecycle -cne $control.lifecycle) {
      throw "review.ineligible/$($control.id)"
    }
  }
  $after = Get-AdoReviewPlan $catalog $tenant $Subject.runId ($original + $ids)
  $snapshot = @(foreach ($id in $catalog.Tests.Id) {
    $left = $before[$id]
    $right = $after[$id]
    if ($id -cin $ids) {
      if ($right.Disposition -cne 'NotRun' -or $right.ReasonCode -cne 'ExcludedById') { throw 'review.transition' }
    } elseif ($left.Disposition -cne $right.Disposition -or $left.ReasonCode -cne $right.ReasonCode) { throw "review.delta/$id" }
    "$id|$($left.Disposition)|$($left.ReasonCode)|$($right.Disposition)|$($right.ReasonCode)"
  })
  $review.PlanSha256 = Get-RecordHash $snapshot
  $review.BaselineExclusions = $original.Count
  $review.ReviewExclusions = $original.Count + $ids.Count
  $review.Preview = @($after.Values.Where({ $_.ReasonCode -ceq 'Preview' })).Count
  $review.LongRunning = @($after.Values.Where({ $_.ReasonCode -ceq 'LongRunning' })).Count
  $review.ReviewOnly = $true
  $review.CoverageClaim = $false
  $review
}
