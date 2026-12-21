#Requires -Version 7.6
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Test-MaesterAdoRestorePipelineId {
  param($Id)

  $Id -is [string] -and $Id -cmatch '\A[1-9][0-9]{0,9}\z' -and [long]$Id -le [int]::MaxValue
}

function ConvertTo-MaesterAdoRestorePipelineIds {
  param($Values)

  if ($Values -isnot [Collections.IList] -or $Values.Count -gt 256) { return }
  $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($id in $Values) {
    if (-not (Test-MaesterAdoRestorePipelineId $id) -or -not $ids.Add($id)) { return }
  }
  return ,@($ids | Sort-Object -CaseSensitive)
}

function ConvertTo-MaesterAdoRestoreProjection {
  param([string]$Kind, $Values, [switch]$Complete)

  if ($Values -isnot [System.Collections.IDictionary]) { return }
  $projection = [ordered]@{}
  if ($Kind -ceq 'AdoServiceConnectionBinding') {
    $fields = @('appId', 'scope', 'isDraft', 'isReady', 'issuer', 'subject')
    $flags = @('isDraft', 'isReady')
    if ($Complete) { $fields += 'isShared'; $flags += 'isShared' }
    $count = $fields.Count + [int]$Complete.IsPresent
    if ($Values.Count -ne $count) { return }
    foreach ($field in $fields) {
      if (($field -cin $flags -and $Values[$field] -isnot [bool]) -or
          ($field -cnotin $flags -and $Values[$field] -isnot [string])) { return }
      $projection[$field] = $Values[$field]
    }
    if ($Complete) {
      $refs = $Values['projectReferences']
      if ($refs -isnot [Collections.IList] -or $refs.Count -lt 1 -or $refs.Count -gt 256) { return }
      $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      $rows = [Collections.Generic.List[object]]::new()
      foreach ($row in $refs) {
        if ($row -isnot [Collections.IDictionary] -or $row.Count -ne 4) { return }
        $id = $row['projectId']
        $guid = [guid]::Empty
        if ($id -isnot [string] -or -not [guid]::TryParseExact($id, 'D', [ref]$guid) -or $guid -eq [guid]::Empty -or
            -not [string]::Equals($id, $guid.ToString(), [StringComparison]::Ordinal) -or -not $seen.Add($id)) { return }
        $entry = [ordered]@{ projectId = $id }
        foreach ($field in @('projectNameSha256', 'nameSha256', 'descriptionSha256')) {
          if ($field -cnotin $row.Keys) { return }
          $value = $row[$field]
          if ($null -ne $value -and ($value -isnot [string] -or $value -cnotmatch '\A[0-9a-f]{64}\z')) { return }
          $entry[$field] = $value
        }
        $rows.Add($entry)
      }
      $projection.projectReferences = @($rows | Sort-Object -Property { $_.projectId } -CaseSensitive)
    }
  } else {
    if ($Values['allPipelinesAuthorized'] -isnot [bool]) { return }
    $projection.allPipelinesAuthorized = $Values['allPipelinesAuthorized']
    $hasIds = 'pipelineIds' -cin $Values.Keys
    if ($hasIds) {
      $ids = ConvertTo-MaesterAdoRestorePipelineIds $Values['pipelineIds']
      if ($null -eq $ids) { return }
    }
    if ($Complete) {
      $inventory = $Values['pipelinePermissions']
      if ($Values.Count -ne (2 + [int]$hasIds) -or $inventory -isnot [Collections.IList] -or $inventory.Count -gt 256) { return }
      $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      $rows = [Collections.Generic.List[object]]::new()
      foreach ($row in $inventory) {
        if ($row -isnot [Collections.IDictionary] -or $row.Count -ne 2) { return }
        $id = $row['pipelineId']
        if (-not (Test-MaesterAdoRestorePipelineId $id) -or $row['authorized'] -isnot [bool] -or -not $seen.Add($id)) { return }
        $rows.Add([ordered]@{ pipelineId = $id; authorized = $row['authorized'] })
      }
      $projection.pipelinePermissions = @($rows | Sort-Object -Property { $_.pipelineId } -CaseSensitive)
      if ($hasIds) {
        $authorized = @($projection.pipelinePermissions | Where-Object authorized | ForEach-Object pipelineId)
        if (-not [string]::Equals(($ids -join ','), ($authorized -join ','), [StringComparison]::Ordinal)) { return }
      }
    } else {
      if ($Values.Count -ne 2 -or -not $hasIds) { return }
      $projection.pipelineIds = $ids
    }
  }
  return (ConvertTo-Json -InputObject $projection -Depth 5 -Compress)
}

function Get-MaesterAdoAdoptedRestorationReview {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$OwnershipSession,
    [Parameter(Mandatory)][guid]$OperationId,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Observation,
    [datetimeoffset]$Now = [datetimeoffset]::UtcNow
  )

  # Read the existing journal through its immutable vendor contract. This
  # command only compares a supplied observation and cannot authorize a write.
  $journal = Get-MaesterOwnershipJournal -Session $OwnershipSession
  $result = [ordered]@{OperationId=$OperationId.ToString();Status='Blocked';Reason='NoSharedMutationReceipt';Executable=$false}
  $record = $journal.records | Where-Object operationId -CEQ $result.OperationId
  if (-not $record -or $record.ownership -cne 'Mutation' -or $record.coveredByOperationId -or
      $record.kind -cnotin @('AdoServiceConnectionBinding', 'AdoPipelineAuthorization')) { return [pscustomobject]$result }
  if ($record.state -cne 'applied') {
    $result.Reason = 'UnresolvedReceiptState'
    return [pscustomobject]$result
  }

  $endpointBinding = $record.kind -ceq 'AdoServiceConnectionBinding'
  $resourceType = if ($endpointBinding) { 'endpoint' } else { $record.expected.resourceType }
  $resourceId = if ($endpointBinding) { $record.exactIds.serviceConnectionId } else { $record.exactIds.resourceId }
  $organizationUrl = $journal.binding['adoOrganizationUrl']
  $target = @{organizationUrl=$organizationUrl;organizationId=$record.expected.organizationId;
    projectId=$record.expected.projectId;resourceType=$resourceType;resourceId=$resourceId}
  foreach ($key in $target.Keys) {
    if ($target[$key] -and $Observation[$key] -is [string] -and [string]::Equals($Observation[$key], $target[$key], [StringComparison]::Ordinal)) { continue }
    $result.Reason = 'TargetMismatch'
    return [pscustomobject]$result
  }
  $overlap = @($journal.records | Where-Object {
    $_.operationId -cne $record.operationId -and -not $_.coveredByOperationId -and $_.kind -ceq $record.kind -and
    $_.expected.organizationId -ceq $record.expected.organizationId -and $_.expected.projectId -ceq $record.expected.projectId -and
    (($endpointBinding -and $_.expected.serviceConnectionId -ceq $resourceId) -or
      (-not $endpointBinding -and $_.expected.resourceType -ceq $resourceType -and $_.expected.resourceId -ceq $resourceId))
  })
  if ($overlap.Count) {
    $result.Reason = 'UnresolvedGenerations'
    return [pscustomobject]$result
  }

  $observedUtc = [datetimeoffset]::MinValue
  if ($Observation['state'] -isnot [string] -or $Observation['state'] -cne 'present' -or $Observation['observedUtc'] -isnot [string] -or
      -not [datetimeoffset]::TryParseExact($Observation['observedUtc'], 'o', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$observedUtc) -or
      $observedUtc.Offset -ne [timespan]::Zero -or $observedUtc -gt $Now -or
      $observedUtc -lt $Now.AddMinutes(-15) -or $observedUtc -lt [datetimeoffset]$record.updatedUtc) {
    $result.Reason = 'ObservationUnavailableOrStale'
    return [pscustomobject]$result
  }

  $field = if ($endpointBinding) { 'projectReferences' } else { 'pipelinePermissions' }
  $complete = $field -cin $record.before.Keys -or $field -cin $record.after.Keys
  $before = ConvertTo-MaesterAdoRestoreProjection $record.kind $record.before -Complete:$complete
  $after = ConvertTo-MaesterAdoRestoreProjection $record.kind $record.after -Complete:$complete
  $observed = ConvertTo-MaesterAdoRestoreProjection $record.kind $Observation['values'] -Complete:$complete
  $result.Reason = if (-not $before -or -not $after -or -not $observed) { 'IncompleteProjection' }
    elseif ([string]::Equals($observed, $before, [StringComparison]::Ordinal)) { 'RecordedBeforeMatchesNotRestoreProof' }
    elseif ([string]::Equals($observed, $after, [StringComparison]::Ordinal)) { 'RecordedAfterMatchesConditionalWriteUnqualified' }
    else { 'ConcurrentChangeConflict' }
  return [pscustomobject]$result
}

Export-ModuleMember -Function Get-MaesterAdoAdoptedRestorationReview
