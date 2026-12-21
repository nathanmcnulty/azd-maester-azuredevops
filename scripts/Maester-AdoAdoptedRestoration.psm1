#Requires -Version 7.6
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertTo-MaesterAdoRestoreProjection {
  param([string]$Kind, $Values)

  if ($Values -isnot [System.Collections.IDictionary]) { return }
  if ($Kind -ceq 'AdoServiceConnectionBinding') {
    $fields = @('appId', 'scope', 'isDraft', 'isReady', 'issuer', 'subject')
    if ($Values.Count -ne $fields.Count) { return }
    $projection = [ordered]@{}
    foreach ($field in $fields) {
      if (($field -cin @('isDraft', 'isReady') -and $Values[$field] -isnot [bool]) -or
          ($field -cnotin @('isDraft', 'isReady') -and $Values[$field] -isnot [string])) { return }
      $projection[$field] = $Values[$field]
    }
    return (ConvertTo-Json -InputObject $projection -Compress)
  }

  if ($Values.Count -ne 2 -or $Values['allPipelinesAuthorized'] -isnot [bool] -or
      $Values['pipelineIds'] -isnot [System.Collections.IList] -or $Values['pipelineIds'].Count -gt 256) { return }
  $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($id in $Values['pipelineIds']) {
    if ($id -isnot [string] -or $id -cnotmatch '\A[1-9][0-9]{0,9}\z' -or
        [long]$id -gt [int]::MaxValue -or -not $ids.Add($id)) { return }
  }
  $projection = [ordered]@{allPipelinesAuthorized=$Values['allPipelinesAuthorized'];pipelineIds=@($ids | Sort-Object -CaseSensitive)}
  return (ConvertTo-Json -InputObject $projection -Compress)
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
    if ($target[$key] -and $Observation[$key] -is [string] -and $Observation[$key] -ceq $target[$key]) { continue }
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

  $before = ConvertTo-MaesterAdoRestoreProjection $record.kind $record.before
  $after = ConvertTo-MaesterAdoRestoreProjection $record.kind $record.after
  $observed = ConvertTo-MaesterAdoRestoreProjection $record.kind $Observation['values']
  $result.Reason = if (-not $before -or -not $after -or -not $observed) { 'IncompleteProjection' }
    elseif ($observed -ceq $before) { 'RecordedBeforeMatchesNotRestoreProof' }
    elseif ($observed -ceq $after) { 'RecordedAfterMatchesConditionalWriteUnqualified' }
    else { 'ConcurrentChangeConflict' }
  return [pscustomobject]$result
}

Export-ModuleMember -Function Get-MaesterAdoAdoptedRestorationReview
