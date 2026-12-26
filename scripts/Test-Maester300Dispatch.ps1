#Requires -Version 7.6
# Run in a trusted source checkout with an already authenticated read context.
# This command has no setup, approval or queue operation.
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Approval,
  [Parameter(Mandatory)][string]$Effective,
  [Parameter(Mandatory)][string]$EndpointStatement,
  [Parameter(Mandatory)][Collections.IDictionary]$Proposal,
  [Parameter(Mandatory)][Collections.IDictionary]$QueueRequest,
  [Parameter(Mandatory)][securestring]$AdoReadToken,
  [Parameter(Mandatory)][string]$MaesterPackagePath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$scopeModule = Import-Module (Join-Path $PSScriptRoot 'Maester.Scope300.psm1') -PassThru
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
    $options = [Text.Json.JsonDocumentOptions]@{ AllowDuplicateProperties=$false; MaxDepth=64 }
    $document = [Text.Json.JsonDocument]::Parse($response.Content,$options)
    try {
      if ($document.RootElement.ValueKind -ne 'Object') { throw }
      $item = $response.Content | ConvertFrom-Json -Depth 64 -DateKind String
      if ($item.PSObject.Properties.Name -imatch '^(?:error|errors|@odata\.nextLink|nextLink|continuationToken)$') { throw }
      $item
    } finally { $document.Dispose() }
  } catch { throw 'dispatch.readUnavailable' }
}

function Assert-DispatchEndpoint($Endpoint) {
  $owner = $endpointApproval.value
  Assert-DispatchValue $Endpoint.id $p.endpointId
  Assert-DispatchValue $Endpoint.name $p.connection
  if ($Endpoint.type -isnot [string] -or ![string]::Equals($Endpoint.type,'AzureRM',[StringComparison]::OrdinalIgnoreCase) -or
      $Endpoint.isReady -isnot [bool] -or !$Endpoint.isReady -or $Endpoint.isShared -isnot [bool] -or $Endpoint.isShared -or
      $Endpoint.data.isDraft -isnot [bool] -or $Endpoint.data.isDraft -or
      $Endpoint.serviceEndpointProjectReferences -isnot [array] -or $Endpoint.serviceEndpointProjectReferences.Count -ne 1) {
    throw 'dispatch.endpointUnavailable'
  }
  $reference = $Endpoint.serviceEndpointProjectReferences[0]
  Assert-DispatchValue $reference.name $p.connection
  Assert-DispatchValue $reference.projectReference.id $p.projectId
  Assert-DispatchValue $reference.projectReference.name $owner.projectName
  Assert-DispatchValue $Endpoint.url 'https://management.azure.com/'
  Assert-DispatchValue $Endpoint.data.subscriptionId $p.subscriptionId
  Assert-DispatchValue $Endpoint.data.environment 'AzureCloud'
  Assert-DispatchValue $Endpoint.data.scopeLevel 'Subscription'
  Assert-DispatchValue $Endpoint.authorization.scheme 'WorkloadIdentityFederation'
  $parameters = $Endpoint.authorization.parameters
  Assert-DispatchValue $parameters.tenantid $p.tenantId
  Assert-DispatchValue $parameters.serviceprincipalid $p.clientId
  Assert-DispatchValue $parameters.scope $owner.resourceGroupScope
  Assert-DispatchValue $parameters.workloadIdentityFederationIssuer $owner.issuer
  Assert-DispatchValue $parameters.workloadIdentityFederationSubject $owner.subject
}

function Assert-DispatchAuthorization {
  $path = "$($p.projectId)/_apis/serviceendpoint/endpoints"
  $name = [uri]::EscapeDataString($p.connection)
  $named = Read-DispatchSource "$($path)?endpointNames=$name&api-version=7.1"
  if ($named.count -isnot [long] -or $named.count -ne 1 -or $named.value -isnot [array] -or $named.value.Count -ne 1) {
    throw 'dispatch.ambiguousEndpoint'
  }
  Assert-DispatchEndpoint $named.value[0]
  Assert-DispatchEndpoint (Read-DispatchSource "$path/$($p.endpointId)?api-version=7.1")
  $resources = @{endpoint=$p.endpointId; repository="$($p.projectId).$($p.repositoryId)"}
  foreach ($kind in $resources.Keys) {
    $id = $resources[$kind]
    $response = Read-DispatchSource "$($p.projectId)/_apis/pipelines/pipelinePermissions/$kind/$($id)?api-version=7.1-preview.1"
    # Use the setup inventory parser only. No access planner or mutation helper.
    $state = & $bootstrap { param($raw,$type,$key) Get-MaesterAdoPermissionState $raw $type $key } $response $kind $id
    $grants = @($state.pipelines | Where-Object authorized)
    if ($grants.Count -ne 1 -or $grants[0].id -cne [string]$p.definitionId) { throw 'dispatch.pipelineAuthorization' }
  }
}

function Assert-DispatchBinding {
  $org = Read-DispatchSource '_apis/connectionData?api-version=7.1-preview.1'
  Assert-DispatchValue $org.instanceId $p.organizationId
  $project = Read-DispatchSource "_apis/projects/$($p.projectId)?api-version=7.1"
  Assert-DispatchValue $project.id $p.projectId
  Assert-DispatchValue $project.visibility 'private'
  Assert-DispatchValue $project.name $endpointApproval.value.projectName
  Assert-DispatchValue $project.state 'wellFormed'
  Assert-DispatchAuthorization
  $d = Read-DispatchSource "$($p.projectId)/_apis/build/definitions/$($p.definitionId)?api-version=7.1"
  if ($d.id -isnot [long] -or $d.id -ne $p.definitionId -or $d.revision -isnot [long] -or $d.revision -ne $p.revision -or
      $d.process.type -isnot [long] -or $d.process.type -ne 2) { throw 'dispatch.definitionMismatch' }
  # The approved source profile has no definition-level variables or groups.
  # Missing inventory cannot prove absence on either side of the file reads.
  if (!$d.PSObject.Properties['variables'] -or !$d.PSObject.Properties['variableGroups'] -or
      $null -eq $d.variables -or $d.variables.GetType() -ne [System.Management.Automation.PSCustomObject] -or
      @($d.variables.PSObject.Properties).Count -ne 0 -or
      $d.variableGroups -isnot [array] -or $d.variableGroups.Count -ne 0) {
    throw 'dispatch.definitionOverrides'
  }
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
    endpointId=$p.endpointId; organization=$p.organization; projectId=$p.projectId; definitionId=$p.definitionId; revision=$p.revision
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

  # Inspect exact bytes supplied for review. Never send the proposed request.
  $uri = "$base/$($p.projectId)/_apis/pipelines/$($p.definitionId)/runs?pipelineVersion=$($p.revision)&api-version=7.1"
  if ($QueueRequest.psbase.Count -ne 3 -or $QueueRequest.body -isnot [byte[]] -or
      !$QueueRequest.body.Length -or $QueueRequest.body.Length -gt 16384) { throw 'dispatch.request' }
  foreach ($key in 'method','uri','body') {
    if ([array]::IndexOf([object[]]$QueueRequest.psbase.Keys,$key) -lt 0) { throw 'dispatch.request' }
  }
  Assert-DispatchValue $QueueRequest.method 'POST'
  Assert-DispatchValue $QueueRequest.uri $uri
  $bytes = [byte[]]$QueueRequest.body.Clone()
  $prefix = [Text.Encoding]::UTF8.GetBytes("POST`n$uri`n")
  $hash = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([byte[]]($prefix + $bytes)))
  Assert-DispatchValue $hash $endpointApproval.value.requestSha256
  $body = & $scopeModule { param($raw) Read-ScopeJson $raw } $bytes
  Compare-InputMap $body @{
    resources=@{repositories=@{self=@{refName=$p.ref; version=$p.commit}}}
    templateParameters=$p.parameters
  }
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
    elseif ($path -ceq 'maester300-pester-ids.json') {
      $null = ConvertFrom-Maester300PesterProfile -Bytes $bytes
      continue
    }
    elseif ($path.StartsWith('Custom/',[StringComparison]::Ordinal)) { continue }
    else { $content = Get-Content -LiteralPath (Join-Path $root $path) -Raw }
    Assert-DispatchValue $digest ([Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($content))))
  }
}

try {
  $scope = Read-Maester300Scope -Phase dispatch -Approval $Approval -Effective $Effective
  $endpointApproval = Read-Maester300EndpointApproval -Scope $scope -EndpointApproval $EndpointStatement
  $bootstrap = Import-Module (Join-Path $PSScriptRoot 'Maester-AdoBootstrap.psm1') -Scope Local -PassThru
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
  $receipt = Get-Maester300ScopeReceipt $scope
  $receipt.requestSha256 = $endpointApproval.value.requestSha256
  $receipt.endpointApprovalSha256 = $endpointApproval.digest
  $receipt.expires = [math]::Min($receipt.expires,$endpointApproval.value.expires)
  if ($receipt.expires -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { throw 'dispatch.expired' }
  $receipt
} catch {
  # Strip request URLs, provider bodies and credentials from operator output.
  $code = $_.Exception.Message
  if ($code -cnotmatch '\A(?:scope|dispatch|assessment)\.[a-zA-Z0-9]+\z') { $code = 'dispatch.unverified' }
  throw $code
}
