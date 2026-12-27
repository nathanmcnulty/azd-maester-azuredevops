# Fresh, dedicated resource-group ownership. This is deliberately separate from
# Graph/setup ownership: infrastructure can exist before any setup client does.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# Preserve the caller's helper exports and verified process-scoped setup session.
Import-Module (Join-Path $PSScriptRoot 'Maester-SetupHelpers.psm1')

$script:InfrastructureReceiptName = 'maester-infrastructure-ownership.json'
$script:InfrastructureMarker = 'maester-ownership-id'
$script:InfrastructureWarning = 'Deleting this dedicated resource group deletes the listed accounts and all their child resources and data. ARM resource listings do not enumerate all provider children or data-plane contents. Do not share this resource group or provision concurrently.'

function Assert-MaesterInfrastructurePath {
  param([string]$Path)
  $current = [IO.Path]::GetFullPath($Path)
  while ($current) {
    try { $attributes = [IO.File]::GetAttributes($current) }
    catch [IO.FileNotFoundException] { $attributes = $null }
    catch [IO.DirectoryNotFoundException] { $attributes = $null }
    if ($null -ne $attributes -and ($attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Infrastructure ownership paths cannot contain symbolic links or reparse points.' }
    $parent = [IO.Path]::GetDirectoryName($current)
    if ($parent -eq $current) { break }
    $current = $parent
  }
}

function Get-MaesterInfrastructureHash {
  param([string]$Value)
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Value))).ToLowerInvariant()
}

function Get-MaesterInfrastructureSourceHash {
  param([string]$ProjectRoot)
  $infra = Join-Path $ProjectRoot 'infra'
  Assert-MaesterInfrastructurePath $infra
  $files = @(Get-ChildItem -LiteralPath $infra -Recurse -File | Where-Object { $_.Extension -eq '.bicep' -or $_.Name -eq 'main.parameters.json' } | Sort-Object FullName)
  if ($files.Count -eq 0 -or -not (Test-Path -LiteralPath (Join-Path $infra 'main.bicep') -PathType Leaf)) { throw 'The exact infrastructure sources are required for ownership verification.' }
  $lines = foreach ($file in $files) {
    Assert-MaesterInfrastructurePath $file.FullName
    '{0}:{1}' -f [IO.Path]::GetRelativePath($infra, $file.FullName).Replace('\', '/'), (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
  }
  Get-MaesterInfrastructureHash ($lines -join "`n")
}

function Get-MaesterInfrastructureEnvironment {
  param([string]$EnvironmentName, [string]$ProjectRoot)
  Push-Location -LiteralPath $ProjectRoot
  try { $json = & azd env get-values -e $EnvironmentName --output json; $exitCode = $LASTEXITCODE }
  finally { Pop-Location }
  if ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace(($json -join ''))) { throw 'Could not read the explicitly selected azd environment.' }
  try { $values = ConvertFrom-MaesterExactJsonObject ($json -join "`n") }
  catch { throw 'The selected azd environment response is malformed.' }
  if ($values -isnot [Collections.IDictionary] -or -not $values.Contains('AZURE_ENV_NAME') -or
      $values['AZURE_ENV_NAME'] -isnot [string] -or
      -not [string]::Equals($values['AZURE_ENV_NAME'], $EnvironmentName, [StringComparison]::Ordinal)) {
    throw 'The selected azd environment identity does not match.'
  }
  return $values
}

function Set-MaesterInfrastructureResourceGroup {
  param([string]$EnvironmentName, [string]$ResourceGroupName, [string]$ProjectRoot)
  Push-Location -LiteralPath $ProjectRoot
  try { & azd env set AZURE_RESOURCE_GROUP $ResourceGroupName -e $EnvironmentName | Out-Null; $exitCode = $LASTEXITCODE }
  finally { Pop-Location }
  if ($exitCode -ne 0) { throw 'Could not pin the exact resource group in the selected azd environment.' }
}

function Resolve-MaesterInfrastructureContext {
  param([string]$ProjectRoot, [string]$EnvironmentName, [string]$SolutionName, [string]$TenantId, [string]$SubscriptionId, [string]$ResourceGroupName, [string]$ExpectedLocation)
  if ($EnvironmentName -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$') { throw 'An explicit safe azd environment name is required.' }
  if ($SolutionName -notin @('automation-account', 'function-app', 'container-app-job', 'azure-devops')) { throw 'An exact Maester solution name is required.' }
  $root = [IO.Path]::GetFullPath($ProjectRoot)
  Assert-MaesterInfrastructurePath $root
  if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw 'The project root does not exist.' }
  $values = Get-MaesterInfrastructureEnvironment $EnvironmentName $root
  foreach ($field in @('AZURE_LOCATION','AZURE_RESOURCE_GROUP')) {
    if ($values.Contains($field) -and $values[$field] -isnot [string]) { throw "The selected environment requires a scalar $field." }
  }
  if ($PSBoundParameters.ContainsKey('ExpectedLocation') -and
      -not [string]::Equals($ExpectedLocation, $values['AZURE_LOCATION'], [StringComparison]::OrdinalIgnoreCase)) {
    throw 'The infrastructure location differs from the validated azd environment.'
  }
  foreach ($field in @('AZURE_TENANT_ID', 'AZURE_SUBSCRIPTION_ID')) {
    $guid = [guid]::Empty
    if ($values[$field] -isnot [string] -or -not [guid]::TryParse($values[$field], [ref]$guid) -or $guid -eq [guid]::Empty) { throw "The selected environment requires $field." }
    $values[$field] = $guid.ToString()
  }
  $selectedGroup = $values['AZURE_RESOURCE_GROUP']
  if ([string]::IsNullOrWhiteSpace($selectedGroup)) { $selectedGroup = "rg-$EnvironmentName" }
  if ($selectedGroup -cnotmatch '^[A-Za-z0-9_().-]{1,90}$' -or $selectedGroup.EndsWith('.')) { throw 'The selected resource-group name is invalid.' }
  foreach ($pair in @(
    @('AZURE_ENV_NAME', $EnvironmentName, [StringComparison]::Ordinal),
    @('AZURE_TENANT_ID', $values['AZURE_TENANT_ID'], [StringComparison]::OrdinalIgnoreCase),
    @('AZURE_SUBSCRIPTION_ID', $values['AZURE_SUBSCRIPTION_ID'], [StringComparison]::OrdinalIgnoreCase),
    @('AZURE_RESOURCE_GROUP', $selectedGroup, [StringComparison]::OrdinalIgnoreCase),
    @('AZURE_LOCATION', $values['AZURE_LOCATION'], [StringComparison]::OrdinalIgnoreCase))) {
    $ambient = [Environment]::GetEnvironmentVariable($pair[0])
    if ($ambient -and -not [string]::Equals($ambient, [string]$pair[1], $pair[2])) { throw "The process $($pair[0]) differs from the selected azd environment." }
  }
  if (($TenantId -and -not [string]::Equals($TenantId, $values['AZURE_TENANT_ID'], [StringComparison]::OrdinalIgnoreCase)) -or
      ($SubscriptionId -and -not [string]::Equals($SubscriptionId, $values['AZURE_SUBSCRIPTION_ID'], [StringComparison]::OrdinalIgnoreCase)) -or
      ($ResourceGroupName -and -not [string]::Equals($ResourceGroupName, $selectedGroup, [StringComparison]::OrdinalIgnoreCase))) { throw 'Explicit infrastructure target differs from the selected azd environment.' }
  Get-AzCliSubscriptionContext -SubscriptionId $values['AZURE_SUBSCRIPTION_ID'] -TenantId $values['AZURE_TENANT_ID'] | Out-Null
  return @{ root = $root; values = $values; binding = [ordered]@{
    environmentName = $EnvironmentName; solutionName = $SolutionName; tenantId = $values['AZURE_TENANT_ID'];
    subscriptionId = $values['AZURE_SUBSCRIPTION_ID']; resourceGroupId = "/subscriptions/$($values['AZURE_SUBSCRIPTION_ID'])/resourceGroups/$selectedGroup"
  }; resourceGroupName = $selectedGroup }
}

function Open-MaesterInfrastructureReceipt {
  param($Context)
  $path = Join-Path $Context.root ".azure/$($Context.binding.environmentName)/$script:InfrastructureReceiptName"
  Assert-MaesterInfrastructurePath $path
  Assert-MaesterInfrastructurePath "$path.lock"
  [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path)) | Out-Null
  try { $lock = [IO.FileStream]::new("$path.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
  catch { throw 'Another infrastructure ownership operation holds the lifecycle lock.' }
  try {
    if (-not $IsWindows) { [IO.File]::SetUnixFileMode("$path.lock", [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite) }
    $session = Resolve-MaesterInfrastructureGeneration $Context
    $session.lock = $lock
    return $session
  } catch { $lock.Dispose(); throw }
}

# The caller holds either lifecycle lock. Switches acquire infrastructure then journal.
function Resolve-MaesterInfrastructureGeneration {
  param($Context)
  $path = Join-Path $Context.root ".azure/$($Context.binding.environmentName)/$script:InfrastructureReceiptName"
  $session = @{ path = $path; predecessorPath = $path; generationPath = "$path.generation"; context = $Context; generation = $null; lastPlanHash = $null }
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  Assert-MaesterInfrastructurePath $session.generationPath
  if ([IO.Directory]::Exists($session.generationPath)) { throw 'The infrastructure generation checkpoint path is occupied.' }
  while ([IO.File]::Exists($session.generationPath)) {
    $generation = ConvertFrom-MaesterExactJsonObject (Read-MaesterInfrastructureSnapshot $session.generationPath 4096).Json -Depth 12
    $fields = @('schemaVersion','generationId','predecessorSha256','planHash','operatorId','expiresUtc')
    if ([object]::Equals($generation.schemaVersion, 2L)) { $fields += 'terminalSha256' }
    Assert-MaesterInfrastructureFields $generation $fields
    if (($generation.schemaVersion -isnot [long] -or $generation.schemaVersion -notin @(1L,2L)) -or
        $generation.generationId -isnot [string] -or $generation.generationId -cnotmatch '\A[0-9a-f]{32}\z' -or
        $generation.predecessorSha256 -isnot [string] -or $generation.predecessorSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
        $generation.planHash -isnot [string] -or $generation.planHash -cnotmatch '\A[0-9a-f]{64}\z' -or
        $generation.operatorId -isnot [string] -or $generation.operatorId -cnotmatch '\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z' -or
        $generation.expiresUtc -isnot [string] -or $generation.expiresUtc -cnotmatch '\A[0-9]{4}(-[0-9]{2}){2}T[0-9]{2}(:[0-9]{2}){2}\.[0-9]{7}\+00:00\z') {
      throw 'Infrastructure generation checkpoint is malformed.'
    }
    $predecessor = Get-MaesterGenerationPredecessor $session
    if (($generation.schemaVersion -eq 2 -and ($generation.terminalSha256 -isnot [string] -or $generation.terminalSha256 -cne $predecessor.TerminalSha256)) -or
        ($generation.schemaVersion -eq 1 -and $predecessor.TerminalSha256)) { throw 'Generation checkpoint terminal proof differs.' }
    if (-not $seen.Add($generation.generationId)) { throw 'Infrastructure generation chain contains a cycle.' }
    if ($predecessor.Sha256 -cne $generation.predecessorSha256) { throw 'The retained infrastructure predecessor changed.' }
    $plan = New-MaesterInfrastructureGenerationPlan $Context $predecessor $generation.operatorId $generation.generationId $generation.expiresUtc
    if ((Get-MaesterInfrastructureHash (ConvertTo-Json -InputObject $plan -Depth 8 -Compress)) -cne $generation.planHash) {
      throw 'Infrastructure generation checkpoint does not match the approved plan.'
    }
    $session.generation = $generation
    $session.lastPlanHash = $generation.planHash
    $session.predecessorSourceHash = $predecessor.Receipt.sourceHash
    $session.predecessorArmTargets = $predecessor.ArmTargets
    $session.path = "$path.$($generation.generationId)"
    Assert-MaesterInfrastructurePath $session.path
    $session.predecessorPath = $session.path
    $session.generationPath = "$($session.path).generation"
    Assert-MaesterInfrastructurePath $session.generationPath
    if ([IO.Directory]::Exists($session.generationPath)) { throw 'The infrastructure generation checkpoint path is occupied.' }
  }
  return $session
}

function Assert-MaesterInfrastructureFields {
  param($Value, [string[]]$Fields)
  if ($Value -isnot [Collections.IDictionary] -or $Value.psbase.Count -ne $Fields.Count) { throw 'Infrastructure receipt schema is invalid.' }
  foreach ($key in $Value.psbase.Keys) { if (-not $Fields.Contains($key)) { throw 'Infrastructure receipt has unsupported fields.' } }
}

function Assert-MaesterInfrastructureId {
  param($Id, [string]$GroupId)
  if ($Id -isnot [string] -or $Id.Length -gt 2048 -or -not $Id.StartsWith("$GroupId/providers/", [StringComparison]::OrdinalIgnoreCase) -or
      $Id -notmatch '^/subscriptions/[0-9a-f-]{36}/resourceGroups/[A-Za-z0-9_().-]+/providers/[A-Za-z0-9.-]+(?:/[A-Za-z0-9_().-]+)+$' -or
      $Id -match '(^|/)\.{1,2}(/|$)') { throw 'Infrastructure inventory contains an invalid or out-of-group resource ID.' }
}

function Assert-MaesterInfrastructureReceipt {
  param($Receipt, $Context)
  Assert-MaesterInfrastructureFields $Receipt @('schemaVersion', 'binding', 'state', 'ownershipId', 'sourceHash', 'preexistenceStatus', 'createStatus', 'createdAt', 'resourceIds', 'lockIds', 'lockStates', 'externalSetupStarted')
  $timestamp = [DateTimeOffset]::MinValue
  if ($Receipt.schemaVersion -isnot [int] -and $Receipt.schemaVersion -isnot [long]) { throw 'Infrastructure receipt schemaVersion must be an integer.' }
  foreach ($field in @('state', 'ownershipId', 'sourceHash', 'createdAt')) { if ($Receipt[$field] -isnot [string]) { throw 'Infrastructure receipt metadata must be text.' } }
  if (-not [DateTimeOffset]::TryParseExact($Receipt.createdAt, 'o', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$timestamp)) { throw 'Infrastructure receipt timestamp is invalid.' }
  if ($Receipt.externalSetupStarted -isnot [bool]) { throw 'Infrastructure external-setup marker must be a boolean.' }
  foreach ($field in @('preexistenceStatus', 'createStatus')) {
    if ($Receipt[$field] -isnot [int] -and $Receipt[$field] -isnot [long]) { throw 'Infrastructure receipt HTTP status must be an integer.' }
  }
  $expectedCreateStatus = if ($Receipt.state -ceq 'Pending') { 0 } else { 201 }
  if ($Receipt.schemaVersion -ne 1 -or -not @('Pending', 'Created', 'Ready').Contains($Receipt.state) -or
      $Receipt.preexistenceStatus -ne 404 -or $Receipt.createStatus -ne $expectedCreateStatus -or
      $Receipt.ownershipId -cnotmatch '^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$' -or
      $Receipt.sourceHash -cnotmatch '^[0-9a-f]{64}$' -or $Receipt.createdAt -isnot [string]) { throw 'Infrastructure ownership proof is malformed or incomplete.' }
  Assert-MaesterInfrastructureFields $Receipt.binding @('environmentName', 'solutionName', 'tenantId', 'subscriptionId', 'resourceGroupId')
  foreach ($key in $Context.binding.Keys) {
    $comparison = if ($key -ceq 'environmentName') { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    if ($Receipt.binding[$key] -isnot [string] -or
        -not [string]::Equals($Receipt.binding[$key], [string]$Context.binding[$key], $comparison)) {
      throw 'Infrastructure receipt target binding differs from the selected environment.'
    }
  }
  foreach ($field in @('resourceIds', 'lockIds')) {
    if ($Receipt[$field] -isnot [Collections.IList] -or $Receipt[$field].Count -gt 256) { throw 'Infrastructure receipt inventory is invalid.' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $Receipt[$field]) {
      Assert-MaesterInfrastructureId $id $Context.binding.resourceGroupId
      if (-not $seen.Add($id)) { throw 'Infrastructure receipt contains duplicate resource IDs.' }
    }
  }
  if ($Receipt.lockStates -isnot [Collections.IDictionary] -or $Receipt.lockStates.Count -ne $Receipt.lockIds.Count) { throw 'Infrastructure lock states are malformed.' }
  foreach ($id in $Receipt.lockIds) {
    if ($id -notmatch '/providers/Microsoft.Authorization/locks/[^/]+$' -or $id -inotIn $Receipt.resourceIds -or
        -not @('Present', 'PendingRemoval', 'Removed').Contains($Receipt.lockStates[$id])) { throw 'Infrastructure lock ownership is invalid.' }
  }
  if ($Receipt.state -ne 'Ready' -and ($Receipt.resourceIds.Count -ne 0 -or $Receipt.lockIds.Count -ne 0)) { throw 'Unfinished infrastructure ownership cannot contain an adopted inventory.' }
  if ($Receipt.state -eq 'Ready' -and $Receipt.resourceIds.Count -eq 0) { throw 'Infrastructure ownership has no declared resources.' }
}

function Read-MaesterInfrastructureReceipt {
  param($Session, [switch]$IncludeSnapshot)
  Assert-MaesterInfrastructurePath $Session.path
  if (-not [IO.File]::Exists($Session.path)) { return $null }
  if ((Get-Item -LiteralPath $Session.path).Length -gt 256KB) { throw 'Infrastructure ownership receipt is too large.' }
  $snapshot = if ($IncludeSnapshot) { Read-MaesterInfrastructureSnapshot $Session.path 256KB }
  $json = if ($IncludeSnapshot) { $snapshot.Json } else { [IO.File]::ReadAllText($Session.path) }
  $receipt = ConvertFrom-MaesterInfrastructureReceipt $json $Session.context
  if ($Session.generation -and $receipt.ownershipId -cne [guid]::ParseExact($Session.generation.generationId, 'N').ToString()) {
    throw 'The successor receipt belongs to a different infrastructure generation.'
  }
  if ($Session.generation -and $receipt.sourceHash -cne $Session.predecessorSourceHash) {
    throw 'The successor receipt sources differ from the approved generation.'
  }
  if ($IncludeSnapshot) { return @{ Receipt = $receipt; Sha256 = $snapshot.Sha256 } }
  return $receipt
}

function Get-MaesterPendingObservation {
  param([byte[]]$Bytes, [string]$PendingHash)
  if ($null -eq $Bytes) { return [pscustomobject]@{ Status = 'Missing' } }
  try {
    if ($Bytes.Length -eq 0 -or $Bytes.Length -gt 4KB) { throw 'Invalid observation size.' }
    $json = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes.Clone())
    $value = ConvertFrom-MaesterExactJsonObject $json -Depth 4
    Assert-MaesterInfrastructureFields $value @('schemaVersion', 'pendingSha256', 'httpStatus', 'returnedExactGroupId', 'returnedExactOwnershipMarker')
    # The writer only records a marker match for an exact ID, and never records a proven 201.
    $status = $value.httpStatus
    if ($value.schemaVersion -isnot [long] -or $value.schemaVersion -ne 1 -or
        $value.pendingSha256 -isnot [string] -or $value.pendingSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
        ($null -ne $status -and ($status -isnot [long] -or $status -lt 100 -or $status -gt 599)) -or
        $value.returnedExactGroupId -isnot [bool] -or $value.returnedExactOwnershipMarker -isnot [bool] -or
        ($value.returnedExactOwnershipMarker -and (-not $value.returnedExactGroupId -or $status -eq 201))) {
      throw 'Invalid create observation.'
    }
    if ($value.pendingSha256 -cne $PendingHash) { return [pscustomobject]@{ Status = 'Mismatched' } }
    return [pscustomobject]@{
      Status = 'Usable'; HttpStatus = $status
      ReturnedExactGroupId = $value.returnedExactGroupId
      ReturnedExactOwnershipMarker = $value.returnedExactOwnershipMarker
    }
  } catch {
    # Never surface input, parser errors or unbound claims.
    return [pscustomobject]@{ Status = 'Malformed' }
  }
}

function Get-MaesterRecoveryReview {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][byte[]]$Snapshot,
    [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName,
    [Parameter(Mandatory)][guid]$TenantId,
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9_.()-]{1,90}\z')][string]$ResourceGroupName,
    [Parameter(Mandatory)][guid]$OwnershipId,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{64}$')][string]$SourceHash,
    [switch]$ObserveArm,
    [switch]$IncludeInterruptedInventory,
    [AllowNull()][AllowEmptyCollection()][byte[]]$CreateObservationSnapshot
  )
  if ($IncludeInterruptedInventory -and -not $ObserveArm) { throw 'Interrupted inventory requires an explicit ARM observation.' }
  $result = [ordered]@{ Status = 'Blocked'; Reason = 'MissingReceipt'; SnapshotSha256 = $null }
  if ($null -ne $CreateObservationSnapshot) { $result.CreateObservation = [pscustomobject]@{ Status = 'Orphaned' } }
  if ($null -eq $Snapshot) { return [pscustomobject]$result }
  if ($Snapshot.Length -gt 256KB) { throw 'Infrastructure ownership receipt is too large.' }
  $bytes = $Snapshot.Clone()
  $result.SnapshotSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
  $context = @{ binding = @{
    environmentName = $EnvironmentName; solutionName = $SolutionName
    tenantId = $TenantId.ToString(); subscriptionId = $SubscriptionId.ToString()
    resourceGroupId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName"
  } }
  try {
    $json = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    $receipt = ConvertFrom-MaesterInfrastructureReceipt $json $context
  } catch {
    # Parser errors may include protected input.
    $result.Reason = 'InvalidOrMismatchedReceipt'
    return [pscustomobject]$result
  }
  $result.Reason = if ($receipt.ownershipId -cne $OwnershipId.ToString() -or $receipt.sourceHash -ine $SourceHash) {
    'EvidenceConflict'
  } elseif ($receipt.state -ceq 'Pending') {
    'UncertainCreate'
  } elseif ($receipt.state -ceq 'Created') {
    'IncompleteInventory'
  } elseif ($receipt.lockStates.Values -contains 'PendingRemoval') {
    'UncertainLockRemoval'
  } else {
    'RequiresJournalAndProviderReview'
  }
  if ($result.Reason -eq 'EvidenceConflict') { return [pscustomobject]$result }
  if ($receipt.state -ceq 'Pending') {
    $result.CreateObservation = Get-MaesterPendingObservation $CreateObservationSnapshot $result.SnapshotSha256
    if ($result.CreateObservation.Status -notin 'Missing', 'Usable') { return [pscustomobject]$result }
  } elseif ($null -ne $CreateObservationSnapshot) {
    return [pscustomobject]$result
  }
  if ($ObserveArm) {
    try {
      $observation = Get-MaesterRecoveryObservation $context $receipt -IncludeInterruptedInventory:$IncludeInterruptedInventory
      $result.ArmObservation = $observation.Status
      if ($observation.ContainsKey('Marker')) { $result.ArmMarker = $observation.Marker }
      if ($observation.ContainsKey('Inventory')) { $result.ObservedInventory = $observation.Inventory }
    } catch {
      $result.ArmObservation = 'Unresolved'
    }
  }
  return [pscustomobject]$result
}

function Get-MaesterRecoveryObservation {
  param($Context, $Receipt, [switch]$IncludeInterruptedInventory)
  $binding = $Context.binding
  Get-AzCliSubscriptionContext -TenantId $binding.tenantId -SubscriptionId $binding.subscriptionId | Out-Null
  $id = $binding.resourceGroupId
  $group = Invoke-MaesterInfrastructureArm $Context GET "${id}?api-version=2021-04-01"
  if (Test-MaesterInfrastructureGroupAbsent $group $context.binding.resourceGroupId) {
    return @{ Status = 'GroupAbsent' }
  }
  if ($Receipt.state -ceq 'Pending') {
    # An exact target today cannot identify the outcome of the original PUT.
    Assert-MaesterInfrastructureGroupTarget $group $Context
    $tags = $group.Value['tags']
    $marker = 'Missing'
    if ($null -ne $tags) {
      if ($tags -isnot [Collections.IDictionary]) { throw 'Invalid group tags.' }
      if ($tags.Contains($script:InfrastructureMarker)) {
        if ($tags[$script:InfrastructureMarker] -isnot [string]) { throw 'Invalid group marker.' }
        $marker = if (Test-MaesterInfrastructureGroupMarker $group.Value $Receipt.ownershipId) { 'Match' } else { 'Mismatch' }
      }
    }
    return @{ Status = 'UnclassifiedGroup'; Marker = $marker }
  }
  Assert-MaesterInfrastructureGroup $group $Receipt $Context
  $observeInterrupted = $IncludeInterruptedInventory -and $Receipt.state -ceq 'Created'
  if ($Receipt.state -ne 'Ready' -and -not $observeInterrupted) { return @{ Status = 'UnclassifiedGroup' } }

  $limit = @{}
  if ($observeInterrupted) { $limit.MaximumItems = 256 }
  $resources = Get-MaesterInfrastructureInventory $Context "$id/resources?api-version=2021-04-01" @limit
  $locks = Get-MaesterInfrastructureInventory $Context "$id/providers/Microsoft.Authorization/locks?api-version=2016-09-01" @limit
  if ($observeInterrupted) {
    if ($resources.Count + $locks.Count -gt 256) { throw 'Interrupted inventory exceeds the review limit.' }
    foreach ($lock in $locks) {
      if ($lock.id -notmatch '/providers/Microsoft[.]Authorization/locks/[^/]+\z') { throw 'Interrupted lock inventory is malformed.' }
    }
    # Check that the exact group and original marker still match after both lists.
    $group = Invoke-MaesterInfrastructureArm $Context GET "${id}?api-version=2021-04-01"
    Assert-MaesterInfrastructureGroup $group $Receipt $Context
    return @{ Status = 'InterruptedInventoryObserved'; Inventory = [pscustomobject]@{
      Classification = 'Unclassified'
      ResourceIds = @($resources | ForEach-Object { $_.id } | Sort-Object)
      LockIds = @($locks | ForEach-Object { $_.id } | Sort-Object)
    } }
  }
  foreach ($lock in $locks) {
    if ($lock.properties -isnot [Collections.IDictionary] -or
        -not [object]::Equals($lock.properties['level'], 'CanNotDelete')) { return @{ Status = 'LockDrift' } }
  }
  $expectedResources = @($Receipt.resourceIds | Where-Object { $_ -notin $Receipt.lockIds })
  $expectedLocks = @($Receipt.lockIds | Where-Object { $Receipt.lockStates[$_] -eq 'Present' })
  $comparer = [StringComparer]::OrdinalIgnoreCase
  $resourceSet = [Collections.Generic.HashSet[string]]::new([string[]]$expectedResources, $comparer)
  $lockSet = [Collections.Generic.HashSet[string]]::new([string[]]$expectedLocks, $comparer)
  if (-not $lockSet.SetEquals([string[]]@($locks | ForEach-Object { $_.id }))) { return @{ Status = 'LockDrift' } }
  if (-not $resourceSet.SetEquals([string[]]@($resources | ForEach-Object { $_.id }))) { return @{ Status = 'ResourceDrift' } }
  return @{ Status = 'ListedIdsMatch' }
}

function Test-MaesterInfrastructureGroupAbsent {
  param($Response, [string]$GroupId)
  if ($Response.StatusCode -isnot [int] -or $Response.StatusCode -ne 404 -or
      $Response.Value -isnot [Collections.IDictionary] -or $Response.Value.psbase.Count -ne 1) { return $false }
  $failure = $Response.Value['error']
  if ($failure -isnot [Collections.IDictionary] -or
      -not [object]::Equals($failure['code'], 'ResourceGroupNotFound')) { return $false }
  # The request binds an omitted target. A supplied target must agree with the request.
  foreach ($name in $failure.psbase.Keys) {
    if ($name -in 'nextLink', '@odata.nextLink', 'odata.nextLink', 'continuationToken', 'errors') { return $false }
    if ($name -ieq 'target' -and ($name -cne 'target' -or $failure[$name] -isnot [string] -or
        -not [string]::Equals($failure[$name], $GroupId, [StringComparison]::OrdinalIgnoreCase))) { return $false }
  }
  return $true
}

function ConvertFrom-MaesterInfrastructureReceipt {
  param([string]$json, $Context)
  try { $receipt = ConvertFrom-MaesterExactJsonObject $json -Depth 12 }
  catch { throw 'The infrastructure receipt must be a JSON object with unique keys.' }
  Assert-MaesterInfrastructureReceipt $receipt $Context
  return $receipt
}

function Write-MaesterInfrastructureReceipt {
  param($Session, $Receipt)
  if (-not $Session.lock.CanWrite) { throw 'Infrastructure ownership requires its lifetime lock.' }
  Assert-MaesterInfrastructureReceipt $Receipt $Session.context
  Write-MaesterInfrastructureJson $Session.path $Receipt -Overwrite
}

function Write-MaesterInfrastructureJson {
  param([string]$Path, $Value, [switch]$Overwrite)
  Assert-MaesterInfrastructurePath $Path
  $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
  $stream = $null
  try {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Depth 12 -Compress))
    $stream = [IO.FileStream]::new($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    if (-not $IsWindows) { [IO.File]::SetUnixFileMode($temporary, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite) }
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush($true)
    $stream.Dispose(); $stream = $null
    [IO.File]::Move($temporary, $Path, $Overwrite.IsPresent)
  } finally {
    if ($stream) { $stream.Dispose() }
    if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
  }
}

function Read-MaesterInfrastructureSnapshot {
  param([string]$Path, [int]$MaximumBytes)
  Assert-MaesterInfrastructurePath $Path
  $stream = [IO.File]::OpenRead($Path)
  try {
    $length = $stream.Length
    if ($length -le 0 -or $length -gt $MaximumBytes) { throw 'Infrastructure generation evidence has an invalid size.' }
    $bytes = [byte[]]::new($length)
    $stream.ReadExactly($bytes)
    if ($stream.ReadByte() -ne -1) { throw 'Infrastructure generation evidence changed during capture.' }
  } finally { $stream.Dispose() }
  return @{
    Json = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    Sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
  }
}

function Assert-MaesterGenerationRuntime {
  param($Context, $Receipt, [string]$ResourceId, [string]$PrincipalId, [switch]$VerifyLive)
  if ($ResourceId -inotIn $Receipt.resourceIds) { throw 'The runtime is outside the approved infrastructure generation inventory.' }
  if (-not $VerifyLive) { return }
  $api = switch -Regex ($ResourceId) {
    '/providers/Microsoft.Web/sites/[^/]+$' { '2023-12-01' }
    '/providers/Microsoft.Automation/automationAccounts/[^/]+$' { '2023-11-01' }
    '/providers/Microsoft.App/jobs/[^/]+$' { '2024-03-01' }
    default { throw 'The runtime type is unsupported for generation-aware setup.' }
  }
  Get-AzCliSubscriptionContext -SubscriptionId $Context.binding.subscriptionId -TenantId $Context.binding.tenantId | Out-Null
  $runtime = Invoke-MaesterInfrastructureArm $Context GET "${ResourceId}?api-version=$api"
  if (-not (Test-MaesterInfrastructureGroupId $runtime.Value $ResourceId) -or $runtime.StatusCode -ne 200 -or
      $runtime.Value['identity'] -isnot [Collections.IDictionary] -or
      $runtime.Value['identity']['principalId'] -isnot [string] -or $runtime.Value['identity']['principalId'] -ine $PrincipalId -or
      $runtime.Value['identity']['tenantId'] -isnot [string] -or $runtime.Value['identity']['tenantId'] -ine $Context.binding.tenantId) {
    throw 'The live runtime identity differs from the approved setup binding.'
  }
}

function Get-MaesterGenerationJournalPath {
  param($Session)
  $path = Join-Path ([IO.Path]::GetDirectoryName($Session.path)) 'maester-setup-ownership.json'
  if ($Session.generation) { $path += ".$($Session.generation.generationId)" }
  Assert-MaesterInfrastructurePath $path
  return $path
}

function Read-MaesterTerminalSetupJournal {
  param($Session, $Receipt, $ExpectedBinding)
  if (-not $Session.generation) { throw 'A terminal setup journal requires an explicit infrastructure generation.' }
  $path = Get-MaesterGenerationJournalPath $Session
  $snapshot = Read-MaesterInfrastructureSnapshot $path 2MB
  $untrusted = ConvertFrom-MaesterExactJsonObject $snapshot.Json -Depth 12
  $binding = $untrusted['binding']
  if ($binding -isnot [Collections.IDictionary] -or
      -not [object]::Equals($binding['infrastructureOwnershipId'], $Receipt.ownershipId)) { throw 'Completed-down journal binds a different generation.' }
  foreach ($key in $Session.context.binding.Keys) {
    if (-not [object]::Equals($binding[$key], $Session.context.binding[$key])) { throw 'Completed-down journal binding differs from the exact infrastructure scope.' }
  }
  if ($null -eq $ExpectedBinding) { $ExpectedBinding = $binding }
  $module = Import-Module (Join-Path $PSScriptRoot 'Maester-OwnershipJournal.psm1') -PassThru -ErrorAction Stop
  $journal = & $module { param($Json,$Expected) ConvertFrom-MaesterJournalSnapshot $Json $Expected } $snapshot.Json $ExpectedBinding
  return @{ Sha256 = $snapshot.Sha256; Records = $journal.records }
}

function Get-MaesterTerminalArmTargets {
  param($Receipt, $Journal)
  $targets = [Collections.Generic.List[object]]::new()
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $scopes = [Collections.Generic.HashSet[string]]::new([string[]]$Receipt.resourceIds, [StringComparer]::OrdinalIgnoreCase)
  $null = $scopes.Add($Receipt.binding.resourceGroupId)
  foreach ($record in $Journal.Records) {
    $scope = $record.expected['scope']
    $isRole = [object]::Equals($record.kind, 'AzureRoleAssignment')
    if (-not [object]::Equals($record.state, 'deleted') -or -not [object]::Equals($record.ownership, 'Created') -or
        (-not $isRole -and -not [object]::Equals($record.kind, 'ResourceLock')) -or
        $scope -isnot [string] -or -not $scopes.Contains($scope)) {
      throw 'The setup journal contains operations outside the supported terminal ARM proof.'
    }
    if ($isRole) {
      $id = $record.exactIds.roleAssignmentId
      $suffix = '/providers/Microsoft\.Authorization/roleAssignments/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}'
      $api = '2022-04-01'
      $notFound = 'RoleAssignmentNotFound'
    } else {
      $id = $record.exactIds.lockId
      $suffix = '/providers/Microsoft\.Authorization/locks/[A-Za-z0-9_().-]+'
      $api = '2016-09-01'
      $notFound = 'LockNotFound'
    }
    if ($id -isnot [string] -or $id -inotmatch ('\A' + [regex]::Escape($scope) + $suffix + '\z') -or
        -not $seen.Add($id)) { throw 'The setup journal has an invalid or duplicate terminal ARM target.' }
    $targets.Add(@{ Path = "${id}?api-version=$api"; NotFound = $notFound })
  }
  return ,$targets.ToArray()
}

function Assert-MaesterTerminalArmAbsence {
  param($Context, $Targets)
  if (-not $Targets.Count) { return }
  Get-AzCliSubscriptionContext -SubscriptionId $Context.binding.subscriptionId -TenantId $Context.binding.tenantId | Out-Null
  foreach ($target in $Targets) {
    $response = Invoke-MaesterInfrastructureArm $Context GET $target.Path
    if ($response.StatusCode -ne 404 -or $response.Value -isnot [Collections.IDictionary] -or
        $response.Value['error'] -isnot [Collections.IDictionary] -or
        (-not [object]::Equals($response.Value['error']['code'], $target.NotFound) -and
          -not [object]::Equals($response.Value['error']['code'], 'ResourceGroupNotFound'))) {
      throw 'The exact terminal ARM target could not be verified absent.'
    }
  }
}

function Get-MaesterGenerationPredecessor {
  param($Session)
  $snapshot = Read-MaesterInfrastructureSnapshot $Session.predecessorPath 256KB
  $receipt = ConvertFrom-MaesterInfrastructureReceipt $snapshot.Json $Session.context
  $terminalHash = $null
  $armTargets = @()
  $journalPath = Get-MaesterGenerationJournalPath $Session
  if ($receipt.state -ceq 'Ready') {
    if (-not [IO.File]::Exists("$($Session.predecessorPath).terminal")) { throw 'The ready predecessor requires completed-down terminal evidence.' }
    $terminal = Read-MaesterInfrastructureSnapshot "$($Session.predecessorPath).terminal" 4096
    $proof = ConvertFrom-MaesterExactJsonObject $terminal.Json -Depth 12
    $fields = @('receiptSha256','journalSha256')
    if ($proof.Contains('externalProof')) { $fields += 'externalProof' }
    Assert-MaesterInfrastructureFields $proof $fields
    if ($proof.receiptSha256 -cne $snapshot.Sha256) { throw 'The completed-down infrastructure receipt changed.' }
    if ($receipt.externalSetupStarted) {
      $journal = Read-MaesterTerminalSetupJournal $Session $receipt
      if (-not [object]::Equals($proof.journalSha256, $journal.Sha256)) { throw 'The completed-down journal evidence changed.' }
      if ($journal.Records.Count) {
        if (-not [object]::Equals($proof['externalProof'], 'ScopedArmAbsenceV1')) { throw 'The completed-down journal contains external operations without supported proof.' }
        $armTargets = Get-MaesterTerminalArmTargets $receipt $journal
      } elseif ($proof.Contains('externalProof')) { throw 'Unexpected external proof for an empty journal.' }
    } elseif ($null -ne $proof.journalSha256 -or $proof.Contains('externalProof') -or (Test-Path -LiteralPath $journalPath)) { throw 'Unexpected journal evidence for the infrastructure-only completed down.' }
    $terminalHash = $terminal.Sha256
  } elseif (Test-Path -LiteralPath $journalPath) { throw 'An external setup journal requires separate generation reconciliation.' }
  elseif ($receipt.state -cne 'Created' -or $receipt.externalSetupStarted) {
    throw 'An interrupted generation requires a proven infrastructure create without external setup or a verified completed-down receipt.'
  }
  if ($Session.generation -and ($receipt.ownershipId -cne [guid]::ParseExact($Session.generation.generationId, 'N').ToString() -or
      $receipt.sourceHash -cne $Session.predecessorSourceHash)) { throw 'The predecessor identity or sources differ from the approved generation.' }
  return @{ Receipt = $receipt; Sha256 = $snapshot.Sha256; TerminalSha256 = $terminalHash; ArmTargets = $armTargets }
}

function Assert-MaesterGenerationOperator {
  param($Context, [guid]$OperatorId)
  $signedInUser = & az rest --method get --url 'https://graph.microsoft.com/v1.0/me?$select=id' --subscription $Context.binding.subscriptionId --query id --output tsv --only-show-errors 2>$null
  if ($LASTEXITCODE -ne 0 -or $signedInUser -isnot [string] -or $signedInUser -ine $OperatorId.ToString()) {
    throw 'The signed-in operator does not match the generation approval.'
  }
}

function Open-MaesterGenerationJournalLock {
  param($Session)
  if (-not $Session.lock.CanWrite) { throw 'The infrastructure lifecycle lock is required first.' }
  $journalPath = Join-Path ([IO.Path]::GetDirectoryName($Session.predecessorPath)) 'maester-setup-ownership.json'
  Assert-MaesterInfrastructurePath $journalPath
  Assert-MaesterInfrastructurePath "$journalPath.lock"
  try { $lock = [IO.File]::Open("$journalPath.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
  catch [IO.IOException] { throw 'Another operation holds the external setup lifecycle lock.' }
  return $lock
}

function New-MaesterInfrastructureGenerationPlan {
  param($Context, $Predecessor, [string]$OperatorId, [string]$GenerationId, [string]$ExpiresUtc)
  $plan = [ordered]@{
    action = if ($Predecessor.TerminalSha256) { 'SwitchCompletedInfrastructureGeneration' } else { 'SwitchInterruptedInfrastructureGeneration' }
    projectRoot = $Context.root
    binding = $Context.binding
    predecessorSha256 = $Predecessor.Sha256
    sourceHash = $Predecessor.Receipt.sourceHash
    operatorId = $OperatorId
    generationId = $GenerationId
    expiresUtc = $ExpiresUtc
  }
  if ($Predecessor.TerminalSha256) { $plan.terminalSha256 = $Predecessor.TerminalSha256 }
  return $plan
}

function Invoke-MaesterInfrastructureGenerationSwitch {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$ProjectRoot,
    [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName,
    [Parameter(Mandatory)][guid]$TenantId,
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][guid]$OperatorId,
    [Parameter(Mandatory)][guid]$SuccessorId,
    [Parameter(Mandatory)][datetimeoffset]$ExpiresAt,
    [ValidatePattern('\A[0-9a-f]{64}\z')][string]$ApprovedPlanHash
  )

  if ($OperatorId -eq [guid]::Empty -or $SuccessorId -eq [guid]::Empty) { throw 'The operator and successor must be exact non-empty identities.' }
  $context = Resolve-MaesterInfrastructureContext -ProjectRoot $ProjectRoot -EnvironmentName $EnvironmentName -SolutionName $SolutionName -TenantId $TenantId -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName
  Assert-MaesterGenerationOperator $context $OperatorId
  $session = Open-MaesterInfrastructureReceipt $context
  try {
    $journalLock = Open-MaesterGenerationJournalLock $session
    try {
      if ($session.generation -and $session.generation.generationId -ceq $SuccessorId.ToString('N')) {
        if (-not $ApprovedPlanHash -or $session.lastPlanHash -cne $ApprovedPlanHash -or
            $session.generation.operatorId -cne $OperatorId.ToString() -or
            $session.generation.expiresUtc -cne $ExpiresAt.ToUniversalTime().ToString('o')) { throw 'The generation switch approval no longer matches the exact plan.' }
        return [pscustomobject]@{ Status = 'AlreadySwitched'; PlanHash = $ApprovedPlanHash; GenerationId = $session.generation.generationId }
      }
      if ($session.generation -and -not [IO.File]::Exists($session.path)) { throw 'A different generation switch is already recorded; complete that generation first.' }
      $predecessor = Get-MaesterGenerationPredecessor $session
      $sourceHash = Get-MaesterInfrastructureSourceHash $context.root
      if ($predecessor.Receipt.sourceHash -cne $sourceHash) { throw 'Infrastructure sources differ from the generation predecessor.' }
      if ($predecessor.Receipt.ownershipId -ieq $SuccessorId.ToString()) { throw 'A successor cannot reuse the predecessor identity.' }
      $plan = New-MaesterInfrastructureGenerationPlan $context $predecessor $OperatorId.ToString() $SuccessorId.ToString('N') $ExpiresAt.ToUniversalTime().ToString('o')
      $planHash = Get-MaesterInfrastructureHash (ConvertTo-Json -InputObject $plan -Depth 8 -Compress)
      if ($ApprovedPlanHash -and $ApprovedPlanHash -cne $planHash) { throw 'The generation switch approval no longer matches the exact plan.' }
      $now = [datetimeoffset]::UtcNow
      if ($ExpiresAt -le $now -or $ExpiresAt -gt $now.AddMinutes(15)) { throw 'Generation approval must expire within the next fifteen minutes.' }
      Get-AzCliSubscriptionContext -SubscriptionId $context.binding.subscriptionId -TenantId $context.binding.tenantId | Out-Null
      $group = Invoke-MaesterInfrastructureArm $context GET "$($context.binding.resourceGroupId)?api-version=2021-04-01"
      if (-not (Test-MaesterInfrastructureGroupAbsent $group $context.binding.resourceGroupId)) { throw 'The exact predecessor resource group must be authoritatively absent.' }
      Assert-MaesterTerminalArmAbsence $context $predecessor.ArmTargets
      if (-not $ApprovedPlanHash) { return [pscustomobject]@{ Status = 'ApprovalRequired'; PlanHash = $planHash; GenerationId = $plan.generationId } }
      Assert-MaesterGenerationOperator $context $OperatorId
      if ($ExpiresAt -le [datetimeoffset]::UtcNow) { throw 'Generation approval expired during verification.' }
      $legacyPath = Join-Path ([IO.Path]::GetDirectoryName($session.path)) $script:InfrastructureReceiptName
      $successorPath = "$legacyPath.$($plan.generationId)"
      Assert-MaesterInfrastructurePath $successorPath
      if (Test-Path -LiteralPath $successorPath) { throw 'Unexpected successor evidence already exists.' }
      $checkpoint = [ordered]@{
        schemaVersion = 1; generationId = $plan.generationId; predecessorSha256 = $predecessor.Sha256; planHash = $planHash
        operatorId = $plan.operatorId; expiresUtc = $plan.expiresUtc
      }
      if ($predecessor.TerminalSha256) {
        $checkpoint.schemaVersion = 2
        $checkpoint.terminalSha256 = $predecessor.TerminalSha256
      }
      Write-MaesterInfrastructureJson $session.generationPath $checkpoint
      return [pscustomobject]@{ Status = 'Switched'; PlanHash = $planHash; GenerationId = $plan.generationId }
    } finally { $journalLock.Dispose() }
  } finally { $session.lock.Dispose() }
}

function Invoke-MaesterInfrastructureArm {
  param($Context, [ValidateSet('GET', 'PUT', 'DELETE')][string]$Method, [string]$Path, $Body)
  # Never follow a nextLink or response-controlled host, or print/persist tokens.
  if (-not $Path.StartsWith($Context.binding.resourceGroupId, [StringComparison]::OrdinalIgnoreCase) -or $Path -match '[#\s]' -or $Path.Contains('..')) { throw 'Infrastructure request escaped its exact resource group.' }
  $token = Get-AzCliAccessToken -Resource 'https://management.azure.com/' -SubscriptionId $Context.binding.subscriptionId -TenantId $Context.binding.tenantId
  if ([string]::IsNullOrWhiteSpace($token)) { throw 'An exact tenant/subscription ARM token could not be acquired.' }
  try {
    $parameters = @{ Method = $Method; Uri = "https://management.azure.com$Path"; Headers = @{ Authorization = "Bearer $token" }; SkipHttpErrorCheck = $true; MaximumRedirection = 0; ErrorAction = 'Stop' }
    if ($null -ne $Body) { $parameters.Body = $Body | ConvertTo-Json -Depth 8 -Compress; $parameters.ContentType = 'application/json' }
    try { $response = Invoke-WebRequest @parameters }
    catch { throw 'ARM infrastructure request outcome is unknown; ownership remains unresolved. Inspect the exact target before retrying.' }
    if ($Method -in 'GET', 'PUT') {
      if ($response.StatusCode -isnot [int] -or $response.StatusCode -eq 206 -or
          $response.Headers -isnot [Collections.IDictionary]) { throw 'Incomplete ARM infrastructure response.' }
      foreach ($name in $response.Headers.psbase.Keys) {
        if ($name -like 'x-ms-continuation*' -or $name -in 'Content-Range', 'Link', 'x-ms-nextlink', 'x-ms-skiptoken') {
          throw 'ARM infrastructure response is partial or paginated.'
        }
      }
    }
    $value = $null
    if (-not [string]::IsNullOrWhiteSpace($response.Content)) {
      try { $value = ConvertFrom-MaesterExactJsonObject $response.Content }
      catch { throw 'ARM infrastructure response is malformed; ownership remains unresolved.' }
    }
    return @{ StatusCode = [int]$response.StatusCode; Value = $value }
  } finally { $token = $null }
}

function Test-MaesterInfrastructureGroupId {
  param($Value, [string]$ExpectedId)
  return ($Value -is [Collections.IDictionary] -and $Value['id'] -is [string] -and
    [string]::Equals($Value['id'], $ExpectedId, [StringComparison]::OrdinalIgnoreCase))
}

function Test-MaesterInfrastructureGroupMarker {
  param($Value, [string]$ExpectedMarker)
  return ($Value['tags'] -is [Collections.IDictionary] -and $Value['tags'][$script:InfrastructureMarker] -is [string] -and
    [string]::Equals($Value['tags'][$script:InfrastructureMarker], $ExpectedMarker, [StringComparison]::Ordinal))
}

function Test-MaesterInfrastructureResponse {
  param($Response, [int]$Status)
  if ($Response.StatusCode -isnot [int] -or $Response.StatusCode -ne $Status -or
      $Response.Value -isnot [Collections.IDictionary]) { return $false }
  # The exact decoder preserves case. An optional field with different casing
  # must not bypass validation as if it were absent.
  $optionalFields = @('properties', 'count')
  foreach ($name in $Response.Value.psbase.Keys) {
    if ($name -iin $optionalFields -and $name -cnotin $optionalFields) { return $false }
    if ($name -in 'error', 'errors', 'nextLink', '@odata.nextLink', 'odata.nextLink', 'continuationToken') { return $false }
  }
  return $true
}

function Assert-MaesterInfrastructureGroupTarget {
  param($Response, $Context)
  if (-not (Test-MaesterInfrastructureResponse $Response 200) -or
      -not (Test-MaesterInfrastructureGroupId $Response.Value $Context.binding.resourceGroupId) -or
      $Response.Value['properties'] -isnot [Collections.IDictionary] -or
      $Response.Value['properties']['provisioningState'] -isnot [string] -or
      -not [string]::Equals($Response.Value['properties']['provisioningState'], 'Succeeded', [StringComparison]::Ordinal)) {
    throw 'The live resource group does not match the expected target and provisioning state.'
  }
}

function Assert-MaesterInfrastructureGroup {
  param($Response, $Receipt, $Context)
  Assert-MaesterInfrastructureGroupTarget $Response $Context
  if (-not (Test-MaesterInfrastructureGroupMarker $Response.Value $Receipt.ownershipId)) {
    throw 'The live resource group does not match the proven created ownership marker and target.'
  }
}

function Initialize-MaesterInfrastructureOwnership {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$ProjectRoot, [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName, [string]$TenantId, [string]$SubscriptionId, [string]$ResourceGroupName,
    [ValidateNotNullOrEmpty()][string]$ExpectedLocation, [switch]$RequireExisting,
    [ValidateSet('Minimal', 'Extended')][string]$ExpectedMaester22PermissionProfile)
  $targetParameters = @{} + $PSBoundParameters
  $targetParameters.Remove('RequireExisting')
  $targetParameters.Remove('ExpectedMaester22PermissionProfile')
  $context = Resolve-MaesterInfrastructureContext @targetParameters
  if ($PSBoundParameters.ContainsKey('ExpectedMaester22PermissionProfile')) {
    Assert-Maester22PermissionProfile $context.values['PERMISSION_PROFILE'] $ExpectedMaester22PermissionProfile
  }
  $session = Open-MaesterInfrastructureReceipt $context
  $journalLock = $null
  try {
    if ($session.generation) { $journalLock = Open-MaesterGenerationJournalLock $session }
    if (Test-Path -LiteralPath "$($session.path).terminal") { throw 'The completed-down generation must be switched before initialization.' }
    $receipt = Read-MaesterInfrastructureReceipt $session
    if ($session.generation -and -not $receipt -and (Test-Path -LiteralPath (Get-MaesterGenerationJournalPath $session))) { throw 'An external setup journal requires separate generation reconciliation.' }
    if ($receipt) {
      if ($receipt.state -eq 'Pending') { throw 'Resource-group creation has an unresolved pending receipt. A query cannot promote it to owned; reconcile it manually.' }
      if ($receipt.sourceHash -cne (Get-MaesterInfrastructureSourceHash $context.root)) { throw 'Infrastructure sources differ from the ownership receipt. Review the changed deployment before proceeding.' }
      $group = Invoke-MaesterInfrastructureArm $context GET "$($context.binding.resourceGroupId)?api-version=2021-04-01"
      Assert-MaesterInfrastructureGroup $group $receipt $context
      return [pscustomobject]@{ Owned = $true; State = $receipt.state; ResourceGroupId = $context.binding.resourceGroupId }
    }
    $observationPath = "$($session.path).create-observation"
    Assert-MaesterInfrastructurePath $observationPath
    if (Test-Path -LiteralPath $observationPath) {
      throw 'A resource-group create observation exists without its original receipt. Reconcile the evidence before provisioning.'
    }
    $group = Invoke-MaesterInfrastructureArm $context GET "$($context.binding.resourceGroupId)?api-version=2021-04-01"
    if ($session.generation) {
      if ($session.predecessorSourceHash -cne (Get-MaesterInfrastructureSourceHash $context.root)) { throw 'Infrastructure sources changed after generation approval.' }
      if (-not (Test-MaesterInfrastructureGroupAbsent $group $context.binding.resourceGroupId)) { throw 'A recovery successor requires authoritative group absence before create.' }
    }
    if ((Test-MaesterInfrastructureResponse $group 200) -and (Test-MaesterInfrastructureGroupId $group.Value $context.binding.resourceGroupId)) {
      Write-Warning 'This resource group already exists. Provisioning may continue, but automatic down is blocked because it was not created with an ownership receipt.'
      return [pscustomobject]@{ Owned = $false; State = 'Existing'; ResourceGroupId = $context.binding.resourceGroupId }
    }
    if (-not (Test-MaesterInfrastructureGroupAbsent $group $context.binding.resourceGroupId)) { throw 'Could not prove the exact resource group was absent. No create was attempted.' }
    if ($RequireExisting) { throw 'The access-preserving upgrade requires an existing resource group; no create was attempted.' }
    $location = [string]$context.values['AZURE_LOCATION']
    if ($location -cnotmatch '^[a-zA-Z0-9]+$') { throw 'An explicit Azure location is required before resource-group creation.' }
    Set-MaesterInfrastructureResourceGroup $EnvironmentName $context.resourceGroupName $context.root
    $sourceHash = Get-MaesterInfrastructureSourceHash $context.root
    if ($session.generation -and $sourceHash -cne $session.predecessorSourceHash) {
      throw 'Infrastructure sources changed while pinning the approved successor.'
    }
    if ($session.generation) { Assert-MaesterTerminalArmAbsence $context $session.predecessorArmTargets }
    $newOwnershipId = if ($session.generation) { [guid]::ParseExact($session.generation.generationId, 'N').ToString() } else { [guid]::NewGuid().ToString() }
    $receipt = [ordered]@{
      schemaVersion = 1; binding = $context.binding; state = 'Pending'; ownershipId = $newOwnershipId;
      sourceHash = $sourceHash; preexistenceStatus = 404; createStatus = 0;
      createdAt = [DateTimeOffset]::UtcNow.ToString('o'); resourceIds = @(); lockIds = @(); lockStates = @{}; externalSetupStarted = $false
    }
    Write-MaesterInfrastructureReceipt $session $receipt
    $pendingSnapshot = Read-MaesterInfrastructureSnapshot $session.path 256KB
    # https://learn.microsoft.com/rest/api/resources/resource-groups/create-or-update?view=rest-resources-2021-04-01
    # Azure's documented RG create/update operation has 201 Created and 200 OK.
    # It has no documented atomic create-only/If-None-Match contract. A concurrent
    # creator may therefore receive an update; that outcome is NEVER adopted.
    $created = Invoke-MaesterInfrastructureArm $context PUT "$($context.binding.resourceGroupId)?api-version=2021-04-01" @{ location = $location; tags = @{ $script:InfrastructureMarker = $receipt.ownershipId; 'azd-env-name' = $EnvironmentName } }
    $idMatches = Test-MaesterInfrastructureGroupId $created.Value $context.binding.resourceGroupId
    $markerMatches = $idMatches -and (Test-MaesterInfrastructureGroupMarker $created.Value $receipt.ownershipId)
    if ($created.StatusCode -isnot [int] -or $created.StatusCode -ne 201 -or -not $markerMatches) {
      # Retain bounded observations without adding any ownership proof to the Pending receipt.
      $status = if ($created.StatusCode -is [int] -and $created.StatusCode -ge 100 -and $created.StatusCode -le 599) { $created.StatusCode }
      try {
        Write-MaesterInfrastructureJson $observationPath ([ordered]@{
          schemaVersion = 1; pendingSha256 = $pendingSnapshot.Sha256; httpStatus = $status
          returnedExactGroupId = $idMatches; returnedExactOwnershipMarker = $markerMatches
        })
      } catch {
        throw 'Resource-group creation did not return exact 201 Created proof and its observation could not be saved. The pending receipt remains unresolved; automatic down is blocked.'
      }
      throw 'Resource-group creation did not return exact 201 Created proof. Its pending receipt remains unresolved; automatic down is blocked.'
    }
    if (-not (Test-MaesterInfrastructureResponse $created 201) -or
        ($created.Value.Contains('properties') -and ($created.Value['properties'] -isnot [Collections.IDictionary] -or
          -not [object]::Equals($created.Value['properties']['provisioningState'], 'Succeeded')))) {
      throw 'The ARM create response is contradictory. The pending receipt remains unresolved.'
    }
    $receipt.state = 'Created'; $receipt.createStatus = 201
    Write-MaesterInfrastructureReceipt $session $receipt
    return [pscustomobject]@{ Owned = $true; State = 'Created'; ResourceGroupId = $context.binding.resourceGroupId }
  } finally {
    if ($null -ne $journalLock) { $journalLock.Dispose() }
    $session.lock.Dispose()
  }
}

function Complete-MaesterInfrastructureOwnership {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$ProjectRoot, [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName, [string]$TenantId, [string]$SubscriptionId, [string]$ResourceGroupName,
    [switch]$AutomationFirstInstall)
  $target = @{} + $PSBoundParameters
  $target.Remove('AutomationFirstInstall')
  if ($AutomationFirstInstall -and $SolutionName -cne 'automation-account') { throw 'Automation first install requires its own solution.' }
  $context = Resolve-MaesterInfrastructureContext @target
  $session = Open-MaesterInfrastructureReceipt $context
  try {
    $receipt = Read-MaesterInfrastructureReceipt $session
    if (-not $receipt) { Write-Warning 'No fresh infrastructure ownership receipt exists; automatic down remains blocked.'; return }
    if ($AutomationFirstInstall -and ($session.generation -or $receipt.externalSetupStarted -or
        (Test-Path -LiteralPath "$($session.path).terminal"))) { throw 'Fresh Automation requires unused first-generation proof.' }
    if ($receipt.state -eq 'Pending') { throw 'Unresolved resource-group creation cannot be finalized from deployment outputs.' }
    if ($receipt.sourceHash -cne (Get-MaesterInfrastructureSourceHash $context.root)) { throw 'Infrastructure source changed after resource-group ownership capture.' }
    $group = Invoke-MaesterInfrastructureArm $context GET "$($context.binding.resourceGroupId)?api-version=2021-04-01"
    Assert-MaesterInfrastructureGroup $group $receipt $context
    if ($context.values['MAESTER_INFRASTRUCTURE_OWNERSHIP_ID'] -cne $receipt.ownershipId) { throw 'Deployment ownership output belongs to a different or missing resource-group incarnation.' }
    $resources = ConvertFrom-Json -InputObject ([string]$context.values['MAESTER_OWNED_RESOURCE_IDS']) -NoEnumerate -ErrorAction Stop
    $locks = ConvertFrom-Json -InputObject ([string]$context.values['MAESTER_OWNED_LOCK_IDS']) -NoEnumerate -ErrorAction Stop
    if ($resources -isnot [Collections.IList] -or $locks -isnot [Collections.IList]) { throw 'Exact declared-resource outputs must be JSON arrays.' }
    # Validate the new output independently even when retaining a prior inventory.
    $candidate = $receipt | ConvertTo-Json -Depth 12 | ConvertFrom-Json -AsHashtable -DateKind String
    $candidate.resourceIds = @($resources); $candidate.lockIds = @($locks); $candidate.lockStates = @{}; $candidate.state = 'Ready'
    foreach ($id in $locks) { $candidate.lockStates[$id] = 'Present' }
    Assert-MaesterInfrastructureReceipt $candidate $context
    if ($receipt.state -eq 'Ready' -and
        (@($resources | Where-Object { $_ -inotIn $receipt.resourceIds }).Count -gt 0 -or
         @($locks | Where-Object { $_ -inotIn $receipt.lockIds }).Count -gt 0)) {
      throw 'A repeated deployment added an unproven resource or lock ID; it cannot be silently adopted.'
    }
    # Automation repeat/runtime-only provisioning intentionally omits preserved
    # runbook/schedule/non-runtime declarations. Retain the original proven IDs;
    # a subset from the same source/RG never adopts anything from live inventory.
    if ($receipt.state -ne 'Ready') {
      $receipt.resourceIds = @($resources); $receipt.lockIds = @($locks); $receipt.lockStates = @{}
      foreach ($id in $locks) { $receipt.lockStates[$id] = 'Present' }
    }
    elseif ($AutomationFirstInstall) {
      # Do not reserialize the reviewed Ready snapshot, even on a repeated plan.
      return
    }
    # Repeated completion must not erase pending or removed lock history.
    $receipt.state = 'Ready'
    Write-MaesterInfrastructureReceipt $session $receipt
  } finally { $session.lock.Dispose() }
}

function Get-MaesterInfrastructureInventory {
  param($Context, [string]$Path, [int]$MaximumItems)
  $response = Invoke-MaesterInfrastructureArm $Context GET $Path
  if (-not (Test-MaesterInfrastructureResponse $response 200) -or $response.Value['value'] -isnot [Collections.IList] -or
      ($response.Value.Contains('count') -and (($response.Value['count'] -isnot [int] -and $response.Value['count'] -isnot [long]) -or
        $response.Value['count'] -ne $response.Value['value'].Count)) -or
      ($MaximumItems -gt 0 -and $response.Value['value'].Count -gt $MaximumItems)) {
    throw 'Infrastructure inventory is incomplete, paginated, or unavailable. Automatic down is blocked.'
  }
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($resource in $response.Value['value']) {
    if ($resource -isnot [Collections.IDictionary] -or $resource.psbase.Keys -icontains 'error' -or $resource.psbase.Keys -icontains 'errors') {
      throw 'Infrastructure inventory contains a malformed resource.'
    }
    Assert-MaesterInfrastructureId $resource['id'] $Context.binding.resourceGroupId
    if (-not $seen.Add($resource['id'])) { throw 'Infrastructure inventory contains duplicate IDs.' }
  }
  return ,@($response.Value['value'])
}

function Test-MaesterInfrastructureReceiptLive {
  param($Session)
  $context = $Session.context
  $receipt = Read-MaesterInfrastructureReceipt $Session
  if (-not $receipt -or $receipt.state -ne 'Ready') { throw 'A completed, proven fresh-resource-group ownership receipt is required for automatic down.' }
  if ($receipt.sourceHash -cne (Get-MaesterInfrastructureSourceHash $context.root)) { throw 'Infrastructure source hash differs from the recorded deployment.' }
  $group = Invoke-MaesterInfrastructureArm $context GET "$($context.binding.resourceGroupId)?api-version=2021-04-01"
  Assert-MaesterInfrastructureGroup $group $receipt $context
  $resources = Get-MaesterInfrastructureInventory $context "$($context.binding.resourceGroupId)/resources?api-version=2021-04-01"
  foreach ($resource in $resources) { if ($resource.id -inotIn $receipt.resourceIds) { throw "Unowned resource blocks down: $($resource.id)" } }
  $locks = Get-MaesterInfrastructureInventory $context "$($context.binding.resourceGroupId)/providers/Microsoft.Authorization/locks?api-version=2016-09-01"
  foreach ($lock in $locks) {
    if ($lock.id -inotIn $receipt.lockIds -or $lock.properties -isnot [Collections.IDictionary] -or
        $lock.properties['level'] -cne 'CanNotDelete') { throw "Unowned or changed resource lock blocks down: $($lock.id)" }
    if ($receipt.lockStates[$lock.id] -eq 'Removed') { throw 'A previously removed lock was recreated. Explicit reconciliation is required.' }
  }
  $lockIds = @($locks | ForEach-Object { $_.id } | Sort-Object)
  $plan = [ordered]@{ binding = $receipt.binding; ownershipId = $receipt.ownershipId; sourceHash = $receipt.sourceHash;
    resourceIds = @($receipt.resourceIds | Sort-Object); lockIds = @($receipt.lockIds | Sort-Object); presentLockIds = $lockIds;
    lockStates = @($receipt.lockIds | Sort-Object | ForEach-Object { [ordered]@{ id = $_; state = $receipt.lockStates[$_] } }) }
  return [pscustomobject]@{
    SafeToDelete = ($locks.Count -eq 0 -and @($receipt.lockStates.Values | Where-Object { $_ -eq 'PendingRemoval' }).Count -eq 0); SafeToUnlock = $true; ResourceGroupId = $context.binding.resourceGroupId;
    OwnedResourceIds = @($receipt.resourceIds); OwnedLockIds = @($receipt.lockIds); PresentOwnedLockIds = $lockIds;
    PlanHash = Get-MaesterInfrastructureHash ($plan | ConvertTo-Json -Depth 8 -Compress);
    InventoryScope = 'DedicatedResourceGroupArmListedResources'; DeletionWarning = $script:InfrastructureWarning;
    BlockingReason = $(if ($locks.Count -or @($receipt.lockStates.Values | Where-Object { $_ -eq 'PendingRemoval' }).Count) { 'Exact owned resource locks require separate explicit removal approval or pending-removal reconciliation.' } else { '' })
  }
}

function Test-MaesterInfrastructureOwnership {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$ProjectRoot, [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName, [string]$TenantId, [string]$SubscriptionId, [string]$ResourceGroupName)
  $session = $null
  try {
    $context = Resolve-MaesterInfrastructureContext @PSBoundParameters
    $session = Open-MaesterInfrastructureReceipt $context
    Test-MaesterInfrastructureReceiptLive $session
  } catch {
    [pscustomobject]@{ SafeToDelete = $false; SafeToUnlock = $false; ResourceGroupId = ''; OwnedResourceIds = @(); OwnedLockIds = @();
      PresentOwnedLockIds = @(); PlanHash = ''; InventoryScope = 'Unverified'; DeletionWarning = $script:InfrastructureWarning; BlockingReason = $_.Exception.Message }
  } finally { if ($session) { $session.lock.Dispose() } }
}

function Unlock-MaesterInfrastructureLocks {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$ProjectRoot, [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName, [string]$TenantId, [string]$SubscriptionId, [string]$ResourceGroupName,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$ApprovedPlanHash)
  $parameters = @{} + $PSBoundParameters; $parameters.Remove('ApprovedPlanHash')
  $context = Resolve-MaesterInfrastructureContext @parameters
  $session = Open-MaesterInfrastructureReceipt $context
  try {
    $plan = Test-MaesterInfrastructureReceiptLive $session
    if (-not $plan.SafeToUnlock -or $plan.PlanHash -cne $ApprovedPlanHash) { throw 'The approved infrastructure lock-removal plan changed; no locks were removed.' }
    $receipt = Read-MaesterInfrastructureReceipt $session
    foreach ($id in $receipt.lockIds) {
      $current = Invoke-MaesterInfrastructureArm $context GET "$id`?api-version=2016-09-01"
      if ($current.StatusCode -eq 404) {
        $receipt.lockStates[$id] = 'Removed'; Write-MaesterInfrastructureReceipt $session $receipt; continue
      }
      if ($current.StatusCode -ne 200 -or $current.Value -isnot [Collections.IDictionary] -or $current.Value['id'] -ine $id -or
          $current.Value['properties'] -isnot [Collections.IDictionary] -or $current.Value['properties']['level'] -cne 'CanNotDelete') { throw 'Exact owned lock changed before removal; no further locks were removed.' }
      if ($receipt.lockStates[$id] -eq 'Removed' -or $id -inotIn $plan.PresentOwnedLockIds) {
        throw 'The exact lock was not present in the approved removal plan or was already removed. No further locks were removed.'
      }
      $receipt.lockStates[$id] = 'PendingRemoval'; Write-MaesterInfrastructureReceipt $session $receipt
      $deleted = Invoke-MaesterInfrastructureArm $context DELETE "$id`?api-version=2016-09-01"
      if ($deleted.StatusCode -notin @(200, 202, 204, 404)) { throw 'Owned lock removal failed; its pending state must be reconciled before down.' }
      $after = Invoke-MaesterInfrastructureArm $context GET "$id`?api-version=2016-09-01"
      if ($after.StatusCode -ne 404) { throw 'Owned lock removal is not verified absent; automatic down remains blocked.' }
      $receipt.lockStates[$id] = 'Removed'; Write-MaesterInfrastructureReceipt $session $receipt
    }
    Test-MaesterInfrastructureReceiptLive $session
  } finally { $session.lock.Dispose() }
}

function Register-MaesterExternalSetupStarted {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$ProjectRoot, [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName, [string]$TenantId, [string]$SubscriptionId, [string]$ResourceGroupName, [guid]$ExpectedInfrastructureOwnershipId = [guid]::Empty,
    [string]$ExpectedFunctionOwnershipId)
  $target = @{} + $PSBoundParameters
  $target.Remove('ExpectedInfrastructureOwnershipId')
  $target.Remove('ExpectedFunctionOwnershipId')
  $context = Resolve-MaesterInfrastructureContext @target
  $session = Open-MaesterInfrastructureReceipt $context
  try {
    if (Test-Path -LiteralPath "$($session.path).terminal") { throw 'The generation is already completed down.' }
    if ($session.generation -and $ExpectedInfrastructureOwnershipId -eq [guid]::Empty) { throw 'External setup requires generation-aware setup journal binding.' }
    if (-not $session.generation -and $ExpectedInfrastructureOwnershipId -ne [guid]::Empty) { throw 'The approved setup generation is no longer selected.' }
    $receipt = Read-MaesterInfrastructureReceipt $session
    if ($PSBoundParameters.ContainsKey('ExpectedFunctionOwnershipId') -and
        ($SolutionName -cne 'function-app' -or $session.generation -or -not $receipt -or $receipt.externalSetupStarted -or
         $receipt.ownershipId -cne $ExpectedFunctionOwnershipId -or $ExpectedFunctionOwnershipId -ceq [guid]::Empty.ToString())) {
      throw 'Function setup requires the reviewed unused first-generation marker.'
    }
    if (-not $receipt) {
      Write-Warning 'External setup is untracked by an infrastructure receipt. Automatic down remains blocked.'
      return [pscustomobject]@{ Tracked = $false; ExternalSetupStarted = $false }
    }
    if ($receipt.state -ne 'Ready') { throw 'Complete infrastructure ownership before starting external setup.' }
    if ($receipt.sourceHash -cne (Get-MaesterInfrastructureSourceHash $context.root)) { throw 'Infrastructure sources differ from the recorded deployment.' }
    if ($session.generation) {
      if ($receipt.ownershipId -cne $ExpectedInfrastructureOwnershipId.ToString()) { throw 'The approved setup generation is no longer selected.' }
      $group = Invoke-MaesterInfrastructureArm $context GET "$($context.binding.resourceGroupId)?api-version=2021-04-01"
      Assert-MaesterInfrastructureGroup $group $receipt $context
    }
    if (-not $receipt.externalSetupStarted) {
      $receipt.externalSetupStarted = $true
      Write-MaesterInfrastructureReceipt $session $receipt
    }
    return [pscustomobject]@{ Tracked = $true; ExternalSetupStarted = $true; InfrastructureOwnershipId = if ($session.generation) { $receipt.ownershipId } }
  } finally { $session.lock.Dispose() }
}

function Complete-MaesterInfrastructureDown {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$ProjectRoot, [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName, [string]$TenantId, [string]$SubscriptionId, [string]$ResourceGroupName,
    [Collections.IDictionary]$JournalBinding, [guid]$ExpectedOwnershipId = [guid]::Empty, [switch]$VerifyOnly
  )
  $target = @{} + $PSBoundParameters
  $target.Remove('JournalBinding')
  $target.Remove('ExpectedOwnershipId')
  $target.Remove('VerifyOnly')
  $context = Resolve-MaesterInfrastructureContext @target
  $session = Open-MaesterInfrastructureReceipt $context
  try {
    $journalLock = Open-MaesterGenerationJournalLock $session
    try {
      $snapshot = Read-MaesterInfrastructureReceipt $session -IncludeSnapshot
      if (-not $snapshot) { throw 'Completed-down evidence requires the original infrastructure receipt.' }
      $receipt = $snapshot.Receipt
      if ($ExpectedOwnershipId -ne [guid]::Empty -and $receipt.ownershipId -cne $ExpectedOwnershipId.ToString()) {
        throw 'The infrastructure generation changed before postdown completion.'
      }
      if (-not $receipt -or $receipt.state -cne 'Ready' -or $receipt.lockStates.Values -ccontains 'PendingRemoval' -or
          $receipt.sourceHash -cne (Get-MaesterInfrastructureSourceHash $context.root)) { throw 'Completed-down evidence requires a ready, unchanged and reconciled infrastructure receipt.' }
      Get-AzCliSubscriptionContext -SubscriptionId $context.binding.subscriptionId -TenantId $context.binding.tenantId | Out-Null
      $group = Invoke-MaesterInfrastructureArm $context GET "$($context.binding.resourceGroupId)?api-version=2021-04-01"
      if (-not (Test-MaesterInfrastructureGroupAbsent $group $context.binding.resourceGroupId)) { throw 'The completed-down resource group must be authoritatively absent.' }
      $path = "$($session.path).terminal"
      if (Test-Path -LiteralPath $path) {
        $predecessor = Get-MaesterGenerationPredecessor $session
        Assert-MaesterTerminalArmAbsence $context $predecessor.ArmTargets
        return [pscustomobject]@{ Status = 'AlreadyCompleted' }
      }
      if ($VerifyOnly) { throw 'The verified terminal checkpoint is missing.' }
      $journalPath = Get-MaesterGenerationJournalPath $session
      $proof = [ordered]@{ receiptSha256 = $snapshot.Sha256; journalSha256 = $null }
      if ($receipt.externalSetupStarted) {
        if (-not $session.generation -or -not $JournalBinding -or $JournalBinding['infrastructureOwnershipId'] -cne $receipt.ownershipId) {
          return [pscustomobject]@{ Status = 'ExternalEvidenceRequired' }
        }
        $journal = Read-MaesterTerminalSetupJournal $session $receipt $JournalBinding
        if ($journal.Records.Count) {
          try { $targets = Get-MaesterTerminalArmTargets $receipt $journal }
          catch { return [pscustomobject]@{ Status = 'ExternalEvidenceRequired'; Reason = 'UnsupportedTerminalJournal' } }
          try { Assert-MaesterTerminalArmAbsence $context $targets }
          catch { return [pscustomobject]@{ Status = 'ExternalEvidenceRequired'; Reason = 'ScopedArmAbsenceUnverified' } }
          $proof.externalProof = 'ScopedArmAbsenceV1'
        }
        $proof.journalSha256 = $journal.Sha256
      } elseif (Test-Path -LiteralPath $journalPath) { throw 'An unexpected setup journal prevents terminal infrastructure evidence.' }
      Write-MaesterInfrastructureJson $path $proof
      return [pscustomobject]@{ Status = 'Completed' }
    } finally { $journalLock.Dispose() }
  } finally { $session.lock.Dispose() }
}

function Resolve-MaesterInfrastructureBinding {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$ProjectRoot, [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName, [string]$TenantId, [string]$SubscriptionId, [string]$ResourceGroupName,
    [switch]$AutomationFirstInstall)
  $target = @{} + $PSBoundParameters
  $target.Remove('AutomationFirstInstall')
  if ($AutomationFirstInstall -and $SolutionName -cne 'automation-account') { throw 'Automation first install requires its own solution.' }
  $context = Resolve-MaesterInfrastructureContext @target
  $session = Open-MaesterInfrastructureReceipt $context
  try {
    if ($AutomationFirstInstall) {
      $snapshot = Read-MaesterInfrastructureReceipt $session -IncludeSnapshot
      if (!$snapshot) { throw 'A complete infrastructure ownership receipt is required.' }
      $receipt = $snapshot.Receipt
      if ($session.generation -or $receipt.externalSetupStarted -or $receipt.lockIds.Count -eq 0 -or
          @($receipt.lockStates.Values | Where-Object { $_ -cne 'Present' }).Count -or
          $receipt.sourceHash -cne (Get-MaesterInfrastructureSourceHash $context.root)) {
        throw 'Automation requires an unused first-generation receipt with intact locks and sources.'
      }
    } else { $receipt = Read-MaesterInfrastructureReceipt $session }
    if (-not $receipt -or $receipt.state -ne 'Ready') { throw 'A complete infrastructure ownership receipt is required.' }
    $terminalDown = Test-Path -LiteralPath "$($session.path).terminal"
    if ($terminalDown) {
      $journalLock = Open-MaesterGenerationJournalLock $session
      try { $null = Get-MaesterGenerationPredecessor $session } finally { $journalLock.Dispose() }
    }
    $result = [pscustomobject]@{
      EnvironmentName = $receipt.binding.environmentName; SolutionName = $receipt.binding.solutionName;
      TenantId = $receipt.binding.tenantId; SubscriptionId = $receipt.binding.subscriptionId;
      ResourceGroupId = $receipt.binding.resourceGroupId; ResourceGroupName = $context.resourceGroupName; TerminalDown = $terminalDown; OwnershipId = $receipt.ownershipId;
      InfrastructureOwnershipId = if ($session.generation) { $receipt.ownershipId }; OwnedResourceIds = @($receipt.resourceIds); OwnedLockIds = @($receipt.lockIds); State = $receipt.state; ExternalSetupStarted = $receipt.externalSetupStarted
    }
    if ($AutomationFirstInstall) { $result | Add-Member -NotePropertyName AutomationReceiptSha256 -NotePropertyValue $snapshot.Sha256 }
    return $result
  } finally { $session.lock.Dispose() }
}

Export-ModuleMember -Function Complete-MaesterInfrastructureDown, Invoke-MaesterInfrastructureGenerationSwitch, Get-MaesterRecoveryReview, Resolve-MaesterInfrastructureContext, Register-MaesterExternalSetupStarted, Resolve-MaesterInfrastructureBinding, Initialize-MaesterInfrastructureOwnership, Complete-MaesterInfrastructureOwnership, Test-MaesterInfrastructureOwnership, Unlock-MaesterInfrastructureLocks
