#Requires -Version 7.6
# Run in a trusted source checkout with an already authenticated read context.
# This command has no setup, approval or queue operation.
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Approval,
  [Parameter(Mandatory)][string]$Effective,
  [Parameter(Mandatory)][Collections.IDictionary]$Proposal,
  [Parameter(Mandatory)][securestring]$AdoReadToken,
  [Parameter(Mandatory)][string]$MaesterPackagePath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Maester.Scope300.psm1')
Import-Module (Join-Path $PSScriptRoot 'Maester.Assessment300.psm1')

function Assert-DispatchValue($Value,$Expected) {
  if ($Value -isnot [string] -or ![string]::Equals($Value,$Expected,[StringComparison]::Ordinal)) {
    throw 'dispatch.bindingMismatch'
  }
}

function Read-DispatchSource([string]$Path,[switch]$File) {
  $accept = if ($File) { 'application/octet-stream' } else { 'application/json' }
  try {
    $response = Invoke-WebRequest -Uri "$base/$Path" -Method Get -Authentication Bearer -Token $AdoReadToken -Headers @{Accept=$accept} `
      -MaximumRedirection 0 -MaximumRetryCount 0 -TimeoutSec 30 -ErrorAction Stop
    if ($response.StatusCode -ne 200 -or $response.Headers['x-ms-continuationtoken'] -or $response.Headers['Content-Range']) { throw }
    if ($File) {
      if ($response.Content -isnot [byte[]]) { throw }
      return ,$response.Content
    }
    if ($response.Content -isnot [string]) { throw }
    $response.Content | ConvertFrom-Json -Depth 64 -DateKind String
  } catch { throw 'dispatch.readUnavailable' }
}

function Assert-DispatchBinding {
  $org = Read-DispatchSource '_apis/connectionData?api-version=7.1-preview.1'
  Assert-DispatchValue $org.instanceId $p.organizationId
  $project = Read-DispatchSource "_apis/projects/$($p.projectId)?api-version=7.1"
  Assert-DispatchValue $project.id $p.projectId
  Assert-DispatchValue $project.visibility 'private'
  $d = Read-DispatchSource "$($p.projectId)/_apis/build/definitions/$($p.definitionId)?api-version=7.1"
  if ($d.id -isnot [long] -or $d.id -ne $p.definitionId -or $d.revision -isnot [long] -or $d.revision -ne $p.revision -or
      $d.process.type -isnot [long] -or $d.process.type -ne 2) { throw 'dispatch.definitionMismatch' }
  Assert-DispatchValue $d.queueStatus 'enabled'
  Assert-DispatchValue $d.name $p.definitionName
  Assert-DispatchValue $d.project.id $p.projectId
  Assert-DispatchValue $d.repository.id $p.repositoryId
  Assert-DispatchValue $d.repository.type 'TfsGit'
  Assert-DispatchValue $d.repository.defaultBranch $p.ref
  if ($d.process.yamlFilename -isnot [string] -or $d.process.yamlFilename -cnotin @($p.yaml,"/$($p.yaml)")) { throw 'dispatch.yamlPath' }
  Assert-DispatchValue $d.process.yamlFilename.TrimStart('/') $p.yaml
  $repo = Read-DispatchSource "$($gitRoot)?api-version=7.1"
  Assert-DispatchValue $repo.id $p.repositoryId
  Assert-DispatchValue $repo.project.id $p.projectId
  Assert-DispatchValue $repo.defaultBranch $p.ref
  $filter = [uri]::EscapeDataString($p.ref.Substring(5))
  $refs = Read-DispatchSource "$gitRoot/refs?filter=$filter&api-version=7.1"
  if ($refs.count -isnot [long] -or $refs.count -ne 1 -or $refs.value -isnot [array] -or $refs.value.Count -ne 1) {
    throw 'dispatch.ambiguousRef'
  }
  Assert-DispatchValue $refs.value[0].name $p.ref
  Assert-DispatchValue $refs.value[0].objectId $p.commit
}

function Assert-DispatchPlan {
  # Reconstruct the complete manual selection. Reject additional queue inputs.
  $expected = @{
    organization=$p.organization; projectId=$p.projectId; definitionId=$p.definitionId; revision=$p.revision
    repositoryId=$p.repositoryId; ref=$p.ref; commit=$p.commit; yaml=$p.yaml; parameters=$p.parameters
    exchange=$p.exchange; teams=$p.teams; azure=$p.azure; storageId=$p.storageId; connection=$p.connection
    tenantId=$p.tenantId; clientId=$p.clientId; failOnFindings=$p.failOnFindings
  }
  function Compare-InputMap($Actual,$ExpectedMap) {
    if ($Actual -isnot [Collections.IDictionary] -or $Actual.psbase.Count -ne $ExpectedMap.psbase.Count) { throw 'dispatch.inputs' }
    foreach ($key in $ExpectedMap.psbase.Keys) {
      if ([array]::IndexOf([object[]]$Actual.psbase.Keys,$key) -lt 0) { throw 'dispatch.inputs' }
      $value = $Actual[$key]
      $want = $ExpectedMap[$key]
      if ($want -is [Collections.IDictionary]) { Compare-InputMap $value $want }
      elseif ($want -is [string]) { Assert-DispatchValue $value $want }
      elseif ($want -is [bool]) { if ($value -isnot [bool] -or $value -ne $want) { throw 'dispatch.inputs' } }
      elseif (($value -isnot [long] -and $value -isnot [int]) -or $value -ne $want) { throw 'dispatch.inputs' }
    }
  }
  Compare-InputMap $Proposal $expected
  $catalog = Get-Maester300ScopeCatalog -MaesterPackagePath $MaesterPackagePath
  $excluded = Get-Maester300ExcludedTestIdsForDisabledWorkloads -Catalog $catalog -IncludeExchange $p.exchange -IncludeTeams $p.teams -IncludeAzure $p.azure
  Assert-Maester300Selection -Scope $scope -Workloads $p.workloads -Exclusions $excluded
}

function Assert-DispatchFiles {
  $version = "versionDescriptor.versionType=commit&versionDescriptor.version=$($p.commit)&api-version=7.1"
  $listing = Read-DispatchSource "$gitRoot/items?scopePath=%2FCustom&recursionLevel=Full&$version"
  if ($listing.value -isnot [array] -or $listing.count -isnot [long] -or $listing.count -ne $listing.value.Count) { throw 'dispatch.custom' }
  $remaining = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($path in $p.files.psbase.Keys) { if ($path.StartsWith('Custom/',[StringComparison]::Ordinal)) { $null = $remaining.Add("/$path") } }
  foreach ($item in $listing.value) {
    Assert-DispatchValue $item.commitId $p.commit
    if ($item.gitObjectType -ceq 'tree') { continue }
    if ($item.gitObjectType -cne 'blob' -or !$remaining.Remove($item.path)) { throw 'dispatch.custom' }
  }
  if ($remaining.Count) { throw 'dispatch.custom' }

  # Match the complete reviewed setup render, including the manual-only branch.
  $yaml = Get-Content -LiteralPath (Join-Path $root 'pipelines/template-maester.yml') -Raw
  if (!$p.schedule) { $yaml = [regex]::Replace($yaml, '(?ms)^schedules:\r?\n.*?(?=^pool:)', '') }
  $render = @{
    SERVICE_CONNECTION=$p.connection; DEFAULT_BRANCH=$p.ref.Substring(11); SCHEDULE_CRON=$p.schedule
    INCLUDE_EXCHANGE=$p.exchange; INCLUDE_TEAMS=$p.teams; INCLUDE_AZURE=$p.azure; INCLUDE_WEB_APP=$false
    STORAGE_ACCOUNT_NAME=$p.storageName; STORAGE_ACCOUNT_RESOURCE_ID=$p.storageId
    WEB_APP_NAME=''; WEB_APP_RESOURCE_GROUP=''; TENANT_ID=$p.tenantId; SUBSCRIPTION_ID=$p.subscriptionId
    CLIENT_ID=$p.clientId; MAIL_RECIPIENT=''; FAIL_ON_TEST_FAILURES=$p.failOnFindings
  }
  foreach ($key in $render.Keys) {
    $value = $render[$key]
    if ($value -is [bool]) { $value = $value.ToString().ToLowerInvariant() }
    $yaml = $yaml.Replace("__$($key)__",$value)
  }
  foreach ($path in $p.files.psbase.Keys) {
    $escaped = [uri]::EscapeDataString("/$path")
    $bytes = Read-DispatchSource "$gitRoot/items?path=$escaped&download=true&$version" -File
    $digest = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes))
    Assert-DispatchValue $digest $p.files[$path]
    if ($path -ceq $p.yaml) { $content = $yaml }
    elseif ($path -ceq 'maester300-pester-ids.json' -or $path.StartsWith('Custom/',[StringComparison]::Ordinal)) { continue }
    else { $content = Get-Content -LiteralPath (Join-Path $root $path) -Raw }
    Assert-DispatchValue $digest ([Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($content))))
  }
}

try {
  $scope = Read-Maester300Scope -Phase dispatch -Approval $Approval -Effective $Effective
  $p = $scope.Plan
  $root = Split-Path $PSScriptRoot -Parent
  $base = "https://dev.azure.com/$($p.organization)"
  $gitRoot = "$($p.projectId)/_apis/git/repositories/$($p.repositoryId)"
  Assert-DispatchPlan
  Assert-DispatchBinding
  Assert-DispatchFiles
  $target = Get-Maester300ArchiveTarget -Name $p.storageName -TenantId $p.tenantId -SubscriptionId $p.subscriptionId
  Assert-DispatchValue $target.ResourceId $p.storageId
  Assert-Maester300PrivateArchive -Target $target
  Assert-DispatchBinding
  Get-Maester300ScopeReceipt $scope
} catch {
  # Strip request URLs, provider bodies and credentials from operator output.
  $code = $_.Exception.Message
  if ($code -cnotmatch '\A(?:scope|dispatch|assessment)\.[a-zA-Z0-9]+\z') { $code = 'dispatch.unverified' }
  throw $code
}
