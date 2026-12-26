Set-StrictMode -Version Latest

# This is a local, fail-closed ownership ledger, not a remote transaction engine.
# Hold one session for the ENTIRE setup/down sequence, including provider calls.
# Always dispose it in finally. A successful Complete checkpoints a provider
# response, not verified remote state. Cleanup must independently GET exact IDs,
# validate their complete expected tuple, and verify absence before marking deleted.
# An unsigned local file is not evidence against an attacker who can rewrite it.

class MaesterOwnershipJournalSession : System.IDisposable {
  hidden [System.IO.FileStream] $Lock
  hidden [string] $Root
  hidden [string] $JournalPath
  hidden [string] $BindingJson
  hidden [hashtable] $AutomationReceipt
  hidden [string] $AutomationStartedHash

  MaesterOwnershipJournalSession([System.IO.FileStream] $lock, [string] $root, [string] $path, [string] $bindingJson) {
    $this.Lock = $lock
    $this.Root = $root
    $this.JournalPath = $path
    $this.BindingJson = $bindingJson
  }

  [void] Dispose() {
    try { if ($null -ne $this.Lock) { $this.Lock.Dispose(); $this.Lock = $null } }
    finally {
      if ($null -ne $this.AutomationReceipt) {
        $this.AutomationReceipt.lock.Dispose()
        $this.AutomationReceipt = $null
      }
    }
  }
}

$script:JournalMaximumBytes = 2MB
$script:JournalMaximumRecords = 512
$script:JournalBindingFields = @('environmentName', 'tenantId', 'subscriptionId', 'solutionName', 'resourceGroupId', 'setupClientId')
$script:AutomationFields = @('automationFirstGenerationId', 'automationReceiptSha256', 'automationGrantPlanHash')
$script:JournalOptionalBindingFields = @('functionFirstGenerationId', 'infrastructureOwnershipId', 'runtimeResourceId', 'runtimePrincipalId', 'adoOrganizationUrl', 'adoProjectId', 'organizationName', 'organizationId', 'projectName', 'projectId')
$script:JournalKindContracts = @{
  GraphAppRoleAssignment = @{ expected = @('principalId', 'resourceId', 'appRoleId'); ids = @('assignmentId'); ownership = 'Created'; values = @() }
  DirectoryRoleAssignment = @{ expected = @('principalId', 'roleDefinitionId', 'directoryScopeId'); ids = @('assignmentId'); ownership = 'Created'; values = @() }
  AzureRoleAssignment = @{ expected = @('principalId', 'roleDefinitionId', 'scope'); ids = @('roleAssignmentId'); ownership = 'Created'; values = @() }
  ExchangeServicePrincipal = @{ expected = @('appId', 'servicePrincipalId'); ids = @('exchangeServicePrincipalId'); ownership = 'Created'; values = @() }
  ExchangeRoleAssignment = @{ expected = @('servicePrincipalId', 'roleName'); ids = @('exchangeRoleAssignmentId'); ownership = 'Created'; values = @() }
  EntraApplication = @{ expected = @('purpose', 'displayName'); ids = @('applicationObjectId', 'appId'); ownership = 'Created'; values = @('redirectUris', 'identifierUris', 'groupMembershipClaims', 'enableIdTokenIssuance', 'enableAccessTokenIssuance', 'signInAudience') }
  EntraServicePrincipal = @{ expected = @('appId'); ids = @('servicePrincipalId'); ownership = 'Created'; values = @() }
  FederatedIdentityCredential = @{ expected = @('applicationObjectId', 'issuer', 'subject', 'audiences'); ids = @('federatedCredentialId'); ownership = 'Created'; values = @() }
  OAuth2PermissionGrant = @{ expected = @('clientId', 'resourceId', 'consentType'); ids = @('grantId'); ownership = @('Created', 'Mutation'); values = @('scopes') }
  ApplicationConfiguration = @{ expected = @('applicationObjectId', 'appId'); ids = @('applicationObjectId'); ownership = 'Mutation'; values = @('redirectUris', 'identifierUris', 'groupMembershipClaims', 'enableIdTokenIssuance', 'enableAccessTokenIssuance') }
  WebAppAuthConfiguration = @{ expected = @('webAppResourceId', 'appId'); ids = @('webAppResourceId'); ownership = 'Mutation'; values = @('enabled', 'issuer', 'allowedAudiences', 'allowedGroups', 'excludedPaths', 'requireAuthentication', 'requireHttps', 'unauthenticatedClientAction', 'defaultProvider', 'tokenStoreEnabled', 'clientId') }
  AdoRepository = @{ expected = @('organizationId', 'projectId'); ids = @('repositoryId'); ownership = 'Created'; values = @() }
  AdoServiceConnection = @{ expected = @('organizationId', 'projectId'); ids = @('serviceConnectionId'); ownership = 'Created'; values = @() }
  AdoServiceConnectionBinding = @{ expected = @('organizationId', 'projectId', 'serviceConnectionId', 'applicationObjectId', 'appId'); ids = @('serviceConnectionId'); ownership = 'Mutation'; values = @('appId', 'scope', 'isDraft', 'isReady', 'issuer', 'subject', 'isShared', 'projectReferences') }
  AdoPipeline = @{ expected = @('organizationId', 'projectId', 'repositoryId', 'yamlPath', 'branch'); ids = @('pipelineId'); ownership = 'Created'; values = @() }
  AdoPipelineAuthorization = @{ expected = @('organizationId', 'projectId', 'resourceType', 'resourceId'); ids = @('resourceId'); ownership = 'Mutation'; values = @('allPipelinesAuthorized', 'pipelineIds', 'pipelinePermissions') }
  AdoRepositoryPublication = @{ expected = @('organizationId', 'projectId', 'repositoryId', 'branch'); ids = @('repositoryId'); ownership = 'Mutation'; values = @('commitId', 'files') }
  ResourceLock = @{ expected = @('scope', 'level'); ids = @('lockId'); ownership = 'Created'; values = @() }
}
$script:JournalOptionalExpectedFields = @{
  GraphAppRoleAssignment = @('roleValue')
  DirectoryRoleAssignment = @()
  AzureRoleAssignment = @('principalType', 'roleAssignmentId')
  ExchangeServicePrincipal = @('displayName')
  ExchangeRoleAssignment = @('appId')
  EntraApplication = @('webAppResourceId', 'creatorPrincipalId')
  EntraServicePrincipal = @('applicationObjectId', 'appOwnerOrganizationId', 'purpose', 'creatorPrincipalId')
  FederatedIdentityCredential = @('appId', 'servicePrincipalId')
  OAuth2PermissionGrant = @('principalId', 'appId', 'applicationObjectId', 'servicePrincipalId')
  ApplicationConfiguration = @('webAppResourceId')
  WebAppAuthConfiguration = @('applicationObjectId')
  AdoRepository = @('repositoryName')
  AdoServiceConnection = @('serviceConnectionName', 'servicePrincipalId', 'subscriptionId', 'scope', 'isShared')
  AdoServiceConnectionBinding = @('servicePrincipalId')
  AdoPipeline = @('branch', 'yamlPath', 'pipelineName', 'serviceConnectionId')
  AdoPipelineAuthorization = @('pipelineId')
  AdoRepositoryPublication = @('paths')
  ResourceLock = @('lockName')
}

function ConvertTo-MaesterJournalCanonicalJson {
  param([Parameter(Mandatory)]$Value)
  function Convert-CanonicalValue($item) {
    if ($item -is [System.Collections.IDictionary]) {
      $ordered = [ordered]@{}
      $keys = [string[]]@($item.Keys)
      [Array]::Sort($keys, [StringComparer]::Ordinal)
      foreach ($key in $keys) { $ordered[$key] = Convert-CanonicalValue $item[$key] }
      return $ordered
    }
    if ($item -is [System.Collections.IList]) {
      $values = [Collections.Generic.List[object]]::new()
      foreach ($child in $item) { $values.Add((Convert-CanonicalValue $child)) }
      return ,$values.ToArray()
    }
    return $item
  }
  return (Convert-CanonicalValue $Value | ConvertTo-Json -Depth 16 -Compress -WarningAction Stop)
}

function Assert-MaesterJournalFields {
  param($Value, [string[]]$Allowed, [string[]]$Required = @(), [string]$Label = 'object')
  if ($Value -isnot [System.Collections.IDictionary]) { throw "Ownership journal $Label must be a field map." }
  foreach ($key in $Value.Keys) {
    if ($key -isnot [string] -or -not $Allowed.Contains($key)) { throw "Ownership journal $Label contains an unsupported field." }
  }
  foreach ($key in $Required) {
    if (-not $Value.Contains($key)) { throw "Ownership journal $Label is missing '$key'." }
  }
}

function Assert-MaesterJournalGuid {
  param($Value)
  if ($Value -isnot [string] -or $Value -cnotmatch '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z' -or $Value -eq [guid]::Empty.ToString()) {
    throw 'Ownership journal requires a nonempty lowercase GUID.'
  }
}

function Assert-MaesterJournalPipelineId {
  param($Value)
  if ($Value -isnot [string] -or $Value -cnotmatch '\A[1-9][0-9]{0,9}\z' -or [long]$Value -gt [int]::MaxValue) {
    throw 'Ownership journal requires a positive pipeline ID string.'
  }
}

function Copy-MaesterJournalInput {
  param([Parameter(Mandatory)]$Value)
  $copy = ConvertFrom-Json -InputObject (ConvertTo-MaesterJournalCanonicalJson $Value) -AsHashtable -DateKind String -Depth 16 -ErrorAction Stop
  function ConvertTo-NormalizedJournalIdentifiers($item) {
    if ($item -is [System.Collections.IDictionary]) {
      foreach ($key in @($item.Keys)) {
        $value = $item[$key]
        if ($value -is [string] -and $key -cmatch '(?:Id|^appId)$' -and $value -match '\A[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z') { $item[$key] = $value.ToLowerInvariant() }
        elseif ($value -is [string] -and $value -cmatch '^/subscriptions/([0-9a-fA-F-]{36})(/|$)') { $item[$key] = $value.Replace($Matches[1], $Matches[1].ToLowerInvariant()) }
        else { ConvertTo-NormalizedJournalIdentifiers $value }
      }
    } elseif ($item -is [System.Collections.IList]) {
      foreach ($child in $item) { ConvertTo-NormalizedJournalIdentifiers $child }
    }
  }
  ConvertTo-NormalizedJournalIdentifiers $copy
  return $copy
}

function Assert-MaesterJournalArmId {
  param($Value, [string]$SubscriptionId, [switch]$ResourceGroupOnly)
  if ($Value -isnot [string] -or $Value.Length -gt 2048 -or $Value -match '[%?#\\\s]' -or $Value -match '(^|/)\.{1,2}(/|$)' -or $Value.Contains('//')) {
    throw 'Ownership journal contains an unsafe ARM target.'
  }
  $pattern = '^/subscriptions/(?<subscription>[0-9a-f-]{36})/resourceGroups/(?<group>[A-Za-z0-9_().-]{1,90})$'
  if (-not $ResourceGroupOnly) { $pattern = '^/subscriptions/(?<subscription>[0-9a-f-]{36})(?:/(?:resourceGroups/[A-Za-z0-9_().-]{1,90}|providers/[A-Za-z0-9.-]+)(?:/[A-Za-z0-9_().-]+)*)?$|^/providers/Microsoft.Management/managementGroups/[A-Za-z0-9_().-]+(?:/providers/Microsoft.Authorization/(?:roleAssignments|roleDefinitions)/[0-9a-f-]{36})?$|^/providers/Microsoft.Authorization/roleDefinitions/[0-9a-f-]{36}$' }
  if ($Value -cnotmatch $pattern) { throw 'Ownership journal contains an invalid ARM target.' }
  if ($Matches.ContainsKey('subscription')) {
    Assert-MaesterJournalGuid $Matches.subscription
    if ($SubscriptionId -and $Matches.subscription -cne $SubscriptionId) { throw 'Ownership journal ARM target has a different subscription binding.' }
  }
}

function Assert-MaesterJournalBinding {
  param($Binding)
  if (@($script:AutomationFields | Where-Object { $Binding.Contains($_) }).Count) {
    $fields = $script:JournalBindingFields + $script:AutomationFields + @('runtimeResourceId','runtimePrincipalId')
    Assert-MaesterJournalFields $Binding $fields $fields 'Automation binding'
    Assert-MaesterJournalGuid $Binding.automationFirstGenerationId
    foreach ($key in 'automationReceiptSha256','automationGrantPlanHash') {
      if ($Binding[$key] -isnot [string] -or $Binding[$key] -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Automation binding requires exact reviewed hashes.' }
    }
    $prefix = "$($Binding.resourceGroupId)/providers/Microsoft.Automation/automationAccounts/"
    if ($Binding.solutionName -cne 'automation-account' -or $Binding.runtimeResourceId -isnot [string] -or
        !$Binding.runtimeResourceId.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or
        $Binding.runtimeResourceId.Substring($prefix.Length) -cnotmatch '\A[A-Za-z0-9_-]+\z' -or
        $Binding.runtimePrincipalId -ieq $Binding.setupClientId) { throw 'Invalid first-generation Automation target.' }
  } else {
    Assert-MaesterJournalFields $Binding @($script:JournalBindingFields + $script:JournalOptionalBindingFields) $script:JournalBindingFields 'binding'
  }
  foreach ($field in @('tenantId', 'subscriptionId', 'setupClientId')) { Assert-MaesterJournalGuid $Binding[$field] }
  foreach ($field in @('environmentName', 'solutionName')) {
    if ($Binding[$field] -isnot [string] -or $Binding[$field] -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z') { throw "Ownership journal has an unsafe $field." }
  }
  Assert-MaesterJournalArmId $Binding.resourceGroupId $Binding.subscriptionId -ResourceGroupOnly
  foreach ($field in $script:JournalOptionalBindingFields) {
    if ($field -ceq 'functionFirstGenerationId' -and $Binding.Contains($field)) {
      Assert-MaesterJournalGuid $Binding[$field]
      if ($Binding.solutionName -cne 'function-app' -or $Binding.Contains('infrastructureOwnershipId') -or
          -not $Binding.Contains('runtimePrincipalId') -or -not $Binding.Contains('runtimeResourceId') -or
          -not $Binding.runtimeResourceId.StartsWith("$($Binding.resourceGroupId)/providers/Microsoft.Web/sites/", [StringComparison]::OrdinalIgnoreCase)) {
        throw 'First-generation Function marker requires a dedicated Function binding without a generation switch.'
      }
      continue
    }
    if ($Binding.Contains($field)) { Assert-MaesterJournalMetadataValue $field $Binding[$field] $Binding 'binding' '' }
  }
}

function Assert-MaesterJournalSafePath {
  param([Parameter(Mandatory)][string]$Path)
  $fullPath = [IO.Path]::GetFullPath($Path)
  $current = $fullPath
  while ($current) {
    # GetAttributes also detects dangling symlinks on supported .NET platforms.
    try { $attributes = [IO.File]::GetAttributes($current) }
    catch [IO.FileNotFoundException] { $attributes = $null }
    catch [IO.DirectoryNotFoundException] { $attributes = $null }
    if ($null -ne $attributes -and ($attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Ownership journal paths must not contain reparse points or symbolic links.' }
    $parent = [IO.Path]::GetDirectoryName($current)
    if ($parent -eq $current) { break }
    $current = $parent
  }
}

function Assert-MaesterJournalSession {
  param($Session)
  if ($Session -isnot [MaesterOwnershipJournalSession] -or $null -eq $Session.Lock -or -not $Session.Lock.CanRead) { throw 'An open ownership journal session is required; keep its lifecycle lock until provider work finishes.' }
  $binding = ConvertFrom-Json -InputObject $Session.BindingJson -AsHashtable -DateKind String -Depth 16 -ErrorAction Stop
  Assert-MaesterJournalBinding $binding
  $expected = Join-Path $Session.Root ".azure/$($binding.environmentName)/maester-setup-ownership.json"
  if ($binding.Contains('infrastructureOwnershipId')) { $expected += ".$(([guid]$binding.infrastructureOwnershipId).ToString('N'))" }
  if ($expected -cne $Session.JournalPath) { throw 'Ownership journal session path binding changed.' }
  Assert-MaesterJournalSafePath $Session.JournalPath
  Assert-MaesterJournalSafePath "$($Session.JournalPath).lock"
  return $binding
}

function Assert-MaesterJournalJsonKeys {
  param([System.Text.Json.JsonElement]$Element)
  if ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($property in $Element.EnumerateObject()) {
      if (-not $names.Add($property.Name)) { throw 'Ownership journal JSON contains duplicate field names.' }
      Assert-MaesterJournalJsonKeys $property.Value
    }
  } elseif ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) {
    foreach ($child in $Element.EnumerateArray()) { Assert-MaesterJournalJsonKeys $child }
  }
}

function Read-MaesterJournalFile {
  param([MaesterOwnershipJournalSession]$Session, [switch]$IncludeSnapshotDigest)
  $binding = Assert-MaesterJournalSession $Session
  if ($IncludeSnapshotDigest) {
    $stream = [IO.File]::OpenRead($Session.JournalPath)
    try {
      $length = $stream.Length
      if ($length -le 0 -or $length -gt $script:JournalMaximumBytes) { throw 'Ownership journal exceeds the supported size or is empty.' }
      $snapshot = [byte[]]::new($length)
      $stream.ReadExactly($snapshot)
      if ($stream.ReadByte() -ne -1) { throw 'Ownership journal changed during snapshot capture.' }
    } finally { $stream.Dispose() }
    $json = [Text.UTF8Encoding]::new($false, $true).GetString($snapshot)
    if ($json.StartsWith([string][char]0xFEFF, [StringComparison]::Ordinal)) { $json = $json.Substring(1) }
    return [pscustomobject]@{
      Journal = ConvertFrom-MaesterJournalSnapshot $json $binding
      SnapshotSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($snapshot)).ToLowerInvariant()
    }
  }
  $info = [IO.FileInfo]::new($Session.JournalPath)
  if (-not $info.Exists) { throw 'Ownership journal is missing. Configuration IDs are not ownership evidence.' }
  if ($info.Length -le 0 -or $info.Length -gt $script:JournalMaximumBytes) { throw 'Ownership journal exceeds the supported size or is empty.' }
  $json = [IO.File]::ReadAllText($Session.JournalPath, [Text.UTF8Encoding]::new($false, $true))
  ConvertFrom-MaesterJournalSnapshot $json $binding
}

function Get-MaesterJournalRecoveryReview {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][byte[]]$Snapshot,
    [Parameter(Mandatory)][Collections.IDictionary]$Binding
  )
  $result = [ordered]@{ Status = 'Blocked'; Reason = 'MissingJournal'; SnapshotSha256 = $null }
  if ($null -eq $Snapshot) { return [pscustomobject]$result }
  if ($Snapshot.Length -gt $script:JournalMaximumBytes) { throw 'Ownership journal exceeds the supported size.' }
  $bytes = $Snapshot.Clone()
  $result.SnapshotSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
  try {
    $json = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    $journal = ConvertFrom-MaesterJournalSnapshot $json $Binding
  } catch {
    $result.Reason = 'InvalidOrMismatchedJournal'
    return [pscustomobject]$result
  }
  $states = @($journal.records | ForEach-Object { $_.state })
  $result.Reason = if ($states -contains 'conflict') {
    'JournalConflict'
  } elseif ($states -contains 'pending' -or $states -contains 'deleting') {
    'UncertainOperation'
  } elseif ($states -contains 'applied') {
    'ActiveOperation'
  } else {
    'RequiresExternalVerification'
  }
  return [pscustomobject]$result
}

function ConvertFrom-MaesterJournalSnapshot {
  param([string]$json, $binding)
  if ([Text.Encoding]::UTF8.GetByteCount($json) -gt $script:JournalMaximumBytes) { throw 'Ownership journal exceeds the supported size.' }
  $options = [System.Text.Json.JsonDocumentOptions]::new()
  $options.MaxDepth = 16
  $document = [System.Text.Json.JsonDocument]::Parse($json, $options)
  try {
    if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw 'Ownership journal must be a JSON object.' }
    Assert-MaesterJournalJsonKeys $document.RootElement
  } finally { $document.Dispose() }
  $journal = ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate -DateKind String -Depth 16 -ErrorAction Stop
  Assert-MaesterJournalDocument $journal $binding
  return $journal
}

function Write-MaesterJournalFile {
  param([MaesterOwnershipJournalSession]$Session, $Journal)
  $binding = Assert-MaesterJournalSession $Session
  Assert-MaesterJournalDocument $Journal $binding
  $bytes = [Text.UTF8Encoding]::new($false, $true).GetBytes((ConvertTo-MaesterJournalCanonicalJson $Journal))
  if ($bytes.Length -gt $script:JournalMaximumBytes) { throw 'Ownership journal exceeds the supported size.' }
  $temporaryPath = "$($Session.JournalPath).$([guid]::NewGuid().ToString('N')).tmp"
  $stream = $null
  try {
    $stream = [IO.FileStream]::new($temporaryPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush($true)
    $stream.Dispose(); $stream = $null
    Assert-MaesterJournalSession $Session | Out-Null
    if ($Session.AutomationReceipt -and !$Session.AutomationStartedHash) {
      [IO.File]::Move($temporaryPath, $Session.JournalPath, $false)
    } else {
      Move-MaesterJournalCheckpoint $temporaryPath $Session.JournalPath
    }
  } finally {
    if ($null -ne $stream) { $stream.Dispose() }
    if ([IO.File]::Exists($temporaryPath)) { [IO.File]::Delete($temporaryPath) }
  }
}

function Move-MaesterJournalCheckpoint {
  param([string]$Source, [string]$Destination)
  # Same-directory rename is atomic; do not truncate or delete the previous file.
  [IO.File]::Move($Source, $Destination, $true)
}

function Assert-MaesterJournalMetadataValue {
  param([string]$Name, $Value, $Binding, [string]$Section, [string]$Kind)
  if ($Name -cin @('projectReferences', 'pipelinePermissions')) {
    Assert-MaesterJournalAdoInventory $Name $Value
    return
  }
  # A missing provider property is different from an empty list/false value.
  # Only the allowlisted mutation value maps may represent such absence.
  if ($Section -cin @('before', 'after') -and ($null -eq $Value -or $Value -ceq '')) { return }
  $guidFields = @('tenantId', 'subscriptionId', 'setupClientId', 'runtimePrincipalId', 'principalId', 'creatorPrincipalId', 'appRoleId', 'appId', 'applicationObjectId', 'servicePrincipalId', 'appOwnerOrganizationId', 'clientId', 'organizationId', 'projectId', 'adoProjectId', 'repositoryId', 'serviceConnectionId', 'exchangeServicePrincipalId', 'coveredByOperationId')
  $armFields = @('resourceGroupId', 'runtimeResourceId', 'webAppResourceId', 'roleAssignmentId', 'lockId')
  $subscription = if ($Kind -ceq 'AzureRoleAssignment' -and $Name -cin @('scope', 'roleDefinitionId', 'roleAssignmentId')) { '' } else { $Binding.subscriptionId }
  if ($Name -cin $guidFields) { Assert-MaesterJournalGuid $Value; return }
  if ($Name -cin $armFields) { Assert-MaesterJournalArmId $Value $subscription; return }
  if ($Name -cin @('resourceId', 'roleDefinitionId')) {
    if ($Name -ceq 'resourceId' -and $Kind -ceq 'AdoPipelineAuthorization' -and $Value -is [string] -and $Value -cmatch '\A([0-9a-f-]{36})\.([0-9a-f-]{36})\z') {
      Assert-MaesterJournalGuid $Matches[1]
      Assert-MaesterJournalGuid $Matches[2]
      return
    }
    if ($Name -ceq 'resourceId' -or $Kind -ceq 'DirectoryRoleAssignment') { Assert-MaesterJournalGuid $Value; return }
    if ($Value -is [string] -and $Value.StartsWith('/')) { Assert-MaesterJournalArmId $Value $subscription } else { Assert-MaesterJournalGuid $Value }
    return
  }
  if ($Name -ceq 'scope') { Assert-MaesterJournalArmId $Value $subscription; return }
  if ($Name -ceq 'directoryScopeId') {
    if ($Value -cne '/' -and $Value -cnotmatch '^/administrativeUnits/[0-9a-f-]{36}$') { throw 'Ownership journal has an unsafe directory scope.' }
    if ($Value -cne '/') { Assert-MaesterJournalGuid ($Value.Split('/')[-1]) }
    return
  }
  if ($Name -cin @('assignmentId', 'grantId', 'federatedCredentialId')) {
    # Conservative accepted representation, not a claim that Graph documents a
    # universal ID charset. Provider handlers must still EscapeDataString IDs.
    if ($Value -isnot [string] -or $Value -cnotmatch '\A[A-Za-z0-9_~.-]{1,512}\z' -or $Value -cin @('.', '..')) { throw 'Ownership journal has an unsafe opaque provider ID.' }
    return
  }
  if ($Name -ceq 'exchangeRoleAssignmentId') {
    if ($Value -isnot [string] -or $Value -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9 _.@:/\\-]{0,511}\z') { throw 'Ownership journal has an unsafe Exchange assignment identity.' }
    return
  }
  if ($Name -cin @('pipelineId', 'pipelineRevision')) {
    Assert-MaesterJournalPipelineId $Value
    return
  }
  if ($Name -ceq 'revision') {
    if ($Value -isnot [long] -and $Value -isnot [int]) { throw 'Ownership journal requires an integer pipeline revision.' }
    if ($Value -lt 1 -or $Value -gt [int]::MaxValue) { throw 'Ownership journal has an invalid pipeline revision.' }
    return
  }
  if ($Name -cin @('enabled', 'requireAuthentication', 'requireHttps', 'tokenStoreEnabled', 'allPipelinesAuthorized', 'enableIdTokenIssuance', 'enableAccessTokenIssuance', 'isShared', 'isDraft', 'isReady')) {
    if ($Value -isnot [bool]) { throw 'Ownership journal requires a Boolean configuration value.' }
    return
  }
  if ($Name -cin @('issuer', 'adoOrganizationUrl')) {
    $uri = $null
    if ($Value -isnot [string] -or $Value.Length -gt 2048 -or -not [uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -cne 'https' -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) { throw 'Ownership journal accepts only safe HTTPS metadata URLs without credentials, query or fragment.' }
    if ($Name -ceq 'adoOrganizationUrl' -and $Value -cnotmatch '\Ahttps://dev\.azure\.com/[A-Za-z0-9][A-Za-z0-9-]{0,63}/?\z') { throw 'Ownership journal has an invalid ADO organization URL.' }
    return
  }
  if ($Name -cin @('audiences', 'redirectUris', 'identifierUris', 'allowedAudiences', 'allowedGroups', 'excludedPaths', 'scopes', 'pipelineIds', 'paths', 'files')) {
    if ($Value -isnot [System.Collections.IList] -or $Value.Count -gt 256) { throw 'Ownership journal requires a bounded metadata array.' }
    foreach ($item in $Value) {
      if ($Name -ceq 'allowedGroups') { Assert-MaesterJournalGuid $item; continue }
      if ($Name -ceq 'pipelineIds') { Assert-MaesterJournalMetadataValue 'pipelineId' $item $Binding $Section $Kind; continue }
      if ($Name -ceq 'files' -and $item -is [System.Collections.IDictionary]) {
        Assert-MaesterJournalFields $item @('path', 'blobId') @('path', 'blobId') 'file identity'
        Assert-MaesterJournalMetadataValue 'path' $item.path $Binding $Section $Kind
        if ($null -ne $item.blobId) { Assert-MaesterJournalMetadataValue 'commitId' $item.blobId $Binding $Section $Kind }
        continue
      }
      $field = switch ($Name) {
        'scopes' { 'permissionName' }
        'paths' { 'path' }
        'files' { 'path' }
        'redirectUris' { 'issuer' }
        default { 'text' }
      }
      Assert-MaesterJournalMetadataValue $field $item $Binding $Section $Kind
    }
    return
  }
  if ($Name -ceq 'commitId') {
    if ($Value -isnot [string] -or $Value -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Ownership journal requires an exact Git object ID.' }
    return
  }
  if ($Value -isnot [string] -or $Value.Length -lt 1 -or $Value.Length -gt 2048 -or $Value -match '[\x00-\x1f\x7f]') { throw 'Ownership journal has an unsafe metadata string.' }
  if ($Name -cin @('path', 'yamlPath')) {
    # ADO's exact definition yamlFilename normally starts with one slash;
    # publication file paths remain relative to the repository root.
    if ($Value -match '(^|/)\.{1,2}(/|$)' -or $Value -match '[\\:?*<>|]' -or $Value.Contains('//') -or $Value -ceq '/' -or ($Name -ceq 'path' -and $Value.StartsWith('/'))) { throw 'Ownership journal has an unsafe repository path.' }
  }
  if ($Name -ceq 'permissionName' -and $Value -cnotmatch '^[A-Za-z][A-Za-z0-9_.-]{0,127}$') { throw 'Ownership journal has an invalid permission name.' }
  $enums = @{
    purpose = @('Runtime', 'EasyAuth')
    consentType = @('AllPrincipals', 'Principal')
    principalType = @('ServicePrincipal', 'User', 'Group')
    resourceType = @('repository', 'endpoint')
    level = @('CanNotDelete', 'ReadOnly')
    groupMembershipClaims = @('None', 'SecurityGroup', 'All', 'DirectoryRole', 'ApplicationGroup')
    signInAudience = @('AzureADMyOrg', 'AzureADMultipleOrgs', 'AzureADandPersonalMicrosoftAccount', 'PersonalMicrosoftAccount')
    unauthenticatedClientAction = @('RedirectToLoginPage', 'Return401', 'Return403', 'AllowAnonymous')
    defaultProvider = @('azureactivedirectory')
  }
  if ($enums.ContainsKey($Name) -and $Value -cnotin $enums[$Name]) { throw 'Ownership journal has an unsupported metadata enum value.' }
}

function Assert-MaesterJournalMetadata {
  param($Value, [string[]]$Allowed, [string[]]$Required, $Binding, [string]$Section, [string]$Kind)
  Assert-MaesterJournalFields $Value $Allowed $Required $Section
  if ($Value.Count -gt 32) { throw 'Ownership journal metadata has too many fields.' }
  foreach ($key in $Value.Keys) {
    Assert-MaesterJournalMetadataValue $key $Value[$key] $Binding $Section $Kind
    if ($key -ceq 'tenantId' -and $Value[$key] -cne $Binding.tenantId) { throw 'Ownership journal tenant metadata does not match its binding.' }
    if ($key -ceq 'subscriptionId' -and $Value[$key] -cne $Binding.subscriptionId) { throw 'Ownership journal subscription metadata does not match its binding.' }
    if ($key -cin @('appId', 'clientId') -and $Value[$key] -ceq $Binding.setupClientId) { throw 'Ownership journal cannot own or mutate the protected setup client.' }
    foreach ($anchor in @('runtimeResourceId', 'runtimePrincipalId', 'organizationId', 'projectId')) {
      if ($key -ceq $anchor -and $Binding.Contains($anchor) -and $Value[$key] -cne $Binding[$anchor]) { throw "Ownership journal $anchor metadata differs from its immutable binding." }
    }
    if ($key -ceq 'projectId' -and $Binding.Contains('adoProjectId') -and $Value[$key] -cne $Binding.adoProjectId) { throw 'Ownership journal project metadata differs from its immutable binding.' }
  }
}

function Assert-MaesterJournalAdoInventory {
  param([string]$Name, $Inventory)
  if ($Inventory -isnot [System.Collections.IList] -or $Inventory.Count -gt 256) {
    throw 'Ownership journal requires a bounded Azure DevOps inventory array.'
  }
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($entry in $Inventory) {
    if ($Name -ceq 'projectReferences') {
      $digestFields = @('projectNameSha256', 'nameSha256', 'descriptionSha256')
      $fields = @('projectId') + $digestFields
      Assert-MaesterJournalFields $entry $fields $fields 'endpoint project reference'
      Assert-MaesterJournalGuid $entry.projectId
      $id = $entry.projectId
      foreach ($field in $digestFields) {
        if ($null -eq $entry[$field]) { continue }
        if ($entry[$field] -isnot [string] -or $entry[$field] -cnotmatch '\A[0-9a-f]{64}\z') {
          throw 'Ownership journal endpoint project reference text must be represented by a SHA256 digest or explicit null.'
        }
      }
    } else {
      $fields = @('pipelineId', 'authorized')
      Assert-MaesterJournalFields $entry $fields $fields 'pipeline permission'
      Assert-MaesterJournalPipelineId $entry.pipelineId
      if ($entry.authorized -isnot [bool]) { throw 'Ownership journal requires a Boolean pipeline permission.' }
      $id = $entry.pipelineId
    }
    if (-not $seen.Add($id)) { throw 'Ownership journal Azure DevOps inventory contains a duplicate identity.' }
  }
}

function Get-MaesterJournalAdoInventoryField {
  param([string]$Kind)
  switch -CaseSensitive ($Kind) {
    'AdoServiceConnectionBinding' { 'projectReferences' }
    'AdoPipelineAuthorization' { 'pipelinePermissions' }
  }
}

function Assert-MaesterJournalAdoInventoryReceipt {
  param($Record, $Binding)
  $field = Get-MaesterJournalAdoInventoryField $Record.kind
  if (-not $field) { return }
  if (-not ($Record.before.Contains($field) -or $Record.after.Contains($field))) {
    if ($Record.kind -ceq 'AdoServiceConnectionBinding' -and ($Record.before.Contains('isShared') -or $Record.after.Contains('isShared'))) {
      throw 'Ownership journal shared endpoint metadata requires complete project reference inventories.'
    }
    return
  }
  if (-not ($Binding.Contains('adoOrganizationUrl') -and $Binding.Contains('organizationId') -and ($Binding.Contains('adoProjectId') -or $Binding.Contains('projectId')))) {
    throw 'Ownership journal Azure DevOps inventories require an immutable organization URL, organization ID, and project ID binding.'
  }
  foreach ($snapshot in @($Record.before, $Record.after)) {
    if (-not $snapshot.Contains($field)) { throw 'Ownership journal requires paired Azure DevOps inventories.' }
    if ($field -ceq 'projectReferences') {
      $required = @('appId', 'scope', 'isDraft', 'isReady', 'issuer', 'subject', 'isShared', $field)
      Assert-MaesterJournalFields $snapshot $required $required 'endpoint binding snapshot'
      foreach ($flag in @('isDraft', 'isReady', 'isShared')) {
        if ($snapshot[$flag] -isnot [bool]) { throw 'Ownership journal endpoint binding snapshot requires Boolean status flags.' }
      }
      if ($Record.expected.projectId -cnotin @($snapshot.projectReferences | ForEach-Object { $_.projectId })) {
        throw 'Ownership journal endpoint binding snapshot must contain the exact target project reference.'
      }
    } else {
      if (-not $snapshot.Contains('allPipelinesAuthorized') -or $snapshot.allPipelinesAuthorized -isnot [bool]) {
        throw 'Ownership journal pipeline inventory requires a Boolean all-pipelines authorization.'
      }
      if ($snapshot.Contains('pipelineIds')) {
        $authorized = @($snapshot.pipelinePermissions | Where-Object authorized | ForEach-Object { $_.pipelineId })
        $legacy = $snapshot.pipelineIds
        if ($legacy -isnot [System.Collections.IList] -or $legacy.Count -ne $authorized.Count -or
            @($legacy | Select-Object -Unique).Count -ne $legacy.Count -or @($legacy | Where-Object { $_ -cnotin $authorized }).Count) {
          throw 'Ownership journal pipeline IDs disagree with the complete permission inventory.'
        }
      }
    }
  }
  if ($field -ceq 'projectReferences' -and $Record.after.appId -cne $Record.expected.appId) {
    throw 'Ownership journal endpoint after snapshot must match the exact expected application ID.'
  }
}

function ConvertTo-MaesterJournalAdoSnapshotJson {
  param($Snapshot, [string]$Field)
  $copy = Copy-MaesterJournalInput $Snapshot
  $identity = if ($Field -ceq 'projectReferences') { 'projectId' } else { 'pipelineId' }
  $copy[$Field] = @($copy[$Field] | Sort-Object -Property $identity -CaseSensitive)
  if ($copy.Contains('pipelineIds')) { $copy.pipelineIds = @($copy.pipelineIds | Sort-Object -CaseSensitive) }
  return (ConvertTo-MaesterJournalCanonicalJson $copy)
}

function Assert-MaesterJournalDocument {
  param($Journal, $Binding)
  Assert-MaesterJournalFields $Journal @('schemaVersion', 'binding', 'records') @('schemaVersion', 'binding', 'records') 'document'
  if ($Journal.schemaVersion -isnot [string] -or -not [string]::Equals($Journal.schemaVersion, '1.0', [StringComparison]::Ordinal)) { throw 'Unsupported ownership journal schema version.' }
  Assert-MaesterJournalBinding $Journal.binding
  $actualBinding = ConvertTo-MaesterJournalCanonicalJson $Journal.binding
  $expectedBinding = ConvertTo-MaesterJournalCanonicalJson $Binding
  if (-not [string]::Equals($actualBinding, $expectedBinding, [StringComparison]::Ordinal)) { throw 'Ownership journal binding does not match the selected deployment.' }
  if ($Journal.records -isnot [System.Collections.IList] -or $Journal.records.Count -gt $script:JournalMaximumRecords) { throw 'Ownership journal records must be a bounded array.' }
  $operations = @{}
  $activeKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($record in $Journal.records) {
    $fields = @('operationId', 'key', 'kind', 'planHash', 'ownership', 'state', 'expected', 'exactIds', 'before', 'after', 'coveredByOperationId', 'createdUtc', 'updatedUtc')
    Assert-MaesterJournalFields $record @($fields + 'supersedesOperationId' + 'deleteStatusCode') $fields 'record'
    Assert-MaesterJournalGuid $record.operationId
    if ($operations.ContainsKey($record.operationId)) { throw 'Ownership journal contains duplicate operation IDs.' }
    $operations[$record.operationId] = $record
    if ($record.key -isnot [string] -or $record.key -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.:/-]{0,255}\z' -or $record.key -match '(^|/)\.{1,2}(/|$)') { throw 'Ownership journal contains an unsafe operation key.' }
    if ($record.planHash -isnot [string] -or $record.planHash -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Ownership journal requires an exact lowercase SHA256 plan hash.' }
    if ($record.kind -isnot [string] -or $record.kind -cnotin @($script:JournalKindContracts.Keys)) { throw 'Ownership journal contains an unsupported operation kind.' }
    $contract = $script:JournalKindContracts[$record.kind]
    if ($record.ownership -isnot [string] -or -not @($contract.ownership).Contains($record.ownership) -or
        $record.state -isnot [string] -or -not @('pending', 'applied', 'deleting', 'deleted', 'conflict').Contains($record.state)) {
      throw 'Ownership journal contains an invalid ownership or state value.'
    }
    if ($record.state -cne 'deleted' -and -not $activeKeys.Add($record.key)) { throw 'Ownership journal contains duplicate active operation keys.' }
    $expectedAllowed = @($contract.expected + $script:JournalOptionalExpectedFields[$record.kind] + @('tenantId', 'runtimeResourceId', 'runtimePrincipalId'))
    Assert-MaesterJournalMetadata $record.expected $expectedAllowed $contract.expected $Binding 'expected' $record.kind
    $requiredIds = if ($record.state -cin @('applied', 'deleting', 'deleted')) { $contract.ids } else { @() }
    $allowedIds = @($contract.ids)
    if ($record.kind -ceq 'AdoPipeline') { $allowedIds += @('revision', 'pipelineRevision') }
    if ($record.kind -ceq 'AdoRepositoryPublication') { $allowedIds += 'commitId' }
    Assert-MaesterJournalMetadata $record.exactIds $allowedIds $requiredIds $Binding 'exactIds' $record.kind
    if ($record.Contains('deleteStatusCode')) {
      $deleteStatus = $record.deleteStatusCode
      if ($record.kind -cne 'AdoPipeline' -or $record.state -cnotin @('deleting', 'deleted', 'conflict') -or
          ($deleteStatus -isnot [int] -and $deleteStatus -isnot [long]) -or $deleteStatus -notin @(200, 204) -or
          -not $record.exactIds.Contains('pipelineId') -or
          -not ($record.exactIds.Contains('pipelineRevision') -or $record.exactIds.Contains('revision'))) {
        throw 'Ownership journal has an invalid Azure DevOps pipeline DELETE acknowledgement.'
      }
    }
    if ($record.state -ceq 'pending' -and $record.exactIds.Count) { throw 'Pending ownership journal operations cannot claim response IDs.' }
    foreach ($id in $record.exactIds.Keys) {
      if ($record.expected.Contains($id) -and $record.expected[$id] -cne $record.exactIds[$id]) { throw 'Ownership journal response identity differs from the expected identity.' }
    }
    if ($record.kind -ceq 'AdoPipeline' -and $record.exactIds.Contains('revision') -and $record.exactIds.Contains('pipelineRevision') -and [long]$record.exactIds.revision -ne [long]$record.exactIds.pipelineRevision) { throw 'Ownership journal pipeline revision metadata disagrees.' }
    if ($record.kind -ceq 'AdoPipelineAuthorization') {
      if ($record.expected.resourceType -ceq 'repository') {
        if (-not $record.expected.resourceId.StartsWith("$($record.expected.projectId).", [StringComparison]::Ordinal)) { throw 'Ownership journal repository authorization must identify its exact project and repository.' }
      } else { Assert-MaesterJournalGuid $record.expected.resourceId }
    }
    if ($record.kind -ceq 'OAuth2PermissionGrant' -and $record.expected.Contains('servicePrincipalId') -and $record.expected.servicePrincipalId -cne $record.expected.clientId) { throw 'Ownership journal OAuth client and service principal identities disagree.' }
    if ($record.kind -ceq 'AzureRoleAssignment') {
      foreach ($ids in @($record.expected, $record.exactIds)) {
        if ($ids.Contains('roleAssignmentId') -and $ids.roleAssignmentId -cnotmatch ('^' + [regex]::Escape($record.expected.scope) + '/providers/Microsoft\.Authorization/roleAssignments/[0-9a-f-]{36}$')) { throw 'Ownership journal role assignment is outside its explicit scope.' }
      }
      if ($record.expected.scope -cmatch '^/subscriptions/([0-9a-f-]{36})(?:/|$)') {
        $scopeSubscription = $Matches[1]
        if ($record.expected.roleDefinitionId -cmatch '^/subscriptions/([0-9a-f-]{36})/' -and $Matches[1] -cne $scopeSubscription) { throw 'Ownership journal role definition is in a different subscription from its scope.' }
      }
    }
    Assert-MaesterJournalMetadata $record.before $contract.values @() $Binding 'before' $record.kind
    Assert-MaesterJournalMetadata $record.after $contract.values @() $Binding 'after' $record.kind
    Assert-MaesterJournalAdoInventoryReceipt $record $Binding
    if ($null -ne $record.coveredByOperationId) {
      Assert-MaesterJournalGuid $record.coveredByOperationId
      if ($record.ownership -cne 'Mutation') { throw 'Only mutations may be covered by an owned parent operation.' }
    } elseif ($record.ownership -ceq 'Mutation' -and ($record.before.Count -eq 0 -or $record.after.Count -eq 0)) {
      throw 'A shared mutation requires sanitized before and after values.'
    }
    foreach ($timestamp in @($record.createdUtc, $record.updatedUtc)) {
      $parsed = [DateTimeOffset]::MinValue
      if ($timestamp -isnot [string] -or -not [DateTimeOffset]::TryParseExact($timestamp, 'o', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed) -or $parsed.Offset -ne [TimeSpan]::Zero) { throw 'Ownership journal has an invalid UTC checkpoint timestamp.' }
    }
  }
  Assert-MaesterJournalPublicationChains $Journal $operations
  foreach ($record in $Journal.records) {
    if ($null -eq $record.coveredByOperationId) { continue }
    if (-not $operations.ContainsKey($record.coveredByOperationId)) { throw 'Ownership journal references a missing parent operation.' }
    $parent = $operations[$record.coveredByOperationId]
    if ($parent.ownership -cne 'Created' -or $parent.state -ceq 'pending' -or $parent.exactIds.Count -eq 0 -or $parent.operationId -ceq $record.operationId) { throw 'Ownership journal parent does not prove an acknowledged owned creation.' }
    # A finite relationship map prevents an unrelated coincident ID from
    # becoming deletion coverage. Every required parent identity must match.
    $sameProject = $parent.expected.Contains('organizationId') -and $parent.expected.Contains('projectId') -and $record.expected.Contains('organizationId') -and $record.expected.Contains('projectId') -and $record.expected.organizationId -ceq $parent.expected.organizationId -and $record.expected.projectId -ceq $parent.expected.projectId
    $matchesParent = switch ($record.kind) {
      ApplicationConfiguration { $parent.kind -ceq 'EntraApplication' -and $record.expected.applicationObjectId -ceq $parent.exactIds.applicationObjectId -and $record.expected.appId -ceq $parent.exactIds.appId }
      OAuth2PermissionGrant { $parent.kind -ceq 'EntraServicePrincipal' -and $record.expected.clientId -ceq $parent.exactIds.servicePrincipalId -and (-not $record.expected.Contains('appId') -or $record.expected.appId -ceq $parent.expected.appId) }
      AdoServiceConnectionBinding { $sameProject -and $parent.kind -ceq 'AdoServiceConnection' -and $record.expected.serviceConnectionId -ceq $parent.exactIds.serviceConnectionId }
      AdoPipelineAuthorization {
        $sameProject -and (($record.expected.resourceType -ceq 'endpoint' -and $parent.kind -ceq 'AdoServiceConnection' -and $record.expected.resourceId -ceq $parent.exactIds.serviceConnectionId) -or
          ($record.expected.resourceType -ceq 'repository' -and $parent.kind -ceq 'AdoRepository' -and $record.expected.resourceId -ceq "$($parent.expected.projectId).$($parent.exactIds.repositoryId)"))
      }
      AdoRepositoryPublication { $sameProject -and $parent.kind -ceq 'AdoRepository' -and $record.expected.repositoryId -ceq $parent.exactIds.repositoryId }
      default { $false }
    }
    if (-not $matchesParent) { throw 'Ownership journal covered mutation does not identify its exact owned parent.' }
  }
}

# Publication successors are deliberately limited to branches in an owned repo.
# Receipts are append-only: the explicit predecessor and commit boundary describe
# one linear chain, not permission to revise an applied mutation receipt.
function Assert-MaesterJournalPublicationChains {
  param($Journal, $Operations)
  $positions = @{}
  for ($index = 0; $index -lt $Journal.records.Count; $index++) { $positions[$Journal.records[$index].operationId] = $index }
  $successors = @{}
  $activeRoots = @{}
  foreach ($record in $Journal.records) {
    if (-not $record.Contains('supersedesOperationId')) { continue }
    if ($record.kind -cne 'AdoRepositoryPublication' -or $record.ownership -cne 'Mutation' -or $null -eq $record.coveredByOperationId) { throw 'Only an owned-parent repository publication may supersede an operation.' }
    Assert-MaesterJournalGuid $record.supersedesOperationId
    if (-not $Operations.ContainsKey($record.supersedesOperationId)) { throw 'Repository publication references a missing predecessor operation.' }
    $prior = $Operations[$record.supersedesOperationId]
    if ($prior.kind -cne 'AdoRepositoryPublication' -or $prior.ownership -cne 'Mutation' -or $prior.coveredByOperationId -cne $record.coveredByOperationId) { throw 'Repository publication successor must identify the same exact owned parent and target.' }
    foreach ($field in $script:JournalKindContracts.AdoRepositoryPublication.expected) {
      if ($prior.expected[$field] -cne $record.expected[$field]) { throw 'Repository publication successor must identify the same exact owned parent and target.' }
    }
    if ($positions[$prior.operationId] -ge $positions[$record.operationId]) { throw 'Repository publication predecessor must be an earlier receipt; cycles and reordered chains are forbidden.' }
    if ($successors.ContainsKey($prior.operationId)) { throw 'Repository publication predecessor already has a successor; branching chains are forbidden.' }
    $successors[$prior.operationId] = $record.operationId
    if ($prior.state -ceq 'pending' -or -not $prior.exactIds.Contains('repositoryId') -or -not $prior.after.Contains('commitId') -or -not $record.before.Contains('commitId') -or -not $record.after.Contains('commitId')) { throw 'Repository publication successors require acknowledged predecessor and exact before/after commits.' }
    foreach ($commit in @($prior.after.commitId, $record.before.commitId, $record.after.commitId)) {
      if ($commit -isnot [string] -or $commit -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Repository publication successors require exact Git commit IDs.' }
    }
    if ($record.before.commitId -cne $prior.after.commitId) { throw 'Repository publication before commit does not match its predecessor after commit.' }
    if ($record.after.commitId -ceq $record.before.commitId) { throw 'A no-op repository publication must preserve the existing receipt.' }
    if ($record.state -cin @('applied', 'deleting', 'deleted') -and -not $record.exactIds.Contains('commitId')) { throw 'Repository publication successor requires its exact acknowledged commit ID.' }
  }
  foreach ($record in @($Journal.records | Where-Object kind -CEQ 'AdoRepositoryPublication')) {
    if ($record.exactIds.Contains('commitId') -and (-not $record.after.Contains('commitId') -or $record.exactIds.commitId -cne $record.after.commitId)) { throw 'Repository publication response commit differs from its planned after commit.' }
    if ($record.state -ceq 'deleted') { continue }
    $identity = @{}
    foreach ($field in $script:JournalKindContracts.AdoRepositoryPublication.expected) { $identity[$field] = $record.expected[$field] }
    $tuple = ConvertTo-MaesterJournalCanonicalJson $identity
    $root = $record
    while ($root.Contains('supersedesOperationId')) { $root = $Operations[$root.supersedesOperationId] }
    if ($activeRoots.ContainsKey($tuple) -and $activeRoots[$tuple] -cne $root.operationId) { throw 'Repository publication target has unrelated active receipts; an explicit linear successor chain is required.' }
    $activeRoots[$tuple] = $root.operationId
  }
}

function Assert-MaesterFunctionReceipt {
  param($Root, $Binding, [switch]$RequireStarted)
  # The caller holds the journal lifecycle lock. Never use a generation suffix for this marker.
  $infra = Import-Module (Join-Path $PSScriptRoot 'Maester-InfrastructureOwnership.psm1') -PassThru -ErrorAction Stop
  & $infra {
    param($Root, $Binding, [bool]$RequireStarted)
    $context = @{root=$Root; binding=@{
      environmentName=$Binding.environmentName; solutionName=$Binding.solutionName
      tenantId=$Binding.tenantId; subscriptionId=$Binding.subscriptionId; resourceGroupId=$Binding.resourceGroupId
    }}
    $active = Resolve-MaesterInfrastructureGeneration $context
    $receipt = Read-MaesterInfrastructureReceipt $active
    Assert-MaesterInfrastructurePath "$($active.path).terminal"
    if ($active.generation -or (Test-Path -LiteralPath "$($active.path).terminal") -or
        -not $receipt -or $receipt.state -cne 'Ready' -or
        $receipt.ownershipId -cne $Binding.functionFirstGenerationId -or
        $Binding.runtimeResourceId -inotIn $receipt.resourceIds -or
        $receipt.sourceHash -cne (Get-MaesterInfrastructureSourceHash $Root) -or
        ($RequireStarted -and -not $receipt.externalSetupStarted)) {
      throw 'The Function journal requires its matching first-generation Ready receipt and setup state.'
    }
  } $Root $Binding $RequireStarted.IsPresent
}

function Assert-MaesterAutomationReceipt {
  param($Session, $Binding, [switch]$Register)
  $held = $Session.AutomationReceipt
  if (!$held -or !$held.lock.CanWrite -or !$Session.Lock.CanWrite) { throw 'Both Automation lifecycle locks are required.' }
  $infra = Import-Module (Join-Path $PSScriptRoot 'Maester-InfrastructureOwnership.psm1') -PassThru -ErrorAction Stop
  & $infra {
    param($Held, $Binding, $Session, [bool]$Register)
    Assert-MaesterInfrastructurePath "$($Held.path).terminal"
    Assert-MaesterInfrastructurePath $Held.generationPath
    if ($Held.generation -or (Test-Path -LiteralPath $Held.generationPath) -or (Test-Path -LiteralPath "$($Held.path).terminal")) {
      throw 'Automation cannot continue a switched or terminal generation.'
    }
    $snapshot = Read-MaesterInfrastructureReceipt $Held -IncludeSnapshot
    $expected = if ($Session.AutomationStartedHash) { $Session.AutomationStartedHash } else { $Binding.automationReceiptSha256 }
    if (!$snapshot -or $snapshot.Sha256 -cne $expected) { throw 'Automation creation receipt changed. Stop for manual review.' }
    $r = $snapshot.Receipt
    if ($r.state -cne 'Ready' -or $r.externalSetupStarted -ne [bool]$Session.AutomationStartedHash -or
        $r.ownershipId -cne $Binding.automationFirstGenerationId -or
        $r.sourceHash -cne (Get-MaesterInfrastructureSourceHash $Held.context.root) -or
        $r.lockIds.Count -eq 0 -or @($r.lockStates.Values | Where-Object { $_ -cne 'Present' }).Count -or
        !([string[]]$r.resourceIds).Where({ [string]::Equals($_,$Binding.runtimeResourceId,[StringComparison]::OrdinalIgnoreCase) }).Count) {
      throw 'Automation requires its reviewed first-generation Ready receipt, runtime and intact locks.'
    }
    if ($Register) {
      if ($Session.AutomationStartedHash -or $r.externalSetupStarted) { throw 'Automation setup cannot be restarted.' }
      $r.externalSetupStarted = $true
      $Session.AutomationStartedHash = Get-MaesterInfrastructureHash ($r | ConvertTo-Json -Depth 12 -Compress)
      Write-MaesterInfrastructureReceipt $Held $r
    }
  } $held $Binding $Session $Register.IsPresent
}

function Open-MaesterOwnershipJournal {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$ProjectRoot,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Binding,
    [switch]$RequireExisting,
    [ValidateRange(0, 30000)][int]$LockTimeoutMilliseconds = 5000,
    [switch]$StartAutomationSetup
  )
  $bindingCopy = Copy-MaesterJournalInput $Binding
  Assert-MaesterJournalBinding $bindingCopy
  if ($StartAutomationSetup.IsPresent -ne $bindingCopy.Contains('automationFirstGenerationId') -or
      ($StartAutomationSetup -and $RequireExisting)) { throw 'Fresh Automation requires explicit start and a new dedicated journal.' }
  if (-not [IO.Path]::IsPathFullyQualified($ProjectRoot) -or $ProjectRoot -match '(^|[\\/])\.{1,2}([\\/]|$)') { throw 'Ownership journal requires an absolute project root without traversal.' }
  $root = [IO.Path]::GetFullPath($ProjectRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
  if (-not [IO.Directory]::Exists($root)) { throw 'Ownership journal project root does not exist.' }
  Assert-MaesterJournalSafePath $root
  $path = Join-Path $root ".azure/$($bindingCopy.environmentName)/maester-setup-ownership.json"
  Assert-MaesterJournalSafePath $path
  [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path)) | Out-Null
  Assert-MaesterJournalSafePath $path
  $lockPath = "$path.lock"
  Assert-MaesterJournalSafePath $lockPath
  # Follow the generation switch lock order. Both handles transfer to the new session.
  $held = $null
  if ($StartAutomationSetup) {
    $infra = Import-Module (Join-Path $PSScriptRoot 'Maester-InfrastructureOwnership.psm1') -PassThru -ErrorAction Stop
    $held = & $infra {
      param($Root, $Binding)
      Open-MaesterInfrastructureReceipt @{root=$Root; binding=@{
        environmentName=$Binding.environmentName; solutionName=$Binding.solutionName
        tenantId=$Binding.tenantId; subscriptionId=$Binding.subscriptionId; resourceGroupId=$Binding.resourceGroupId
      }}
    } $root $bindingCopy
  }
  $lock = $null
  $session = $null
  try {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
      try { $lock = [IO.FileStream]::new($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
      catch [IO.IOException] {
        if ($watch.ElapsedMilliseconds -ge $LockTimeoutMilliseconds) { throw 'Ownership journal lifecycle lock is held by another setup/down operation, or cannot be opened.' }
        Start-Sleep -Milliseconds ([Math]::Min(50, [Math]::Max(1, $LockTimeoutMilliseconds - $watch.ElapsedMilliseconds)))
      }
    } while ($null -eq $lock)
    $directory = [IO.Path]::GetDirectoryName($path)
    $infrastructurePath = Join-Path $directory 'maester-infrastructure-ownership.json'
    $generationPath = "$infrastructurePath.generation"
    Assert-MaesterJournalSafePath $generationPath
    Assert-MaesterJournalSafePath "$infrastructurePath.terminal"
    if (Test-Path -LiteralPath $generationPath) {
      if (-not $bindingCopy.Contains('infrastructureOwnershipId')) { throw 'Legacy ownership journal binding cannot open a switched infrastructure generation.' }
      $infra = Import-Module (Join-Path $PSScriptRoot 'Maester-InfrastructureOwnership.psm1') -PassThru -ErrorAction Stop
      $generation = & $infra {
        param($Root,$Binding,[bool]$Setup)
        $context = @{ root = $Root; binding = [ordered]@{
          environmentName = $Binding.environmentName; solutionName = $Binding.solutionName
          tenantId = $Binding.tenantId; subscriptionId = $Binding.subscriptionId; resourceGroupId = $Binding.resourceGroupId
        } }
        $active = Resolve-MaesterInfrastructureGeneration $context
        $receipt = Read-MaesterInfrastructureReceipt $active
        if (-not $receipt -or $receipt.state -cne 'Ready' -or -not $receipt.externalSetupStarted -or
            $receipt.ownershipId -cne $Binding.infrastructureOwnershipId) { throw 'The setup journal does not bind the current ready infrastructure generation.' }
        if ($Binding.Contains('runtimeResourceId') -ne $Binding.Contains('runtimePrincipalId')) { throw 'Generation-aware runtime binding requires both the resource and principal IDs.' }
        if ($Binding.Contains('runtimeResourceId')) {
          Assert-MaesterGenerationRuntime $context $receipt $Binding.runtimeResourceId $Binding.runtimePrincipalId -VerifyLive:$Setup
        }
        $active.generation.generationId
      } $root $bindingCopy (-not $RequireExisting)
      $path += ".$generation"
      $infrastructurePath += ".$generation"
      Assert-MaesterJournalSafePath "$infrastructurePath.terminal"
    } elseif ($bindingCopy.Contains('infrastructureOwnershipId')) {
      throw 'A generation binding requires an active infrastructure generation checkpoint.'
    }
    if (Test-Path -LiteralPath "$infrastructurePath.terminal") { throw 'The selected ownership generation is completed down.' }
    if ($bindingCopy.Contains('functionFirstGenerationId')) {
      Assert-MaesterFunctionReceipt -Root $root -Binding $bindingCopy
    }
    $session = [MaesterOwnershipJournalSession]::new($lock, $root, $path, (ConvertTo-MaesterJournalCanonicalJson $bindingCopy))
    if ($StartAutomationSetup) {
      $session.AutomationReceipt = $held
      if (Test-Path -LiteralPath $path) { throw 'Existing Automation journal requires manual review.' }
      Assert-MaesterAutomationReceipt $session $bindingCopy
    }
    Assert-MaesterJournalSession $session | Out-Null
    if ([IO.File]::Exists($path)) { Read-MaesterJournalFile $session | Out-Null }
    elseif ($RequireExisting) { throw 'Ownership journal is missing. Configuration IDs are not ownership evidence.' }
    else { Write-MaesterJournalFile $session @{ schemaVersion = '1.0'; binding = $bindingCopy; records = @() } }
    if ($StartAutomationSetup) {
      # Recheck the exact approved bytes after journal creation and before registration.
      $created = Read-MaesterJournalFile $session
      if ($created.records.Count) { throw 'Automation requires an empty new setup journal.' }
      Assert-MaesterAutomationReceipt $session $bindingCopy -Register
      Assert-MaesterAutomationReceipt $session $bindingCopy
    }
    return $session
  } catch {
    if ($session) { $session.Dispose() } else {
      if ($lock) { $lock.Dispose() }
      if ($held) { $held.lock.Dispose() }
    }
    throw
  }
}

function Get-MaesterOwnershipJournal {
  [CmdletBinding()]
  param([Parameter(Mandatory)]$Session, [switch]$IncludeSnapshotDigest, [string]$ExpectedFunctionOwnershipId)
  $binding = Assert-MaesterJournalSession $Session
  if ($binding.Contains('automationFirstGenerationId')) {
    if (!$Session.AutomationStartedHash) { throw 'Unregistered Automation setup.' }
    Assert-MaesterAutomationReceipt $Session $binding
  }
  if ($PSBoundParameters.ContainsKey('ExpectedFunctionOwnershipId')) {
    if (-not $binding.Contains('functionFirstGenerationId') -or $binding.functionFirstGenerationId -cne $ExpectedFunctionOwnershipId) {
      throw 'Function journal marker must equal the exact reviewed first-generation ownership ID.'
    }
    Assert-MaesterFunctionReceipt -Root $Session.Root -Binding $binding -RequireStarted
  }
  return (Read-MaesterJournalFile $Session -IncludeSnapshotDigest:$IncludeSnapshotDigest)
}

function Start-MaesterOwnedOperation {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Session,
    [Parameter(Mandatory)][string]$Key,
    [Parameter(Mandatory)][string]$Kind,
    [Parameter(Mandatory)][string]$PlanHash,
    [Parameter(Mandatory)][ValidateSet('Created', 'Mutation')][string]$Ownership,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Expected,
    [System.Collections.IDictionary]$Before = @{},
    [System.Collections.IDictionary]$After = @{},
    [string]$CoveredByOperationId,
    [string]$SupersedesOperationId
  )
  $journal = Get-MaesterOwnershipJournal $Session
  if ($journal.binding.Contains('automationFirstGenerationId') -and
      ($Kind -cne 'GraphAppRoleAssignment' -or $Ownership -cne 'Created' -or $PlanHash -cne $journal.binding.automationGrantPlanHash -or
       $Expected.principalId -ine $journal.binding.runtimePrincipalId)) { throw 'Automation operation differs from the reviewed grant binding.' }
  $existing = @($journal.records | Where-Object { $_.key -ceq $Key -and $_.state -cne 'deleted' })
  if ($existing.Count) { throw "Ownership operation '$Key' already exists ($($existing[0].state)); do not repeat the remote write. Inspect the existing receipt." }
  $now = [DateTimeOffset]::UtcNow.ToString('o')
  $record = @{
    operationId = [guid]::NewGuid().ToString()
    key = $Key
    kind = $Kind
    planHash = $PlanHash.ToLowerInvariant()
    ownership = $Ownership
    state = 'pending'
    expected = Copy-MaesterJournalInput $Expected
    exactIds = @{}
    before = Copy-MaesterJournalInput $Before
    after = Copy-MaesterJournalInput $After
    coveredByOperationId = if ($CoveredByOperationId) { $CoveredByOperationId.ToLowerInvariant() } else { $null }
    createdUtc = $now
    updatedUtc = $now
  }
  if ($PSBoundParameters.ContainsKey('SupersedesOperationId')) {
    $record.supersedesOperationId = $SupersedesOperationId.ToLowerInvariant()
    $prior = @($journal.records | Where-Object operationId -CEQ $record.supersedesOperationId)
    if ($prior.Count -ne 1 -or $prior[0].state -cne 'applied') { throw 'A repository publication predecessor must be the current applied receipt before a successor starts.' }
  }
  if ($CoveredByOperationId) {
    $parent = @($journal.records | Where-Object { $_.operationId -ceq $record.coveredByOperationId })
    if ($parent.Count -ne 1 -or $parent[0].state -cne 'applied' -or $parent[0].ownership -cne 'Created') { throw 'A covering parent must be an applied owned creation before the child mutation starts.' }
  }
  $tuple = ConvertTo-MaesterJournalCanonicalJson $record.expected
  if ($script:JournalKindContracts.ContainsKey($Kind)) {
    $identityFields = $script:JournalKindContracts[$Kind].expected
    $identity = @{}
    foreach ($field in $identityFields) { $identity[$field] = $record.expected[$field] }
    $tuple = ConvertTo-MaesterJournalCanonicalJson $identity
    foreach ($prior in @($journal.records | Where-Object { $_.state -cne 'deleted' -and $_.kind -ceq $Kind })) {
      $priorIdentity = @{}
      foreach ($field in $identityFields) { $priorIdentity[$field] = $prior.expected[$field] }
      if ((ConvertTo-MaesterJournalCanonicalJson $priorIdentity) -ceq $tuple -and -not ($Kind -ceq 'AdoRepositoryPublication' -and $record.Contains('supersedesOperationId'))) { throw 'The same active ownership target tuple already exists under another operation key; do not repeat the remote write.' }
    }
  }
  $journal.records = @($journal.records) + @($record)
  Write-MaesterJournalFile $Session $journal
  return (Copy-MaesterJournalInput $record)
}

function Complete-MaesterOwnedOperation {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Session,
    [Parameter(Mandatory)][string]$OperationId,
    [Parameter(Mandatory)][System.Collections.IDictionary]$ExactIds,
    [System.Collections.IDictionary]$After
  )
  # Preserve the exact response to a prior Pending operation, even if the receipt changed in flight.
  # No new request is authorized by this acknowledgement. Recheck immediately after completion.
  if ($Session -is [MaesterOwnershipJournalSession] -and $Session.AutomationReceipt) {
    $journal = Read-MaesterJournalFile $Session
  } else { $journal = Get-MaesterOwnershipJournal $Session }
  $id = $OperationId.ToLowerInvariant()
  Assert-MaesterJournalGuid $id
  $matchingRecords = @($journal.records | Where-Object { $_.operationId -ceq $id })
  if ($matchingRecords.Count -ne 1) { throw 'Ownership operation was not found.' }
  $record = $matchingRecords[0]
  $ids = Copy-MaesterJournalInput $ExactIds
  $field = Get-MaesterJournalAdoInventoryField $record.kind
  if ($field -and $record.after.Contains($field)) {
    if ($null -eq $After -or -not $After.Contains($field)) {
      throw 'An Azure DevOps inventory acknowledgement requires explicit observed after values.'
    }
    Assert-MaesterJournalAdoInventory $field $After[$field]
    $planned = ConvertTo-MaesterJournalAdoSnapshotJson $record.after $field
    $observed = ConvertTo-MaesterJournalAdoSnapshotJson $After $field
    if (-not [string]::Equals($planned, $observed, [StringComparison]::Ordinal)) {
      throw 'Observed Azure DevOps inventory differs from the planned after snapshot.'
    }
    # Keep the original ordering and representation when acknowledging the same set.
    $After = $record.after
  }
  if ($record.state -ceq 'applied') {
    if ($record.kind -ceq 'AdoRepositoryPublication' -and (ConvertTo-MaesterJournalCanonicalJson $record.exactIds) -cne (ConvertTo-MaesterJournalCanonicalJson $ids)) { throw 'An applied repository publication receipt cannot be replaced or enriched; append an explicit successor instead.' }
    foreach ($key in $record.exactIds.Keys) {
      if (-not $ids.Contains($key) -or $ids[$key] -cne $record.exactIds[$key]) { throw 'An applied ownership receipt cannot be replaced with different response metadata.' }
    }
    if ($PSBoundParameters.ContainsKey('After') -and (ConvertTo-MaesterJournalCanonicalJson $record.after) -cne (ConvertTo-MaesterJournalCanonicalJson (Copy-MaesterJournalInput $After))) { throw 'An applied ownership receipt cannot be replaced with different response metadata.' }
    if ((ConvertTo-MaesterJournalCanonicalJson $record.exactIds) -cne (ConvertTo-MaesterJournalCanonicalJson $ids)) {
      $record.exactIds = $ids
      $record.updatedUtc = [DateTimeOffset]::UtcNow.ToString('o')
      Write-MaesterJournalFile $Session $journal
    }
    return (Copy-MaesterJournalInput $record)
  }
  if ($record.state -cne 'pending') { throw 'Only the original pending operation may acknowledge a provider response.' }
  $record.exactIds = $ids
  if ($PSBoundParameters.ContainsKey('After')) {
    $afterCopy = Copy-MaesterJournalInput $After
    if ($record.kind -ceq 'AdoRepositoryPublication' -and $record.after.Contains('commitId') -and (-not $afterCopy.Contains('commitId') -or $afterCopy.commitId -cne $record.after.commitId)) { throw 'Repository publication response cannot replace its planned after commit.' }
    $record.after = $afterCopy
  }
  $record.state = 'applied'
  $record.updatedUtc = [DateTimeOffset]::UtcNow.ToString('o')
  Write-MaesterJournalFile $Session $journal
  return (Copy-MaesterJournalInput $record)
}

function Set-MaesterOwnedOperationState {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Session,
    [Parameter(Mandatory)][string]$OperationId,
    [Parameter(Mandatory)][ValidateSet('deleting', 'deleted', 'conflict')][string]$State,
    [System.Collections.IDictionary]$ExactIds,
    [ValidateSet(200, 204)][int]$DeleteStatusCode
  )
  $journal = Get-MaesterOwnershipJournal $Session
  if ($journal.binding.Contains('automationFirstGenerationId') -and $State -cne 'conflict') {
    throw 'Fresh Automation setup does not confer deletion authority.'
  }
  $id = $OperationId.ToLowerInvariant()
  Assert-MaesterJournalGuid $id
  $matchingRecords = @($journal.records | Where-Object { $_.operationId -ceq $id })
  if ($matchingRecords.Count -ne 1) { throw 'Ownership operation was not found.' }
  $record = $matchingRecords[0]
  if ($PSBoundParameters.ContainsKey('DeleteStatusCode')) {
    if ($record.kind -cne 'AdoPipeline' -or $record.state -cne 'deleting' -or $State -cne 'deleting' -or
        $PSBoundParameters.ContainsKey('ExactIds')) {
      throw 'Pipeline DELETE acknowledgement requires the existing deleting receipt with unchanged response IDs.'
    }
    if ($record.Contains('deleteStatusCode')) {
      if ($record.deleteStatusCode -ne $DeleteStatusCode) { throw 'The original pipeline DELETE acknowledgement cannot be replaced.' }
    } else {
      $record.deleteStatusCode = $DeleteStatusCode
      $record.updatedUtc = [DateTimeOffset]::UtcNow.ToString('o')
      Write-MaesterJournalFile $Session $journal
    }
    return (Copy-MaesterJournalInput $record)
  }
  if ($PSBoundParameters.ContainsKey('ExactIds')) {
    if ($record.state -cne 'pending' -or $State -cne 'conflict') {
      throw 'Response IDs can only be recorded when quarantining a pending operation.'
    }
    $record.exactIds = Copy-MaesterJournalInput $ExactIds
  }
  if ($record.state -ceq $State) { return (Copy-MaesterJournalInput $record) }
  $allowed = @{ pending = @('conflict'); applied = @('deleting', 'conflict'); deleting = @('deleted', 'conflict'); deleted = @(); conflict = @() }
  if ($State -cnotin $allowed[$record.state]) { throw "Invalid ownership journal state transition from '$($record.state)' to '$State'." }
  if ($State -ceq 'deleted' -and $record.kind -ceq 'AdoPipeline' -and -not $record.Contains('deleteStatusCode')) {
    throw 'Azure DevOps pipeline deletion cannot be completed without durable DELETE acknowledgement.'
  }
  if ($State -ceq 'deleting' -and @($journal.records | Where-Object { $_.coveredByOperationId -ceq $id -and $_.state -cin @('pending', 'conflict') }).Count) { throw 'An owned parent has an unresolved covered mutation; cleanup must stop.' }
  $record.state = $State
  $record.updatedUtc = [DateTimeOffset]::UtcNow.ToString('o')
  Write-MaesterJournalFile $Session $journal
  return (Copy-MaesterJournalInput $record)
}

Export-ModuleMember -Function Get-MaesterJournalRecoveryReview, Open-MaesterOwnershipJournal, Get-MaesterOwnershipJournal, Start-MaesterOwnedOperation, Complete-MaesterOwnedOperation, Set-MaesterOwnedOperationState
