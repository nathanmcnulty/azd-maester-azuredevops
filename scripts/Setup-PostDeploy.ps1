[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$EnvironmentName,

  [Parameter(Mandatory = $false)]
  [string]$ResourceGroupName,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [Parameter(Mandatory = $false)]
  [string]$SecurityGroupObjectId,

  [Parameter(Mandatory = $false)]
  [string]$SecurityGroupDisplayName,

  [Parameter(Mandatory = $false)]
  [ValidateSet('Minimal', 'Extended')]
  [string]$PermissionProfile = 'Extended',

  [Parameter(Mandatory = $false)]
  [switch]$IncludeExchange,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeTeams,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeAzure,

  [Parameter(Mandatory = $false)]
  [string[]]$AzureScopes,

  [Parameter(Mandatory = $false)]
  [string]$AdoOrganization,

  [Parameter(Mandatory = $false)]
  [string]$AdoProject,

  [Parameter(Mandatory = $false)]
  [string]$AdoRepositoryName,

  [Parameter(Mandatory = $false)]
  [string]$AdoPipelineName,

  [Parameter(Mandatory = $false)]
  [string]$AdoServiceConnectionName,

  [Parameter(Mandatory = $false)]
  [string]$PipelineYamlPath,

  [Parameter(Mandatory = $false)]
  [string]$DefaultBranch,

  [Parameter(Mandatory = $false)]
  [string]$ScheduleCron,

  [Parameter(Mandatory = $false)]
  [bool]$CreateRepositoryIfMissing,

  [Parameter(Mandatory = $false)]
  [bool]$PushPipelineFiles,

  [Parameter(Mandatory = $false)]
  [bool]$ValidatePipelineRun,

  [Parameter(Mandatory = $false)]
  [bool]$FailOnTestFailures,

  [Parameter(Mandatory = $false)]
  [string]$MailRecipient,

  [Parameter(Mandatory = $false)]
  [string]$MailSender,

  [Parameter(Mandatory = $false)]
  [switch]$ApproveGraphGrantChanges,

  [Parameter(Mandatory = $false)]
  [switch]$ApproveMailSendGrant,

  [Parameter(Mandatory = $false)]
  [switch]$SkipGraphGrantChanges
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-EnvValue {
  param(
    [Parameter(Mandatory = $true)]
    $Lines,

    [Parameter(Mandatory = $true)]
    [string]$Name
  )

  if ($Lines -is [hashtable]) {
    if ($Lines.ContainsKey($Name)) {
      return [string]$Lines[$Name]
    }
    return $null
  }

  foreach ($line in @($Lines)) {
    if ($line -like "$Name=*") {
      return $line.Split('=', 2)[1].Trim('"')
    }
  }

  return $null
}

function ConvertTo-PlainTextToken {
  param(
    [Parameter(Mandatory = $true)]
    $TokenValue
  )

  if ($TokenValue -is [string]) {
    return $TokenValue
  }

  if ($TokenValue -is [System.Security.SecureString]) {
    $ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($TokenValue)
    try {
      return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    }
    finally {
      [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    }
  }

  return [string]$TokenValue
}

function Get-AzureDevOpsAccessToken {
  param(
    [Parameter(Mandatory = $false)]
    [string]$TenantId
  )

  $cliToken = Get-AzCliAccessToken -Resource '499b84ac-1321-427f-aa17-267ca6975798' -TenantId $TenantId
  if (-not [string]::IsNullOrWhiteSpace($cliToken)) {
    return $cliToken.Trim()
  }

  try {
    $tokenParams = @{ ResourceUrl = '499b84ac-1321-427f-aa17-267ca6975798' }
    if (-not [string]::IsNullOrWhiteSpace($TenantId)) {
      $tokenParams['TenantId'] = $TenantId
    }
    $tokenResponse = Get-AzAccessToken @tokenParams
    $azToken = ConvertTo-PlainTextToken -TokenValue $tokenResponse.Token
    if (-not [string]::IsNullOrWhiteSpace($azToken)) {
      return $azToken.Trim()
    }
  }
  catch {
    Write-Verbose "Azure PowerShell Azure DevOps token acquisition failed: $($_.Exception.Message)"
  }

  throw 'Could not acquire an Azure DevOps token. Ensure the selected Azure CLI or Azure PowerShell account is authenticated for the target tenant.'
}

function Invoke-AdoRestMethod {
  param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')]
    [string]$Method,

    [Parameter(Mandatory = $true)]
    [string]$Uri,

    [Parameter(Mandatory = $false)]
    [string]$Payload,

    [Parameter(Mandatory = $false)]
    [string]$TenantId
  )

  $token = Get-AzureDevOpsAccessToken -TenantId $TenantId
  $invokeParams = @{
    Method  = $Method
    Uri     = $Uri
    Headers = @{ Authorization = "Bearer $token" }
  }
  if ($PSBoundParameters.ContainsKey('Payload') -and $null -ne $Payload) {
    $invokeParams['Body'] = $Payload
    $invokeParams['ContentType'] = 'application/json'
  }

  $responseStatus = 0
  $responseHeaders = $null
  $response = Invoke-RestMethod @invokeParams -SkipHttpErrorCheck -StatusCodeVariable responseStatus -ResponseHeadersVariable responseHeaders
  $content = if ($null -eq $response) {
    ''
  }
  elseif ($response -is [string]) {
    $response
  }
  else {
    ConvertTo-Json -InputObject $response -Depth 50
  }

  return [pscustomobject]@{
    StatusCode = [int]$responseStatus
    Content    = $content
    Headers    = $responseHeaders
  }
}

function Test-RequiredValue {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Value,

    [Parameter(Mandatory = $true)]
    [string]$Name
  )

  if ([string]::IsNullOrWhiteSpace($Value)) {
    throw "$Name is required."
  }

  return $Value.Trim()
}
function Get-OptionalPropertyValue {
  param(
    [Parameter(Mandatory = $false)]
    $InputObject,

    [Parameter(Mandatory = $true)]
    [string[]]$PropertyNames
  )

  if ($null -eq $InputObject) {
    return $null
  }

  foreach ($propertyName in $PropertyNames) {
    $property = $InputObject.PSObject.Properties | Where-Object { $_.Name -ieq $propertyName } | Select-Object -First 1
    if ($property) {
      return $property.Value
    }
  }

  return $null
}
function Get-CompleteInventory {
  param($Payload, [string]$Operation)

  $items = if ($Payload -is [Collections.IDictionary]) { ,$Payload['value'] }
  elseif ($Payload -and $Payload.PSObject.Properties['value']) { ,$Payload.value }
  $continuations = if ($Payload -is [Collections.IDictionary]) {
    $Payload['@odata.nextLink'], $Payload['nextLink']
  }
  else {
    Get-OptionalPropertyValue -InputObject $Payload -PropertyNames '@odata.nextLink'
    Get-OptionalPropertyValue -InputObject $Payload -PropertyNames 'nextLink'
  }
  if ($items -isnot [Collections.IList] -or @($continuations | Where-Object { $_ }).Count) {
    throw "${Operation}: Inventory must contain a complete value array."
  }
  foreach ($item in $items) {
    if ($item -isnot [Collections.IDictionary] -and $item -isnot [pscustomobject]) {
      throw "${Operation}: Inventory contains an invalid entry."
    }
    $item
  }
}

function Save-AdoResourceOwnership {
  param([string]$IdKey, [string]$CreatedKey, [string]$Id, [bool]$Owned)

  if ([string]::IsNullOrWhiteSpace($Id)) { throw "receipt.unknownCreation: Missing ID for '$IdKey'." }
  if ($deploymentValues[$CreatedKey] -ieq 'true' -and $deploymentValues[$IdKey] -ine $Id) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name $CreatedKey -Value 'false'
  }
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name $IdKey -Value $Id
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name $CreatedKey -Value $Owned.ToString().ToLowerInvariant()
}

function Save-CreatedGrantId {
  param([string]$Name, [string]$Id)

  try {
    # Retain earlier receipts, including those written before this run was interrupted.
    $raw = [string]$deploymentValues[$Name]
    $priorIds = if ($raw.TrimStart().StartsWith('[')) { $raw | ConvertFrom-Json -ErrorAction Stop }
    elseif ($raw) { $raw -split ';' }
    $ids = @(@($priorIds) + $Id | Where-Object { $_ } | Sort-Object -CaseSensitive -Unique)
    Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name $Name -Values $ids
    $deploymentValues[$Name] = $ids -join ';'
  }
  catch {
    throw "receipt.persistenceFailed: Could not persist creation ID '$Id' in '$Name'. $($_.Exception.Message)"
  }
}

function Set-AdoPipelineResourceAuthorization {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Organization,

    [Parameter(Mandatory = $true)]
    [string]$Project,

    [Parameter(Mandatory = $true)]
    [ValidateSet('endpoint', 'repository')]
    [string]$ResourceType,

    [Parameter(Mandatory = $true)]
    [string]$ResourceId,

    [Parameter(Mandatory = $true)]
    [string]$ResourceLabel,

    [Parameter(Mandatory = $true)]
    [int]$PipelineId,

    [Parameter(Mandatory = $false)]
    [bool]$OwnedResource = $false,

    [Parameter(Mandatory = $false)]
    [bool]$RestrictToSinglePipeline = $false,

    [Parameter(Mandatory = $false)]
    [string]$TenantId
  )

  if ($PipelineId -le 0) {
    throw "A valid positive PipelineId is required to authorize $ResourceType '$ResourceLabel'."
  }

  $projectEncoded = [System.Uri]::EscapeDataString($Project)
  $permissionsUri = "https://dev.azure.com/$Organization/$projectEncoded/_apis/pipelines/pipelinePermissions/$ResourceType/$($ResourceId)?api-version=7.1-preview.1"
  $existingResponse = Invoke-AdoRestMethod -Method GET -Uri $permissionsUri -TenantId $TenantId
  if ($null -eq $existingResponse -or
      -not $existingResponse.PSObject.Properties['StatusCode'] -or
      [int]$existingResponse.StatusCode -lt 200 -or
      [int]$existingResponse.StatusCode -ge 300) {
    $code = if ($existingResponse -and $existingResponse.PSObject.Properties['StatusCode']) { $existingResponse.StatusCode } else { 'none' }
    throw "ownership.permissionsReadFailed: Reading Azure DevOps $ResourceType '$ResourceLabel' pipeline permissions failed with HTTP status $code."
  }
  if ([string]::IsNullOrWhiteSpace($existingResponse.Content)) {
    throw "ownership.permissionsEmptyBody: Azure DevOps $ResourceType '$ResourceLabel' pipeline permissions returned an empty response body."
  }
  try {
    $existingPayload = $existingResponse.Content | ConvertFrom-Json -ErrorAction Stop
  }
  catch {
    throw "ownership.permissionsMalformed: Azure DevOps $ResourceType '$ResourceLabel' pipeline permissions returned malformed JSON: $($_.Exception.Message)"
  }
  if ($null -eq $existingPayload -or -not $existingPayload.PSObject.Properties['allPipelines'] -or $null -eq $existingPayload.allPipelines -or
      -not $existingPayload.allPipelines.PSObject.Properties['authorized']) {
    throw "ownership.permissionsMalformed: Azure DevOps $ResourceType '$ResourceLabel' pipeline permissions payload is missing allPipelines.authorized."
  }
  $existingAllPipelines = ConvertTo-BoolOrDefault -Value ([string]$existingPayload.allPipelines.authorized) -Default $true
  $existingAuthorizedPipelines = @()
  if ($existingPayload.PSObject.Properties['pipelines'] -and $existingPayload.pipelines) {
    $existingAuthorizedPipelines = @($existingPayload.pipelines | Where-Object {
        ConvertTo-BoolOrDefault -Value ([string]$_.authorized) -Default $false
      })
  }

  if ($existingAllPipelines -and -not $OwnedResource) {
    throw "Azure DevOps $ResourceType '$ResourceLabel' currently authorizes all project pipelines (allPipelines=true). Restrict it to pipeline '$PipelineId' or use an environment-owned resource before continuing."
  }

  $otherAuthorized = @($existingAuthorizedPipelines | Where-Object { [int]$_.id -ne $PipelineId })
  if ($RestrictToSinglePipeline -and $otherAuthorized.Count -gt 0 -and -not $OwnedResource) {
    $otherIds = ($otherAuthorized | ForEach-Object { [string]$_.id }) -join ', '
    throw "Azure DevOps $ResourceType '$ResourceLabel' authorizes unexpected pipeline(s) [$otherIds] in addition to '$PipelineId'."
  }

  $needsPatch = $existingAllPipelines -or
    (@($existingAuthorizedPipelines | Where-Object { [int]$_.id -eq $PipelineId }).Count -eq 0) -or
    ($RestrictToSinglePipeline -and $otherAuthorized.Count -gt 0)

  if ($needsPatch) {
    if (-not $OwnedResource) {
      throw "ownership.unownedResourceMutationBlocked: Azure DevOps $ResourceType '$ResourceLabel' is not owned by this environment and is not already authorized/restricted for pipeline '$PipelineId'. Refusing to PATCH an unowned resource."
    }
    Write-Host "Granting pipeline '$PipelineId' access to $ResourceType '$ResourceLabel' (allPipelines=false)..."
    $pipelineEntries = [Collections.Generic.List[hashtable]]::new()
    $pipelineEntries.Add(@{ id = $PipelineId; authorized = $true })
    if ($RestrictToSinglePipeline -and $OwnedResource) {
      foreach ($other in $otherAuthorized) {
        $pipelineEntries.Add(@{ id = [int]$other.id; authorized = $false })
      }
    }

    $patchBody = @{
      allPipelines = @{
        authorized = $false
      }
      pipelines = @($pipelineEntries.ToArray())
    } | ConvertTo-Json -Depth 10 -Compress

    $patchResponse = Invoke-AdoRestMethod -Method PATCH -Uri $permissionsUri -TenantId $TenantId -Payload $patchBody
    if ($null -eq $patchResponse -or
        -not $patchResponse.PSObject.Properties['StatusCode'] -or
        [int]$patchResponse.StatusCode -lt 200 -or
        [int]$patchResponse.StatusCode -ge 300) {
      $patchCode = if ($patchResponse -and $patchResponse.PSObject.Properties['StatusCode']) { $patchResponse.StatusCode } else { 'none' }
      throw "ownership.permissionsPatchFailed: Updating Azure DevOps $ResourceType '$ResourceLabel' pipeline permissions failed with HTTP status $patchCode."
    }
  }

  $verifiedResponse = Invoke-AdoRestMethod -Method GET -Uri $permissionsUri -TenantId $TenantId
  if ($null -eq $verifiedResponse -or
      -not $verifiedResponse.PSObject.Properties['StatusCode'] -or
      [int]$verifiedResponse.StatusCode -lt 200 -or
      [int]$verifiedResponse.StatusCode -ge 300 -or
      [string]::IsNullOrWhiteSpace($verifiedResponse.Content)) {
    throw "ownership.permissionsReadbackFailed: Reading back Azure DevOps $ResourceType '$ResourceLabel' pipeline permissions failed."
  }
  $verifiedAllPipelines = $true
  $verifiedPipelineAuthorized = $false
  $verifiedOtherAuthorized = @()
  try {
    $verifiedPayload = $verifiedResponse.Content | ConvertFrom-Json -ErrorAction Stop
  }
  catch {
    throw "ownership.permissionsReadbackMalformed: Readback JSON for $ResourceType '$ResourceLabel' was malformed."
  }
  if ($verifiedPayload -and $verifiedPayload.PSObject.Properties['allPipelines'] -and $verifiedPayload.allPipelines) {
    $verifiedAllPipelines = ConvertTo-BoolOrDefault -Value ([string]$verifiedPayload.allPipelines.authorized) -Default $true
  }
  if ($verifiedPayload -and $verifiedPayload.PSObject.Properties['pipelines'] -and $verifiedPayload.pipelines) {
    $activePipelines = @($verifiedPayload.pipelines | Where-Object {
        ConvertTo-BoolOrDefault -Value ([string]$_.authorized) -Default $false
      })
    $verifiedPipelineAuthorized = @($activePipelines | Where-Object { [int]$_.id -eq $PipelineId }).Count -eq 1
    $verifiedOtherAuthorized = @($activePipelines | Where-Object { [int]$_.id -ne $PipelineId })
  }

  if ($verifiedAllPipelines) {
    throw "Azure DevOps $ResourceType '$ResourceLabel' still authorizes all project pipelines after authorization readback."
  }
  if (-not $verifiedPipelineAuthorized) {
    throw "Azure DevOps $ResourceType '$ResourceLabel' was not authorized for pipeline '$PipelineId' after readback."
  }
  if ($RestrictToSinglePipeline -and $verifiedOtherAuthorized.Count -gt 0) {
    $otherIds = ($verifiedOtherAuthorized | ForEach-Object { [string]$_.id }) -join ', '
    throw "Azure DevOps $ResourceType '$ResourceLabel' still authorizes unexpected pipeline(s) [$otherIds] after readback."
  }

  return $true
}

function Test-AdoServiceConnectionAuthorizedForPipelines {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Organization,

    [Parameter(Mandatory = $true)]
    [string]$Project,

    [Parameter(Mandatory = $true)]
    [string]$ServiceConnectionId,

    [Parameter(Mandatory = $true)]
    [string]$ServiceConnectionName,

    [Parameter(Mandatory = $true)]
    [int]$PipelineId,

    [Parameter(Mandatory = $false)]
    [bool]$OwnedResource = $true,

    [Parameter(Mandatory = $false)]
    [string]$TenantId
  )

  return Set-AdoPipelineResourceAuthorization `
    -Organization $Organization `
    -Project $Project `
    -ResourceType 'endpoint' `
    -ResourceId $ServiceConnectionId `
    -ResourceLabel $ServiceConnectionName `
    -PipelineId $PipelineId `
    -OwnedResource $OwnedResource `
    -RestrictToSinglePipeline $true `
    -TenantId $TenantId
}

function Set-AdoRepositoryAuthorizedForPipelines {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Organization,

    [Parameter(Mandatory = $true)]
    [string]$Project,

    [Parameter(Mandatory = $true)]
    [string]$ProjectId,

    [Parameter(Mandatory = $true)]
    [string]$RepositoryId,

    [Parameter(Mandatory = $true)]
    [string]$RepositoryName,

    [Parameter(Mandatory = $true)]
    [int]$PipelineId,

    [Parameter(Mandatory = $false)]
    [bool]$OwnedResource = $false,

    [Parameter(Mandatory = $false)]
    [string]$TenantId
  )

  $null = Set-AdoPipelineResourceAuthorization `
    -Organization $Organization `
    -Project $Project `
    -ResourceType 'repository' `
    -ResourceId "$ProjectId.$RepositoryId" `
    -ResourceLabel $RepositoryName `
    -PipelineId $PipelineId `
    -OwnedResource $OwnedResource `
    -RestrictToSinglePipeline $OwnedResource `
    -TenantId $TenantId
}

function Assert-AdoPipelineBinding {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Organization,

    [Parameter(Mandatory = $true)]
    [string]$Project,

    [Parameter(Mandatory = $true)]
    [int]$PipelineId,

    [Parameter(Mandatory = $true)]
    [string]$ExpectedRepositoryId,

    [Parameter(Mandatory = $true)]
    [string]$ExpectedYamlPath,

    [Parameter(Mandatory = $false)]
    [string]$TenantId
  )

  $projectEncoded = [System.Uri]::EscapeDataString($Project)
  $pipelineUri = "https://dev.azure.com/$Organization/$projectEncoded/_apis/pipelines/$($PipelineId)?api-version=7.1"
  $response = Invoke-AdoRestMethod -Method GET -Uri $pipelineUri -TenantId $TenantId
  if ([string]::IsNullOrWhiteSpace($response.Content)) {
    throw "Azure DevOps pipeline '$PipelineId' definition could not be read for binding verification."
  }

  $definition = $response.Content | ConvertFrom-Json
  $config = Get-OptionalPropertyValue -InputObject $definition -PropertyNames @('configuration')
  $configType = [string](Get-OptionalPropertyValue -InputObject $config -PropertyNames @('type'))
  $actualPath = [string](Get-OptionalPropertyValue -InputObject $config -PropertyNames @('path'))
  $repoObj = Get-OptionalPropertyValue -InputObject $config -PropertyNames @('repository')
  $repoType = [string](Get-OptionalPropertyValue -InputObject $repoObj -PropertyNames @('type'))
  $actualRepoId = [string](Get-OptionalPropertyValue -InputObject $repoObj -PropertyNames @('id'))

  $normalizedExpectedPath = '/' + $ExpectedYamlPath.Trim().TrimStart('/')
  $normalizedActualPath = '/' + $actualPath.Trim().TrimStart('/')

  if ($configType -ine 'yaml' -or $repoType -ine 'azureReposGit' -or
      $actualRepoId -ine $ExpectedRepositoryId -or $normalizedActualPath -cne $normalizedExpectedPath) {
    throw ("Azure DevOps pipeline '$PipelineId' does not match the expected generated binding. " +
      "Expected repo='$ExpectedRepositoryId' path='$normalizedExpectedPath' (yaml/azureReposGit); " +
      "actual repo='$actualRepoId' path='$normalizedActualPath' ($configType/$repoType).")
  }

  return $definition
}

function Resolve-AdoResourceOwnership {
  param(
    [Parameter(Mandatory = $false)]
    [bool]$PreviouslyCreatedByEnvironment = $false,

    [Parameter(Mandatory = $false)]
    [string]$PreviousResourceId = '',

    [Parameter(Mandatory = $true)]
    [string]$CurrentResourceId,

    [Parameter(Mandatory = $false)]
    [bool]$CreatedNow = $false,

    [Parameter(Mandatory = $false)]
    [bool]$ReusedFallback = $false
  )

  if ($CreatedNow) {
    return $true
  }
  if ($ReusedFallback) {
    return $false
  }
  if (-not $PreviouslyCreatedByEnvironment -or [string]::IsNullOrWhiteSpace($PreviousResourceId)) {
    return $false
  }
  return ($CurrentResourceId -ieq $PreviousResourceId)
}

function Assert-ReusedAdoServiceConnectionBoundary {
  param(
    [Parameter(Mandatory = $true)]
    $ServiceConnection,

    [Parameter(Mandatory = $true)]
    [string]$Organization,

    [Parameter(Mandatory = $true)]
    [string]$Project,

    [Parameter(Mandatory = $true)]
    [string]$ExpectedTenantId,

    [Parameter(Mandatory = $true)]
    [string]$ExpectedSubscriptionId,

    [Parameter(Mandatory = $true)]
    [string]$ExpectedScope,

    [Parameter(Mandatory = $false)]
    [int]$AllowedPipelineId = 0,

    [Parameter(Mandatory = $false)]
    [string]$TenantId = ''
  )

  $scId = [string](Get-OptionalPropertyValue -InputObject $ServiceConnection -PropertyNames @('id'))
  $scName = [string](Get-OptionalPropertyValue -InputObject $ServiceConnection -PropertyNames @('name'))
  if ([string]::IsNullOrWhiteSpace($scId)) {
    throw "wif.reusedEndpointInvalid: Reused service connection '$scName' did not return an id."
  }

  $scType = [string](Get-OptionalPropertyValue -InputObject $ServiceConnection -PropertyNames @('type'))
  if ([string]::IsNullOrWhiteSpace($scType) -or $scType -ine 'azurerm') {
    throw "wif.reusedEndpointTypeMismatch: Reused service connection '$scName' has type '$scType', expected 'azurerm'."
  }

  $auth = Get-OptionalPropertyValue -InputObject $ServiceConnection -PropertyNames @('authorization')
  $scheme = [string](Get-OptionalPropertyValue -InputObject $auth -PropertyNames @('scheme'))
  if ([string]::IsNullOrWhiteSpace($scheme) -or $scheme -ine 'WorkloadIdentityFederation') {
    throw "wif.reusedEndpointSchemeMismatch: Reused service connection '$scName' uses scheme '$scheme', expected 'WorkloadIdentityFederation'."
  }

  $params = Get-OptionalPropertyValue -InputObject $auth -PropertyNames @('parameters')
  $issuer = [string](Get-OptionalPropertyValue -InputObject $params -PropertyNames @('workloadIdentityFederationIssuer'))
  $subject = [string](Get-OptionalPropertyValue -InputObject $params -PropertyNames @('workloadIdentityFederationSubject'))
  $spAppId = [string](Get-OptionalPropertyValue -InputObject $params -PropertyNames @('serviceprincipalid', 'servicePrincipalId', 'servicePrincipalID'))
  $epTenant = [string](Get-OptionalPropertyValue -InputObject $params -PropertyNames @('tenantid', 'tenantId'))
  $epScope = [string](Get-OptionalPropertyValue -InputObject $params -PropertyNames @('scope'))

  $data = Get-OptionalPropertyValue -InputObject $ServiceConnection -PropertyNames @('data')
  $epSubscriptionId = [string](Get-OptionalPropertyValue -InputObject $data -PropertyNames @('subscriptionId'))
  if ([string]::IsNullOrWhiteSpace($epScope)) {
    $epScope = [string](Get-OptionalPropertyValue -InputObject $data -PropertyNames @('scope'))
  }

  if ([string]::IsNullOrWhiteSpace($issuer) -or [string]::IsNullOrWhiteSpace($subject)) {
    throw "wif.reusedEndpointMissingFederation: Reused service connection '$scName' is missing workloadIdentityFederationIssuer or workloadIdentityFederationSubject."
  }
  if ([string]::IsNullOrWhiteSpace($spAppId)) {
    throw "wif.reusedEndpointMissingIdentity: Reused service connection '$scName' does not reference an existing Entra application (serviceprincipalid). Refusing to mutate an unowned endpoint."
  }
  if ([string]::IsNullOrWhiteSpace($epTenant) -or $epTenant -ine $ExpectedTenantId) {
    throw "wif.reusedEndpointTenantMismatch: Reused service connection '$scName' targets tenant '$epTenant', expected '$ExpectedTenantId'."
  }
  if ([string]::IsNullOrWhiteSpace($epSubscriptionId) -or $epSubscriptionId -ine $ExpectedSubscriptionId) {
    throw "wif.reusedEndpointSubscriptionMismatch: Reused service connection '$scName' targets subscription '$epSubscriptionId', expected '$ExpectedSubscriptionId'."
  }
  if ([string]::IsNullOrWhiteSpace($epScope) -or $epScope -ine $ExpectedScope) {
    throw "wif.reusedEndpointScopeMismatch: Reused service connection '$scName' targets scope '$epScope', expected explicit resource-group scope '$ExpectedScope'."
  }

  $projectEncoded = [System.Uri]::EscapeDataString($Project)
  $permissionsUri = "https://dev.azure.com/$Organization/$projectEncoded/_apis/pipelines/pipelinePermissions/endpoint/$($scId)?api-version=7.1-preview.1"
  $permResponse = Invoke-AdoRestMethod -Method GET -Uri $permissionsUri -TenantId $TenantId
  if ($null -eq $permResponse -or
      -not $permResponse.PSObject.Properties['StatusCode'] -or
      [int]$permResponse.StatusCode -lt 200 -or
      [int]$permResponse.StatusCode -ge 300) {
    $statusCodeVal = if ($permResponse -and $permResponse.PSObject.Properties['StatusCode']) { $permResponse.StatusCode } else { 'none' }
    throw "wif.reusedEndpointPermissionsHttpError: Reading pipeline permissions for reused service connection '$scName' failed with HTTP status $statusCodeVal."
  }
  if ([string]::IsNullOrWhiteSpace($permResponse.Content)) {
    throw "wif.reusedEndpointPermissionsEmpty: Pipeline permissions response for reused service connection '$scName' was empty."
  }
  try {
    $permPayload = $permResponse.Content | ConvertFrom-Json -ErrorAction Stop
  }
  catch {
    throw "wif.reusedEndpointPermissionsMalformed: Pipeline permissions response for reused service connection '$scName' was not valid JSON: $($_.Exception.Message)"
  }
  if ($null -eq $permPayload -or
      -not $permPayload.PSObject.Properties['allPipelines'] -or
      $null -eq $permPayload.allPipelines -or
      -not $permPayload.allPipelines.PSObject.Properties['authorized'] -or
      $permPayload.allPipelines.authorized -isnot [bool]) {
    throw "wif.reusedEndpointPermissionsMalformed: Pipeline permissions payload for reused service connection '$scName' is missing boolean allPipelines.authorized."
  }

  if ($permPayload.allPipelines.authorized) {
    throw "wif.reusedEndpointAllPipelines: Reused service connection '$scName' authorizes all project pipelines (allPipelines=true). Refusing to mutate an unowned endpoint."
  }
  if ($AllowedPipelineId -le 0) {
    throw "wif.reusedEndpointPipelineUnresolved: Reused service connection '$scName' requires a positive resolved pipeline ID before any mutation (got '$AllowedPipelineId')."
  }

  $activePipelines = @()
  if ($permPayload.PSObject.Properties['pipelines'] -and $permPayload.pipelines) {
    $activePipelines = @($permPayload.pipelines | Where-Object {
        ConvertTo-BoolOrDefault -Value ([string]$_.authorized) -Default $false
      })
  }
  $otherPipelines = @($activePipelines | Where-Object { [int]$_.id -ne $AllowedPipelineId })
  if ($otherPipelines.Count -gt 0) {
    $otherIds = ($otherPipelines | ForEach-Object { [string]$_.id }) -join ', '
    throw "wif.reusedEndpointSharedEntitlement: Reused service connection '$scName' already authorizes other pipeline(s) [$otherIds]. Refusing to reuse or mutate a shared endpoint."
  }
  $targetAuthorized = @($activePipelines | Where-Object { [int]$_.id -eq $AllowedPipelineId })
  if ($targetAuthorized.Count -ne 1) {
    throw "wif.reusedEndpointPipelineNotAuthorized: Reused service connection '$scName' does not explicitly authorize resolved pipeline '$AllowedPipelineId'. Authorize pipeline '$AllowedPipelineId' before continuing."
  }

  return [pscustomobject]@{
    ServiceConnectionId = $scId
    ServicePrincipalId  = $spAppId
    Issuer              = $issuer
    Subject             = $subject
    TenantId            = $epTenant
    SubscriptionId      = $epSubscriptionId
    Scope               = $epScope
  }
}

function Assert-WorkloadPrivilegeGrantGate {
  param(
    [Parameter(Mandatory = $true)]
    [string]$PrivilegeName,

    [Parameter(Mandatory = $true)]
    [string]$PrincipalObjectId,

    [Parameter(Mandatory = $true)]
    [bool]$AlreadyAssigned,

    [Parameter(Mandatory = $true)]
    [bool]$SkipGraphGrantChanges,

    [Parameter(Mandatory = $true)]
    [bool]$ApproveGraphGrantChanges
  )

  if ($AlreadyAssigned) {
    return 'AlreadyAssigned'
  }
  if ($SkipGraphGrantChanges) {
    throw "consent.grantChangesRequiredWhileSkipped: Narrow lab mode (-SkipGraphGrantChanges) cannot proceed because $PrivilegeName is missing on workload identity '$PrincipalObjectId'."
  }
  if (-not $ApproveGraphGrantChanges) {
    throw ("consent.explicitApprovalRequired: Assigning $PrivilegeName to workload identity '$PrincipalObjectId' " +
      "requires the #36 tenant-owned setup client and explicit consent review, or explicit -ApproveGraphGrantChanges / APPROVE_GRAPH_GRANT_CHANGES=true.")
  }
  return 'ApplyApprovedGrantChanges'
}

function Test-AzureRoleAssignment {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Scope,

    [Parameter(Mandatory = $true)]
    [string]$PrincipalObjectId,

    [Parameter(Mandatory = $true)]
    [string]$RoleDefinitionGuid,

    [Parameter(Mandatory = $true)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false)]
    [ValidateSet('ServicePrincipal', 'User', 'Group')]
    [string]$PrincipalType = 'ServicePrincipal'
  )

  $roleDefinitionId = if ($Scope -like '/providers/Microsoft.Management/managementGroups/*') {
    "/providers/Microsoft.Authorization/roleDefinitions/$RoleDefinitionGuid"
  }
  else {
    "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleDefinitions/$RoleDefinitionGuid"
  }

  $existingPath = "$Scope/providers/Microsoft.Authorization/roleAssignments?`$filter=atScope()&api-version=2022-04-01"
  $existingResponse = Invoke-AzRestMethod -Method GET -Path $existingPath
  if ($null -eq $existingResponse -or [int]$existingResponse.StatusCode -ne 200) {
    $readCode = if ($existingResponse -and $existingResponse.PSObject.Properties['StatusCode']) { $existingResponse.StatusCode } else { 'none' }
    throw "rbac.roleAssignmentReadFailed: Reading role assignments at scope '$Scope' failed with HTTP status $readCode. Refusing to PUT without read verification."
  }
  if ([string]::IsNullOrWhiteSpace($existingResponse.Content)) {
    throw "rbac.roleAssignmentReadEmpty: Reading role assignments at scope '$Scope' returned an empty response body."
  }
  $existingPayload = ConvertFrom-Json -InputObject $existingResponse.Content -NoEnumerate -ErrorAction Stop
  $existingAssignments = @(Get-CompleteInventory -Payload $existingPayload -Operation 'rbac.roleAssignmentReadMalformed')
  $existingMatch = $false
  foreach ($assignment in $existingAssignments) {
    if (-not $assignment.properties.principalId -or -not $assignment.properties.roleDefinitionId) {
      throw 'rbac.roleAssignmentReadMalformed: An assignment is missing its principal or role definition ID.'
    }
    if ($assignment.properties.principalId -eq $PrincipalObjectId -and
        $assignment.properties.roleDefinitionId.Split('/')[-1] -eq $RoleDefinitionGuid) {
      $existingMatch = $true
    }
  }
  if ($existingMatch) {
    return $null
  }

  $assignmentName = [guid]::NewGuid().ToString()
  $createPath = "$Scope/providers/Microsoft.Authorization/roleAssignments/${assignmentName}?api-version=2022-04-01"
  $body = @{
    properties = @{
      roleDefinitionId = $roleDefinitionId
      principalId      = $PrincipalObjectId
      principalType    = $PrincipalType
    }
  } | ConvertTo-Json -Depth 10

  $createResponse = Invoke-AzRestMethod -Method PUT -Path $createPath -Payload $body
  if ($createResponse.StatusCode -in @(200, 201)) {
    $payload = $createResponse.Content | ConvertFrom-Json
    $assignmentId = [string](Get-OptionalPropertyValue -InputObject $payload -PropertyNames 'id')
    if ($assignmentId -ieq ($createPath -split '\?', 2)[0]) {
      return $assignmentId
    }
    throw "receipt.unknownCreation: Azure RBAC returned no matching assignment ID for '$createPath'."
  }

  if ($createResponse.StatusCode -eq 409 -and $createResponse.Content -match '"code"\s*:\s*"RoleAssignmentExists"') {
    return $null
  }

  throw "Role assignment failed for role '$RoleDefinitionGuid' at scope '$Scope'. HTTP $($createResponse.StatusCode): $($createResponse.Content)"
}

function Push-RepositoryFiles {
  param(
    [Parameter(Mandatory = $true)]
    [string]$RepositoryUrl,

    [Parameter(Mandatory = $true)]
    [string]$Branch,

    [Parameter(Mandatory = $true)]
    [string]$BearerToken,

    [Parameter(Mandatory = $true)]
    [object[]]$Files
  )

  $tempPath = Join-Path -Path ([IO.Path]::GetTempPath()) -ChildPath ("maester-ado-{0}" -f ([guid]::NewGuid().ToString('N')))
  New-Item -Path $tempPath -ItemType Directory -Force | Out-Null

  $header = "http.extraheader=AUTHORIZATION: bearer $BearerToken"

  try {
    & git -c $header clone $RepositoryUrl $tempPath | Out-Null
    if ($LASTEXITCODE -ne 0) {
      throw "git clone failed for '$RepositoryUrl'."
    }

    & git -C $tempPath checkout -B $Branch | Out-Null
    if ($LASTEXITCODE -ne 0) {
      throw "git checkout -B $Branch failed."
    }

    foreach ($file in $Files) {
      $targetPath = Join-Path -Path $tempPath -ChildPath $file.Path
      $targetDir = Split-Path -Path $targetPath -Parent
      if (-not (Test-Path -Path $targetDir)) {
        New-Item -Path $targetDir -ItemType Directory -Force | Out-Null
      }

      if ($file.PSObject.Properties['Bytes'] -and $null -ne $file.Bytes) {
        [IO.File]::WriteAllBytes($targetPath, [byte[]]$file.Bytes)
      }
      else {
        [IO.File]::WriteAllText($targetPath, [string]$file.Content, [System.Text.UTF8Encoding]::new($false))
      }
    }

    & git -C $tempPath -c core.autocrlf=false add --all | Out-Null
    if ($LASTEXITCODE -ne 0) {
      throw 'git add failed.'
    }

    $statusOutput = & git -C $tempPath status --porcelain
    if ($LASTEXITCODE -ne 0) {
      throw 'git status failed.'
    }

    if (-not $statusOutput) {
      $commitSha = ((& git -C $tempPath rev-parse HEAD) -join '').Trim()
      if ($LASTEXITCODE -ne 0) {
        throw 'git rev-parse HEAD failed.'
      }
      return [pscustomobject]@{
        Pushed     = $false
        Changed    = $false
        Branch     = $Branch
        Repository = $RepositoryUrl
        CommitSha  = $commitSha
      }
    }

    & git -C $tempPath -c user.name='maester-setup' -c user.email='maester-setup@local' commit -m 'chore: bootstrap maester pipeline files' | Out-Null
    if ($LASTEXITCODE -ne 0) {
      throw 'git commit failed.'
    }

    & git -C $tempPath -c $header push origin $Branch | Out-Null
    if ($LASTEXITCODE -ne 0) {
      throw "git push origin $Branch failed."
    }

    $commitSha = ((& git -C $tempPath rev-parse HEAD) -join '').Trim()
    if ($LASTEXITCODE -ne 0) {
      throw 'git rev-parse HEAD failed.'
    }

    return [pscustomobject]@{
      Pushed     = $true
      Changed    = $true
      Branch     = $Branch
      Repository = $RepositoryUrl
      CommitSha  = $commitSha
    }
  }
  finally {
    if (Test-Path -Path $tempPath) {
      Remove-DirectoryQuiet -Path $tempPath
    }
  }
}

function Remove-DirectoryQuiet {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Path
  )

  if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
    return
  }

  try {
    [System.IO.Directory]::Delete($Path, $true)
    return
  }
  catch {
    $previousProgressPreference = $ProgressPreference
    try {
      $ProgressPreference = 'SilentlyContinue'
      Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }
    finally {
      $ProgressPreference = $previousProgressPreference
    }
  }
}

function Get-EmptyAdoRepositoryCandidate {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Organization,

    [Parameter(Mandatory = $true)]
    [string]$Project,

    [Parameter(Mandatory = $false)]
    [string]$RequestedRepositoryName
  )

  $projectEncoded = [System.Uri]::EscapeDataString($Project)
  $repositoriesUri = "https://dev.azure.com/$Organization/$projectEncoded/_apis/git/repositories?api-version=7.1-preview.1"
  $repositoriesResponse = Invoke-ADOPSRestMethod -Method GET -Uri $repositoriesUri
  $repositories = @($repositoriesResponse.value)
  if ($repositories.Count -eq 0) {
    return $null
  }

  $priorityNames = @()
  if (-not [string]::IsNullOrWhiteSpace($Project)) {
    $priorityNames += $Project
  }
  if (-not [string]::IsNullOrWhiteSpace($RequestedRepositoryName) -and $RequestedRepositoryName -ine $Project) {
    $priorityNames += $RequestedRepositoryName
  }

  foreach ($priorityName in $priorityNames) {
    $preferredEmptyRepository = @($repositories | Where-Object {
        ([string](Get-OptionalPropertyValue -InputObject $_ -PropertyNames @('name')) -ieq $priorityName) -and
        [string]::IsNullOrWhiteSpace([string](Get-OptionalPropertyValue -InputObject $_ -PropertyNames @('defaultBranch')))
      }) | Select-Object -First 1
    if ($preferredEmptyRepository) {
      return $preferredEmptyRepository
    }
  }

  return @($repositories | Where-Object {
      [string]::IsNullOrWhiteSpace([string](Get-OptionalPropertyValue -InputObject $_ -PropertyNames @('defaultBranch')))
    } | Select-Object -First 1)
}

$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $projectRoot

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-SetupHelpers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'AdoConsentGate.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'AdoOwnershipGuard.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Maester.AssessmentEvidence.psm1') -Force
Import-Module Az.Accounts -Force

$adopsInstallMessage = "PowerShell module 'ADOPS' is required to configure Azure DevOps. Install now to continue postprovision setup."
if (-not (Test-ModuleAvailable -ModuleName 'ADOPS' -InstallMessage $adopsInstallMessage)) {
  throw "PowerShell module 'ADOPS' is required for postprovision setup. Install it with: Install-Module ADOPS -Scope CurrentUser -Force -AllowClobber"
}

$envLines = @{}
try {
  $initialEnvArgs = @('env', 'get-values', '--output', 'json')
  if ($EnvironmentName) { $initialEnvArgs += @('-e', $EnvironmentName) }
  $envLines = (& azd @initialEnvArgs 2>$null | ConvertFrom-Json -AsHashtable)
}
catch {
  $envLines = @{}
}

if (-not $SubscriptionId) {
  $SubscriptionId = if ($env:AZURE_SUBSCRIPTION_ID) { $env:AZURE_SUBSCRIPTION_ID } else { Get-EnvValue -Lines $envLines -Name 'AZURE_SUBSCRIPTION_ID' }
}
if (-not $TenantId) {
  $TenantId = if ($env:AZURE_TENANT_ID) { $env:AZURE_TENANT_ID } else { Get-EnvValue -Lines $envLines -Name 'AZURE_TENANT_ID' }
}
if (-not $EnvironmentName) {
  $EnvironmentName = if ($env:AZURE_ENV_NAME) { $env:AZURE_ENV_NAME } else { Get-EnvValue -Lines $envLines -Name 'AZURE_ENV_NAME' }
  if ([string]::IsNullOrWhiteSpace($EnvironmentName)) {
    $EnvironmentName = 'dev'
  }
}
if (-not $ResourceGroupName) {
  $ResourceGroupName = if ($env:AZURE_RESOURCE_GROUP) { $env:AZURE_RESOURCE_GROUP } else { Get-EnvValue -Lines $envLines -Name 'AZURE_RESOURCE_GROUP' }
  if ([string]::IsNullOrWhiteSpace($ResourceGroupName)) {
    $ResourceGroupName = "rg-$EnvironmentName"
  }
}
if (-not $PSBoundParameters.ContainsKey('PermissionProfile')) {
  $permissionProfileValue = if ($env:PERMISSION_PROFILE) { $env:PERMISSION_PROFILE } else { Get-EnvValue -Lines $envLines -Name 'PERMISSION_PROFILE' }
  if (-not [string]::IsNullOrWhiteSpace($permissionProfileValue)) {
    $PermissionProfile = $permissionProfileValue
  }
}

if (-not $PSBoundParameters.ContainsKey('IncludeExchange')) {
  $includeExchangeValue = if ($env:INCLUDE_EXCHANGE) { $env:INCLUDE_EXCHANGE } else { Get-EnvValue -Lines $envLines -Name 'INCLUDE_EXCHANGE' }
  $IncludeExchange = ConvertTo-BoolOrDefault -Value $includeExchangeValue -Default $false
}
if (-not $PSBoundParameters.ContainsKey('IncludeTeams')) {
  $includeTeamsValue = if ($env:INCLUDE_TEAMS) { $env:INCLUDE_TEAMS } else { Get-EnvValue -Lines $envLines -Name 'INCLUDE_TEAMS' }
  $IncludeTeams = ConvertTo-BoolOrDefault -Value $includeTeamsValue -Default $false
}
if (-not $PSBoundParameters.ContainsKey('IncludeAzure')) {
  $includeAzureValue = if ($env:INCLUDE_AZURE) { $env:INCLUDE_AZURE } else { Get-EnvValue -Lines $envLines -Name 'INCLUDE_AZURE' }
  $IncludeAzure = ConvertTo-BoolOrDefault -Value $includeAzureValue -Default $false
}

if (-not $PSBoundParameters.ContainsKey('AzureScopes')) {
  $rawScopes = if ($env:AZURE_RBAC_SCOPES) { $env:AZURE_RBAC_SCOPES } else { Get-EnvValue -Lines $envLines -Name 'AZURE_RBAC_SCOPES' }
  if ($rawScopes) {
    $AzureScopes = @($rawScopes -split ';' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  }
}
if ($IncludeAzure -and (-not $AzureScopes -or $AzureScopes.Count -eq 0)) {
  $AzureScopes = @("/subscriptions/$SubscriptionId")
}

if (-not $SecurityGroupObjectId) {
  if ($env:SECURITY_GROUP_OBJECT_ID) {
    $SecurityGroupObjectId = $env:SECURITY_GROUP_OBJECT_ID
  }
  elseif ($env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID) {
    $SecurityGroupObjectId = $env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID
  }
  else {
    $SecurityGroupObjectId = Get-EnvValue -Lines $envLines -Name 'SECURITY_GROUP_OBJECT_ID'
    if (-not $SecurityGroupObjectId) {
      $SecurityGroupObjectId = Get-EnvValue -Lines $envLines -Name 'EASY_AUTH_SECURITY_GROUP_OBJECT_ID'
    }
  }
}
if (-not $SecurityGroupDisplayName) {
  if ($env:SECURITY_GROUP_DISPLAY_NAME) {
    $SecurityGroupDisplayName = $env:SECURITY_GROUP_DISPLAY_NAME
  }
  else {
    $SecurityGroupDisplayName = Get-EnvValue -Lines $envLines -Name 'SECURITY_GROUP_DISPLAY_NAME'
  }
}

if (-not $AdoOrganization) {
  $AdoOrganization = if ($env:AZDO_ORGANIZATION) { $env:AZDO_ORGANIZATION } else { Get-EnvValue -Lines $envLines -Name 'AZDO_ORGANIZATION' }
}
if (-not $AdoProject) {
  $AdoProject = if ($env:AZDO_PROJECT) { $env:AZDO_PROJECT } else { Get-EnvValue -Lines $envLines -Name 'AZDO_PROJECT' }
}
if (-not $AdoRepositoryName) {
  $AdoRepositoryName = if ($env:AZDO_REPOSITORY) { $env:AZDO_REPOSITORY } else { Get-EnvValue -Lines $envLines -Name 'AZDO_REPOSITORY' }
}
if (-not $AdoPipelineName) {
  $AdoPipelineName = if ($env:AZDO_PIPELINE_NAME) { $env:AZDO_PIPELINE_NAME } else { Get-EnvValue -Lines $envLines -Name 'AZDO_PIPELINE_NAME' }
}
if (-not $AdoServiceConnectionName) {
  $AdoServiceConnectionName = if ($env:AZDO_SERVICE_CONNECTION_NAME) { $env:AZDO_SERVICE_CONNECTION_NAME } else { Get-EnvValue -Lines $envLines -Name 'AZDO_SERVICE_CONNECTION_NAME' }
}
if (-not $PipelineYamlPath) {
  $PipelineYamlPath = if ($env:AZDO_PIPELINE_YAML_PATH) { $env:AZDO_PIPELINE_YAML_PATH } else { Get-EnvValue -Lines $envLines -Name 'AZDO_PIPELINE_YAML_PATH' }
}
if (-not $DefaultBranch) {
  $DefaultBranch = if ($env:AZDO_DEFAULT_BRANCH) { $env:AZDO_DEFAULT_BRANCH } else { Get-EnvValue -Lines $envLines -Name 'AZDO_DEFAULT_BRANCH' }
}
if (-not $ScheduleCron) {
  $ScheduleCron = if ($env:AZDO_SCHEDULE_CRON) { $env:AZDO_SCHEDULE_CRON } else { Get-EnvValue -Lines $envLines -Name 'AZDO_SCHEDULE_CRON' }
}

if (-not $PSBoundParameters.ContainsKey('CreateRepositoryIfMissing')) {
  $createRepoIfMissingValue = if ($env:AZDO_CREATE_REPO_IF_MISSING) { $env:AZDO_CREATE_REPO_IF_MISSING } else { Get-EnvValue -Lines $envLines -Name 'AZDO_CREATE_REPO_IF_MISSING' }
  $CreateRepositoryIfMissing = ConvertTo-BoolOrDefault -Value $createRepoIfMissingValue -Default $true
}
if (-not $PSBoundParameters.ContainsKey('PushPipelineFiles')) {
  $pushPipelineFilesValue = if ($env:AZDO_PUSH_PIPELINE_FILES) { $env:AZDO_PUSH_PIPELINE_FILES } else { Get-EnvValue -Lines $envLines -Name 'AZDO_PUSH_PIPELINE_FILES' }
  $PushPipelineFiles = ConvertTo-BoolOrDefault -Value $pushPipelineFilesValue -Default $true
}
if (-not $PSBoundParameters.ContainsKey('ValidatePipelineRun')) {
  $validatePipelineRunValue = if ($env:AZDO_VALIDATE_PIPELINE_RUN) { $env:AZDO_VALIDATE_PIPELINE_RUN } else { Get-EnvValue -Lines $envLines -Name 'AZDO_VALIDATE_PIPELINE_RUN' }
  $ValidatePipelineRun = ConvertTo-BoolOrDefault -Value $validatePipelineRunValue -Default $true
}
if (-not $PSBoundParameters.ContainsKey('FailOnTestFailures')) {
  # Always default to $false; do not persist across deployments since the old default was $true
  # and stored env values of 'true' would otherwise propagate indefinitely, causing pipeline failures.
  $FailOnTestFailures = $false
}
if (-not $PSBoundParameters.ContainsKey('MailRecipient')) {
  $MailRecipient = if ($env:MAIL_RECIPIENT) { $env:MAIL_RECIPIENT } else { Get-EnvValue -Lines $envLines -Name 'MAIL_RECIPIENT' }
}
if (-not $PSBoundParameters.ContainsKey('MailSender')) {
  $MailSender = if ($env:MAIL_SENDER) { $env:MAIL_SENDER } else { Get-EnvValue -Lines $envLines -Name 'MAIL_SENDER' }
}
if (-not $PSBoundParameters.ContainsKey('ApproveGraphGrantChanges')) {
  $approveGraphValue = if ($env:APPROVE_GRAPH_GRANT_CHANGES) { $env:APPROVE_GRAPH_GRANT_CHANGES } else { Get-EnvValue -Lines $envLines -Name 'APPROVE_GRAPH_GRANT_CHANGES' }
  $ApproveGraphGrantChanges = ConvertTo-BoolOrDefault -Value $approveGraphValue -Default $false
}
if (-not $PSBoundParameters.ContainsKey('ApproveMailSendGrant')) {
  $approveMailValue = if ($env:APPROVE_MAIL_SEND_GRANT) { $env:APPROVE_MAIL_SEND_GRANT } else { Get-EnvValue -Lines $envLines -Name 'APPROVE_MAIL_SEND_GRANT' }
  $ApproveMailSendGrant = ConvertTo-BoolOrDefault -Value $approveMailValue -Default $false
}
if (-not $PSBoundParameters.ContainsKey('SkipGraphGrantChanges')) {
  $skipGraphValue = if ($env:SKIP_GRAPH_GRANT_CHANGES) { $env:SKIP_GRAPH_GRANT_CHANGES } else { Get-EnvValue -Lines $envLines -Name 'SKIP_GRAPH_GRANT_CHANGES' }
  $SkipGraphGrantChanges = ConvertTo-BoolOrDefault -Value $skipGraphValue -Default $false
}

$mailConfig = Assert-MaesterMailConfiguration `
  -MailRecipient ([string]$MailRecipient) `
  -MailSender ([string]$MailSender) `
  -ApproveMailSendGrant ([bool]$ApproveMailSendGrant)

if (-not $PushPipelineFiles -and $ValidatePipelineRun) {
  throw 'ValidatePipelineRun=true requires PushPipelineFiles=true so setup can bind validation to the exact generated commit SHA.'
}

$SubscriptionId = Test-RequiredValue -Value $SubscriptionId -Name 'SubscriptionId'
$AdoOrganization = Test-RequiredValue -Value $AdoOrganization -Name 'AdoOrganization'
$AdoProject = Test-RequiredValue -Value $AdoProject -Name 'AdoProject'
$AdoRepositoryName = Test-RequiredValue -Value $AdoRepositoryName -Name 'AdoRepositoryName'
$AdoPipelineName = Test-RequiredValue -Value $AdoPipelineName -Name 'AdoPipelineName'
$AdoServiceConnectionName = Test-RequiredValue -Value $AdoServiceConnectionName -Name 'AdoServiceConnectionName'
if ([string]::IsNullOrWhiteSpace($PipelineYamlPath)) {
  $PipelineYamlPath = '/azure-pipelines.yml'
}
if ([string]::IsNullOrWhiteSpace($DefaultBranch)) {
  $DefaultBranch = 'main'
}
if ([string]::IsNullOrWhiteSpace($ScheduleCron)) {
  $ScheduleCron = '0 0 * * 0'
}

$existingContext = Get-AzContext -ErrorAction SilentlyContinue
$requiresLogin = $true
if ($existingContext -and $existingContext.Subscription -and $existingContext.Subscription.Id -eq $SubscriptionId) {
  if (-not $TenantId -or ($existingContext.Tenant -and $existingContext.Tenant.Id -eq $TenantId)) {
    $requiresLogin = $false
  }
}

$managementToken = Get-AzCliAccessToken `
  -Resource 'https://management.azure.com/' `
  -TenantId $TenantId `
  -SubscriptionId $SubscriptionId
if (-not [string]::IsNullOrWhiteSpace($managementToken)) {
  # Refresh Az PowerShell from the target Azure CLI session so an expired
  # cached Az context cannot block post-provision setup.
  $accountId = (& az account show --subscription $SubscriptionId --query user.name -o tsv 2>$null)
  if ([string]::IsNullOrWhiteSpace($accountId)) {
    $accountId = 'azure-cli'
  }

  Connect-AzAccount `
    -AccessToken $managementToken `
    -AccountId $accountId `
    -Tenant $TenantId `
    -Subscription $SubscriptionId `
    -SkipContextPopulation | Out-Null
}
elseif ($requiresLogin) {
  $connectParameters = @{ Subscription = $SubscriptionId }
  if ($TenantId) {
    $connectParameters['Tenant'] = $TenantId
  }
  Connect-AzAccount @connectParameters | Out-Null
}

$currentContext = Get-AzContext
if (-not $TenantId -and $currentContext -and $currentContext.Tenant) {
  $TenantId = $currentContext.Tenant.Id
}

$subscriptionName = (Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId).name
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($subscriptionName)) {
  if ($currentContext -and $currentContext.Subscription) {
    $subscriptionName = $currentContext.Subscription.Name
  }
  else {
    throw 'Could not determine subscription name from current Azure context.'
  }
}

. (Join-Path $PSScriptRoot 'Resolve-DeploymentTargets.ps1')
$deploymentValues = Get-MaesterDeploymentValues -EnvironmentName $EnvironmentName -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName
$targets = Resolve-MaesterDeploymentTargets -EnvironmentValues $deploymentValues -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName -EnvironmentName $EnvironmentName -SolutionName 'azure-devops' -GetResource {
  param($path)
  (Invoke-AzRestMethod -Method GET -Path $path).Content | ConvertFrom-Json
}
$envLines = $deploymentValues
$storageResource = $targets.StorageAccount
$webAppResource = $targets.WebApp

Write-Host 'Connecting to Azure DevOps with ADOPS and OAuth token...'
$devOpsToken = Get-AzureDevOpsAccessToken -TenantId $TenantId
Connect-ADOPS -Organization $AdoOrganization -OAuthToken $devOpsToken -SkipVerification | Out-Null

$projectInfo = Get-ADOPSProject -Name $AdoProject -Organization $AdoOrganization
if (-not $projectInfo) {
  throw "Azure DevOps project '$AdoProject' was not found in organization '$AdoOrganization'."
}
$projectVisibility = [string](Get-OptionalPropertyValue -InputObject $projectInfo -PropertyNames @('visibility'))
if ([string]::IsNullOrWhiteSpace($projectVisibility)) {
  $projectEncodedCheck = [System.Uri]::EscapeDataString($AdoProject)
  $projectDetailsResponse = Invoke-AdoRestMethod -Method GET -Uri "https://dev.azure.com/$AdoOrganization/_apis/projects/$($projectEncodedCheck)?api-version=7.1" -TenantId $TenantId
  if (-not [string]::IsNullOrWhiteSpace($projectDetailsResponse.Content)) {
    $projectDetailsObj = $projectDetailsResponse.Content | ConvertFrom-Json
    $projectVisibility = [string](Get-OptionalPropertyValue -InputObject $projectDetailsObj -PropertyNames @('visibility'))
  }
}
if ($projectVisibility -ine 'private') {
  throw "Azure DevOps project '$AdoProject' has visibility '$projectVisibility'. Maester assessment reports and artifacts must only be published to a private Azure DevOps project."
}

$projectId = [string](Get-OptionalPropertyValue -InputObject $projectInfo -PropertyNames @('id'))
if (-not [guid]::TryParse($projectId, [ref][guid]::Empty) -or [guid]$projectId -eq [guid]::Empty) {
  throw "Could not determine project id for Azure DevOps project '$AdoProject'."
}
$ownershipTarget = "$AdoOrganization/$projectId"
$priorOwnership = Resolve-AdoCleanupOwnershipFilter -EnvironmentValues $deploymentValues
if ($priorOwnership.DeleteRepository -or $priorOwnership.DeletePipeline -or $priorOwnership.DeleteServiceConnection) {
  $storedTarget = Get-AdoOwnershipTarget -EnvironmentValues $deploymentValues
  $expectedTarget = if ($deploymentValues['AZDO_OWNERSHIP_TARGET']) { $ownershipTarget } else { "$AdoOrganization/$AdoProject" }
  if ($storedTarget -ine $expectedTarget) {
    throw 'ownership.adoTargetChanged: Existing Azure DevOps creation receipts belong to a different or unverified project. Keep this environment on its original target.'
  }
}

$previousPipelineId = Get-EnvValue -Lines $envLines -Name 'AZDO_PIPELINE_ID'
$previousPipelineCreated = $priorOwnership.DeletePipeline
$ownedPipeline = $null
if ($previousPipelineCreated) {
  $ownedPipeline = Get-ADOPSPipeline -Project $AdoProject -Name $AdoPipelineName -Organization $AdoOrganization -ErrorAction Stop
  $requestedPipelineId = [string](Get-OptionalPropertyValue -InputObject $ownedPipeline -PropertyNames 'id')
  if ($requestedPipelineId -ne $previousPipelineId) {
    throw "ownership.adoPipelineTargetChanged: Pipeline '$AdoPipelineName' does not resolve to the recorded pipeline '$previousPipelineId'. Keep this environment on its original pipeline."
  }
}

# Preflight any existing/reused WIF service connection BEFORE any ADO/Entra writes (including repository creation).
# Failed endpoint lookup MUST NEVER imply absence.
$previousServiceConnectionId = Get-EnvValue -Lines $envLines -Name 'AZDO_SERVICE_CONNECTION_ID'
$previousServiceConnectionCreated = ConvertTo-BoolOrDefault `
  -Value (Get-EnvValue -Lines $envLines -Name 'AZDO_SERVICE_CONNECTION_CREATED') `
  -Default $false
$serviceConnectionCreatedNow = $false
$serviceConnection = $null
$projectEncodedForEndpoint = [System.Uri]::EscapeDataString($AdoProject)
$endpointLookupUri = "https://dev.azure.com/$AdoOrganization/$projectEncodedForEndpoint/_apis/serviceendpoint/endpoints?endpointNames=$([System.Uri]::EscapeDataString($AdoServiceConnectionName))&includeFailed=true&api-version=7.1"
$endpointLookupResponse = Invoke-AdoRestMethod -Method GET -Uri $endpointLookupUri -TenantId $TenantId
$lookupStatus = Get-OptionalPropertyValue -InputObject $endpointLookupResponse -PropertyNames 'StatusCode'
if ($lookupStatus -ne 200) {
  throw "wif.endpointLookupFailed: Failed to query Azure DevOps service connection '$AdoServiceConnectionName' (HTTP status $lookupStatus). Refusing to assume absence."
}
$endpointHeaders = Get-OptionalPropertyValue -InputObject $endpointLookupResponse -PropertyNames 'Headers'
if ($endpointHeaders -and $endpointHeaders['x-ms-continuationtoken']) {
  throw 'wif.endpointLookupMalformed: Service connection inventory is incomplete.'
}
try {
  $endpointLookupPayload = ConvertFrom-Json -InputObject $endpointLookupResponse.Content -NoEnumerate -ErrorAction Stop
}
catch {
  throw "wif.endpointLookupMalformed: Service connection lookup for '$AdoServiceConnectionName' returned malformed JSON: $($_.Exception.Message)"
}
$endpointInventory = @(Get-CompleteInventory -Payload $endpointLookupPayload -Operation 'wif.endpointLookupMalformed')
if ($endpointLookupPayload.PSObject.Properties['count'] -and
    (($endpointLookupPayload.count -isnot [long] -and $endpointLookupPayload.count -isnot [int]) -or
      $endpointLookupPayload.count -ne $endpointInventory.Count)) {
  throw 'wif.endpointLookupMalformed: Service connection inventory count disagrees with the returned array.'
}
$endpointMatches = @(foreach ($endpoint in $endpointInventory) {
    $endpointId = [string](Get-OptionalPropertyValue -InputObject $endpoint -PropertyNames 'id')
    $endpointName = Get-OptionalPropertyValue -InputObject $endpoint -PropertyNames 'name'
    $parsedEndpointId = [guid]::Empty
    if ($endpointName -isnot [string] -or [string]::IsNullOrWhiteSpace($endpointName) -or
        -not [guid]::TryParse($endpointId, [ref]$parsedEndpointId) -or $parsedEndpointId -eq [guid]::Empty) {
      throw 'wif.endpointLookupMalformed: Service connection inventory contains an invalid endpoint ID or name.'
    }
    if ($endpointName -ieq $AdoServiceConnectionName) { $endpoint }
  })
if ($endpointMatches.Count -gt 1) {
  throw "wif.endpointLookupAmbiguous: Multiple Azure DevOps service connections matched '$AdoServiceConnectionName'."
}
if ($endpointMatches.Count -eq 1) {
  $serviceConnection = $endpointMatches[0]
}

$serviceConnectionScope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName"
if ($serviceConnection) {
  $preflightScId = [string](Get-OptionalPropertyValue -InputObject $serviceConnection -PropertyNames @('id'))
  if ([string]::IsNullOrWhiteSpace($preflightScId)) {
    throw "Could not determine service connection id for '$AdoServiceConnectionName'."
  }
  $preflightScOwned = Resolve-AdoResourceOwnership `
    -PreviouslyCreatedByEnvironment $previousServiceConnectionCreated `
    -PreviousResourceId $previousServiceConnectionId `
    -CurrentResourceId $preflightScId `
    -CreatedNow $false
  if (-not $preflightScOwned) {
    $existingNamedPipeline = Get-ADOPSPipeline -Project $AdoProject -Name $AdoPipelineName -Organization $AdoOrganization -ErrorAction Stop
    $existingNamedPipelineId = 0
    if ($existingNamedPipeline -and $existingNamedPipeline.id) {
      [void][int]::TryParse([string]$existingNamedPipeline.id, [ref]$existingNamedPipelineId)
    }
    $null = Assert-ReusedAdoServiceConnectionBoundary `
      -ServiceConnection $serviceConnection `
      -Organization $AdoOrganization `
      -Project $AdoProject `
      -ExpectedTenantId $TenantId `
      -ExpectedSubscriptionId $SubscriptionId `
      -ExpectedScope $serviceConnectionScope `
      -AllowedPipelineId $existingNamedPipelineId `
      -TenantId $TenantId
  }
}

Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_OWNERSHIP_TARGET' -Value $ownershipTarget
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_ORGANIZATION' -Value $AdoOrganization
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_PROJECT' -Value $AdoProject
$requestedRepositoryName = $AdoRepositoryName
$previousRepositoryId = Get-EnvValue -Lines $envLines -Name 'AZDO_REPOSITORY_ID'
$previousRepositoryCreated = ConvertTo-BoolOrDefault `
  -Value (Get-EnvValue -Lines $envLines -Name 'AZDO_REPOSITORY_CREATED') `
  -Default $false
$repositoryCreatedNow = $false
$repositoryReusedFallback = $false
$repository = $null
try {
  $repository = Get-ADOPSRepository -Project $AdoProject -Repository $AdoRepositoryName -Organization $AdoOrganization -ErrorAction Stop
}
catch {
  $repository = $null
}

if (-not $repository) {
  if (-not $CreateRepositoryIfMissing) {
    throw "Azure DevOps repository '$AdoRepositoryName' was not found and CreateRepositoryIfMissing=false."
  }

  $emptyRepositoryCandidate = $null
  try {
    $emptyRepositoryCandidate = Get-EmptyAdoRepositoryCandidate -Organization $AdoOrganization -Project $AdoProject -RequestedRepositoryName $requestedRepositoryName
  }
  catch {
    Write-Warning "Could not evaluate existing repositories before creation. Error: $($_.Exception.Message)"
  }

  if ($emptyRepositoryCandidate) {
    $repository = $emptyRepositoryCandidate
    $repositoryReusedFallback = $true
    $candidateName = [string](Get-OptionalPropertyValue -InputObject $repository -PropertyNames @('name'))
    if (-not [string]::IsNullOrWhiteSpace($candidateName)) {
      $AdoRepositoryName = $candidateName
    }
    if ($PushPipelineFiles) {
      throw "ownership.unownedFallbackRepositoryBlocked: Refusing to adopt and push pipeline files to unowned fallback empty repository '$AdoRepositoryName'. Target an environment-owned repository or explicitly configure the repository name."
    }
    Write-Host "Using existing empty Azure DevOps repository '$AdoRepositoryName' instead of creating '$requestedRepositoryName'."
  }
  else {
    Write-Host "Creating Azure DevOps repository '$AdoRepositoryName'..."
    $repository = New-ADOPSRepository -Name $AdoRepositoryName -Project $AdoProject -Organization $AdoOrganization
    $repositoryCreatedNow = $true
    $repositoryCreatedByEnvironment = $true
  }
}

$repositoryId = [string](Get-OptionalPropertyValue -InputObject $repository -PropertyNames @('id'))
$repositoryRemoteUrl = [string](Get-OptionalPropertyValue -InputObject $repository -PropertyNames @('remoteUrl'))
$repositoryWebUrl = [string](Get-OptionalPropertyValue -InputObject $repository -PropertyNames @('webUrl'))
$repositoryUrl = if (-not [string]::IsNullOrWhiteSpace($repositoryRemoteUrl)) { $repositoryRemoteUrl } else { $repositoryWebUrl }
if ([string]::IsNullOrWhiteSpace($repositoryId)) {
  throw "Could not determine repository id for '$AdoRepositoryName'."
}
$repositoryCreatedByEnvironment = Resolve-AdoResourceOwnership `
  -PreviouslyCreatedByEnvironment $previousRepositoryCreated `
  -PreviousResourceId $previousRepositoryId `
  -CurrentResourceId $repositoryId `
  -CreatedNow $repositoryCreatedNow `
  -ReusedFallback $repositoryReusedFallback

Save-AdoResourceOwnership -IdKey 'AZDO_REPOSITORY_ID' -CreatedKey 'AZDO_REPOSITORY_CREATED' -Id $repositoryId -Owned $repositoryCreatedByEnvironment
if ([string]::IsNullOrWhiteSpace($repositoryUrl)) {
  throw "Could not determine clone URL for repository '$AdoRepositoryName'."
}

if (-not $serviceConnection) {
  Write-Host "Creating Azure DevOps service connection '$AdoServiceConnectionName' using workload identity federation..."
  $serviceConnection = New-ADOPSServiceConnection `
    -Organization $AdoOrganization `
    -Project $AdoProject `
    -ConnectionName $AdoServiceConnectionName `
    -TenantId $TenantId `
    -SubscriptionName $subscriptionName `
    -SubscriptionId $SubscriptionId `
    -WorkloadIdentityFederation `
    -CreationMode Manual `
    -AzureScope $serviceConnectionScope `
    -Description "Maester federated identity service connection for environment '$EnvironmentName'"
  $serviceConnectionCreatedNow = $true
}

$serviceConnectionId = [string](Get-OptionalPropertyValue -InputObject $serviceConnection -PropertyNames @('id'))
if ([string]::IsNullOrWhiteSpace($serviceConnectionId)) {
  throw "Could not determine service connection id for '$AdoServiceConnectionName'."
}
$serviceConnectionCreatedByEnvironment = Resolve-AdoResourceOwnership `
  -PreviouslyCreatedByEnvironment $previousServiceConnectionCreated `
  -PreviousResourceId $previousServiceConnectionId `
  -CurrentResourceId $serviceConnectionId `
  -CreatedNow $serviceConnectionCreatedNow

Save-AdoResourceOwnership -IdKey 'AZDO_SERVICE_CONNECTION_ID' -CreatedKey 'AZDO_SERVICE_CONNECTION_CREATED' -Id $serviceConnectionId -Owned $serviceConnectionCreatedByEnvironment

$serviceConnectionAuthorization = Get-OptionalPropertyValue -InputObject $serviceConnection -PropertyNames @('authorization')
$serviceConnectionParameters = Get-OptionalPropertyValue -InputObject $serviceConnectionAuthorization -PropertyNames @('parameters')
$workloadIssuer = [string](Get-OptionalPropertyValue -InputObject $serviceConnectionParameters -PropertyNames @('workloadIdentityFederationIssuer'))
$workloadSubject = [string](Get-OptionalPropertyValue -InputObject $serviceConnectionParameters -PropertyNames @('workloadIdentityFederationSubject'))
if ([string]::IsNullOrWhiteSpace($workloadIssuer) -or [string]::IsNullOrWhiteSpace($workloadSubject)) {
  $parameterKeys = @()
  if ($serviceConnectionParameters) {
    $parameterKeys = @($serviceConnectionParameters.PSObject.Properties.Name)
  }
  $availableKeys = if ($parameterKeys.Count -gt 0) { $parameterKeys -join ', ' } else { '<none>' }
  throw "Service connection '$AdoServiceConnectionName' did not return workload identity issuer/subject values. Available authorization.parameters keys: $availableKeys"
}

$workloadIdentityDisplayName = "sc-app-maester-$($EnvironmentName.ToLower())"
$appRegistrationAppId = [string](Get-OptionalPropertyValue -InputObject $serviceConnectionParameters -PropertyNames @('serviceprincipalid', 'servicePrincipalId', 'servicePrincipalID'))
$aadApplication = $null
if (-not [string]::IsNullOrWhiteSpace($appRegistrationAppId)) {
  try {
    $appByIdResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=appId eq '$appRegistrationAppId'&`$select=id,appId,displayName"
  }
  catch {
    throw 'Could not look up the service connection Entra application by its appId.'
  }
  $appById = Select-UniqueMaesterApplication -Response $appByIdResponse -DisplayName $appRegistrationAppId
  if ($appById) {
    $aadApplication = [pscustomobject]@{
      Id          = $appById.id
      AppId       = $appById.appId
      DisplayName = $appById.displayName
    }
  }
}

if (-not $serviceConnectionCreatedByEnvironment) {
  if (-not $aadApplication) {
    throw "wif.reusedEndpointAppNotFound: Reused service connection '$AdoServiceConnectionName' references Entra appId '$appRegistrationAppId' which was not found. Refusing to create or swap an application on an unowned endpoint."
  }
}
elseif ($aadApplication -and -not [string]::IsNullOrWhiteSpace($aadApplication.DisplayName) -and $aadApplication.DisplayName -ne $workloadIdentityDisplayName) {
  Write-Warning "Service connection currently references app '$($aadApplication.DisplayName)' ($($aadApplication.AppId)). Expected '$workloadIdentityDisplayName'. Using environment-specific app registration instead."
  $aadApplication = $null
}

if (-not $aadApplication) {
  try {
    $displayNameFilterValue = $workloadIdentityDisplayName -replace "'", "''"
    $existingAppsResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=displayName eq '$displayNameFilterValue'&`$select=id,appId,displayName"
  }
  catch {
    throw "Could not look up the Entra application '$workloadIdentityDisplayName' by display name."
  }
  $existingApp = Select-UniqueMaesterApplication -Response $existingAppsResponse -DisplayName $workloadIdentityDisplayName
  if ($existingApp) {
    $aadApplication = [pscustomobject]@{
      Id          = $existingApp.id
      AppId       = $existingApp.appId
      DisplayName = $existingApp.displayName
    }
  }
}

$previousWorkloadAppObjectId = Get-EnvValue -Lines $envLines -Name 'AZDO_WORKLOAD_APP_OBJECT_ID'
$previousWorkloadAppCreated = ConvertTo-BoolOrDefault `
  -Value (Get-EnvValue -Lines $envLines -Name 'AZDO_WORKLOAD_APP_CREATED') `
  -Default $false
$workloadAppCreatedNow = $false
if (-not $aadApplication) {
  Write-Host "Creating Entra application registration '$workloadIdentityDisplayName'..."
  $createAppBody = @{
    displayName    = $workloadIdentityDisplayName
    signInAudience = 'AzureADMyOrg'
  } | ConvertTo-Json -Depth 10

  $createdApp = Invoke-GraphRestRequest -TenantId $TenantId -Method POST -Uri 'https://graph.microsoft.com/v1.0/applications' -Body $createAppBody -ContentType 'application/json'
  $aadApplication = [pscustomobject]@{
    Id          = $createdApp.id
    AppId       = $createdApp.appId
    DisplayName = $createdApp.displayName
  }
  $workloadAppCreatedNow = $true
}
$workloadAppCreatedByEnvironment = Resolve-AdoResourceOwnership `
  -PreviouslyCreatedByEnvironment $previousWorkloadAppCreated `
  -PreviousResourceId $previousWorkloadAppObjectId `
  -CurrentResourceId ([string]$aadApplication.Id) `
  -CreatedNow $workloadAppCreatedNow

Save-AdoResourceOwnership -IdKey 'AZDO_WORKLOAD_APP_OBJECT_ID' -CreatedKey 'AZDO_WORKLOAD_APP_CREATED' -Id $aadApplication.Id -Owned $workloadAppCreatedByEnvironment

$servicePrincipal = $null
try {
  $spResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$($aadApplication.AppId)'&`$select=id,appId,displayName"
}
catch {
  throw "wif.spLookupFailed: Failed to query service principal for appId '$($aadApplication.AppId)'. Refusing to assume absence or create a new service principal. Error: $($_.Exception.Message)"
}
$spMatches = @(Get-CompleteInventory -Payload $spResponse -Operation 'wif.spLookupMalformed')
if ($spMatches.Count -gt 1) { throw 'wif.spLookupAmbiguous: Multiple service principals matched the workload application.' }
if ($spMatches.Count -gt 0) {
  $existingSp = $spMatches[0]
  $servicePrincipal = [pscustomobject]@{
    Id          = $existingSp.id
    AppId       = $existingSp.appId
    DisplayName = $existingSp.displayName
  }
}

if (-not $servicePrincipal) {
  if (-not $serviceConnectionCreatedByEnvironment -or -not $workloadAppCreatedByEnvironment) {
    throw "ownership.reusedWorkloadAppMutationBlocked: Refusing to create a service principal for unowned/reused Entra application '$($aadApplication.AppId)'."
  }
  Write-Host "Creating service principal for appId '$($aadApplication.AppId)'..."
  $createSpBody = @{ appId = $aadApplication.AppId } | ConvertTo-Json -Depth 10
  $createdSp = Invoke-GraphRestRequest -TenantId $TenantId -Method POST -Uri 'https://graph.microsoft.com/v1.0/servicePrincipals' -Body $createSpBody -ContentType 'application/json'
  $servicePrincipal = [pscustomobject]@{
    Id          = $createdSp.id
    AppId       = $createdSp.appId
    DisplayName = $createdSp.displayName
  }
}

$federatedCredentials = @()
try {
  $federatedResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/applications/$($aadApplication.Id)/federatedIdentityCredentials?`$select=id,name,issuer,subject"
}
catch {
  throw "wif.ficLookupFailed: Failed to query federated identity credentials for application '$($aadApplication.Id)'. Refusing to assume absence or create a new credential. Error: $($_.Exception.Message)"
}
$federatedCredentials = @(Get-CompleteInventory -Payload $federatedResponse -Operation 'wif.ficLookupMalformed')

$previousWorkloadFicId = Get-EnvValue -Lines $envLines -Name 'AZDO_WORKLOAD_FIC_ID'
$previousWorkloadFicCreated = ConvertTo-BoolOrDefault `
  -Value (Get-EnvValue -Lines $envLines -Name 'AZDO_WORKLOAD_FIC_CREATED') `
  -Default $false
$workloadFicCreatedNow = $false
$matchingFederatedCredential = @($federatedCredentials | Where-Object { $_.issuer -eq $workloadIssuer -and $_.subject -eq $workloadSubject }) | Select-Object -First 1
if (-not $matchingFederatedCredential) {
  if (-not $serviceConnectionCreatedByEnvironment -or -not $workloadAppCreatedByEnvironment) {
    throw "ownership.reusedWorkloadAppMutationBlocked: Refusing to create a federated identity credential on unowned/reused Entra application '$($aadApplication.AppId)'."
  }
  Write-Host 'Creating Entra federated credential for Azure DevOps service connection...'
  $federatedCredentialName = "ado-$($EnvironmentName.ToLower())"
  $federatedCredentialBody = @{
    name        = $federatedCredentialName
    issuer      = $workloadIssuer
    subject     = $workloadSubject
    audiences   = @('api://AzureADTokenExchange')
    description = "Azure DevOps federation for '$AdoOrganization/$AdoProject'"
  } | ConvertTo-Json -Depth 10

  $matchingFederatedCredential = Invoke-GraphRestRequest -TenantId $TenantId -Method POST -Uri "https://graph.microsoft.com/v1.0/applications/$($aadApplication.Id)/federatedIdentityCredentials" -Body $federatedCredentialBody -ContentType 'application/json'
  $workloadFicCreatedNow = $true
}
$workloadFicId = if ($matchingFederatedCredential -and $matchingFederatedCredential.PSObject.Properties['id']) { [string]$matchingFederatedCredential.id } else { '' }
$workloadFicCreatedByEnvironment = if (-not [string]::IsNullOrWhiteSpace($workloadFicId)) {
  Resolve-AdoResourceOwnership `
    -PreviouslyCreatedByEnvironment $previousWorkloadFicCreated `
    -PreviousResourceId $previousWorkloadFicId `
    -CurrentResourceId $workloadFicId `
    -CreatedNow $workloadFicCreatedNow
}
else {
  $false
}
if ($workloadFicCreatedNow -or $workloadFicId) {
  Save-AdoResourceOwnership -IdKey 'AZDO_WORKLOAD_FIC_ID' -CreatedKey 'AZDO_WORKLOAD_FIC_CREATED' -Id $workloadFicId -Owned $workloadFicCreatedByEnvironment
}

if ($serviceConnectionCreatedByEnvironment) {
  Write-Host 'Finalizing Azure DevOps service connection with Entra app details...'
  $serviceConnection = Set-ADOPSServiceConnection `
    -Organization $AdoOrganization `
    -Project $AdoProject `
    -ServiceEndpointId $serviceConnectionId `
    -ConnectionName $AdoServiceConnectionName `
    -TenantId $TenantId `
    -SubscriptionName $subscriptionName `
    -SubscriptionId $SubscriptionId `
    -ServicePrincipalId $aadApplication.AppId `
    -WorkloadIdentityFederationIssuer $workloadIssuer `
    -WorkloadIdentityFederationSubject $workloadSubject `
    -Description "Maester federated identity service connection for environment '$EnvironmentName'"
}
else {
  Write-Host "Verified reused Azure DevOps service connection '$AdoServiceConnectionName' without mutating endpoint or federation."
}

Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_REPOSITORY' -Value $AdoRepositoryName
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_REPOSITORY_URL' -Value $repositoryUrl
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_SERVICE_CONNECTION_NAME' -Value $AdoServiceConnectionName
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_WORKLOAD_APP_ID' -Value $aadApplication.AppId
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_WORKLOAD_SERVICE_PRINCIPAL_OBJECT_ID' -Value $servicePrincipal.Id
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_WORKLOAD_IDENTITY_DISPLAY_NAME' -Value $workloadIdentityDisplayName

# ──────────────────────────────────────────────
# Storage Blob Data Reader for signed-in user
# ──────────────────────────────────────────────

$signedInUser = $null
try {
  $signedInUser = Invoke-GraphRestRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/me?$select=id,userPrincipalName,displayName' -TenantId $TenantId
}
catch {
  Write-Warning ("Could not resolve signed-in user from Azure CLI for Storage Blob Data Reader assignment. Error: {0}" -f $_.Exception.Message)
}

if ($signedInUser -and $signedInUser.id) {
  $operatorAssignmentId = Test-AzureRoleAssignment -Scope $storageResource.id -PrincipalObjectId $signedInUser.id -RoleDefinitionGuid '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1' -SubscriptionId $SubscriptionId -PrincipalType User
  if ($operatorAssignmentId) {
    Save-CreatedGrantId -Name 'AZDO_BASE_ROLE_ASSIGNMENT_IDS' -Id $operatorAssignmentId
    Write-Host "Granted Storage Blob Data Reader on '$($storageResource.name)' to the signed-in user."
  }
}
else {
  Write-Warning 'Signed-in user object id was not available. Storage Blob Data Reader assignment for user was skipped.'
}

$resourceGroupScope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName"
$readerRoleId = Test-AzureRoleAssignment -Scope $resourceGroupScope -PrincipalObjectId $servicePrincipal.Id -RoleDefinitionGuid 'acdd72a7-3385-48ef-bd42-f606fba81ae7' -SubscriptionId $SubscriptionId
if ($readerRoleId) {
  Save-CreatedGrantId -Name 'AZDO_BASE_ROLE_ASSIGNMENT_IDS' -Id $readerRoleId
  Write-Host "Assigned Reader on resource group '$ResourceGroupName' to workload identity."
}

$storageBlobContributorRoleId = Test-AzureRoleAssignment -Scope $storageResource.id -PrincipalObjectId $servicePrincipal.Id -RoleDefinitionGuid 'ba92f5b4-2d11-453d-a403-e96b0029c9fe' -SubscriptionId $SubscriptionId
if ($storageBlobContributorRoleId) {
  Save-CreatedGrantId -Name 'AZDO_BASE_ROLE_ASSIGNMENT_IDS' -Id $storageBlobContributorRoleId
  Write-Host "Assigned Storage Blob Data Contributor on '$($storageResource.name)' to workload identity."
}

if ($webAppResource) {
  $websiteContributorRoleId = Test-AzureRoleAssignment -Scope $webAppResource.id -PrincipalObjectId $servicePrincipal.Id -RoleDefinitionGuid 'de139f84-1756-47ae-9be6-808fbbe84772' -SubscriptionId $SubscriptionId
  if ($websiteContributorRoleId) {
    Save-CreatedGrantId -Name 'AZDO_BASE_ROLE_ASSIGNMENT_IDS' -Id $websiteContributorRoleId
    Write-Host "Assigned Website Contributor on '$($webAppResource.name)' to workload identity."
  }
}


Write-Host 'Evaluating Microsoft Graph permission grant plan for Maester...'
$includeMailSend = [bool]$mailConfig.Enabled
$graphSpResponse = Invoke-GraphRestRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id,appId,appRoles" -TenantId $TenantId
$graphSpMatches = @($graphSpResponse.value)
if ($graphSpMatches.Count -ne 1) {
  throw "Expected exactly one Microsoft Graph service principal in tenant '$TenantId', found $($graphSpMatches.Count)."
}
$preGraphAssignments = Get-MaesterGraphAppRoleAssignments -PrincipalObjectId $servicePrincipal.Id -TenantId $TenantId
$graphGrantPlan = Resolve-MaesterGraphGrantPlan `
  -PrincipalObjectId $servicePrincipal.Id `
  -GraphServicePrincipal $graphSpMatches[0] `
  -CurrentAssignments $preGraphAssignments `
  -PermissionProfile $PermissionProfile `
  -IncludeMailSend $includeMailSend
$consentDecision = Assert-MaesterConsentGate `
  -GrantPlan $graphGrantPlan `
  -ApproveGraphGrantChanges ([bool]$ApproveGraphGrantChanges) `
  -ApproveMailSendGrant ([bool]$ApproveMailSendGrant) `
  -SkipGraphGrantChanges ([bool]$SkipGraphGrantChanges)

Write-Host "Graph consent gate: $($consentDecision.Action) - $($consentDecision.Reason)"
if ($consentDecision.Action -eq 'ApplyApprovedGrantChanges') {
  & (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Grant-MaesterGraphPermissions.ps1') `
    -TenantId $TenantId `
    -PrincipalObjectId $servicePrincipal.Id `
    -PermissionProfile $PermissionProfile `
    -IncludeMailSend $includeMailSend `
    -OnAssignmentCreated {
      param($assignmentId)
      Save-CreatedGrantId -Name 'AZDO_CREATED_APP_ROLE_ASSIGNMENTS' -Id "$($servicePrincipal.Id)/$assignmentId"
    }
}
$postGraphAssignments = Get-MaesterGraphAppRoleAssignments -PrincipalObjectId $servicePrincipal.Id -TenantId $TenantId
$exchangeSetupStatus = if ($IncludeExchange) { 'pending' } else { 'disabled' }
$teamsSetupStatus = if ($IncludeTeams) { 'pending' } else { 'disabled' }
$azureSetupStatus = if ($IncludeAzure) { 'pending' } else { 'disabled' }

$exoServicePrincipalDisplayName = $null

if ($IncludeExchange -or $IncludeTeams) {
  try {
    $scopes = @(
      'Application.Read.All',
      'AppRoleAssignment.ReadWrite.All',
      'Directory.Read.All',
      'Directory.AccessAsUser.All',
      'RoleManagement.ReadWrite.Directory'
    )
    Assert-GraphAccess -TenantId $TenantId -Scopes $scopes
  }
  catch {
    $action = Resolve-StepFailureAction -StepName 'Microsoft Graph connection for advanced setup' -Message $_.Exception.Message
    if ($action -eq 'Stop') {
      throw
    }
    $exchangeSetupStatus = if ($IncludeExchange) { 'skipped' } else { $exchangeSetupStatus }
    $teamsSetupStatus = if ($IncludeTeams) { 'skipped' } else { $teamsSetupStatus }
  }
}
if ($IncludeExchange -and $exchangeSetupStatus -eq 'pending') {
  $exchangeAppRoleOk = $false
  $exchangeRbacOk = $false

  try {
    $exchangeResourceAppId = '00000002-0000-0ff1-ce00-000000000000'
    $exchangeManageAsAppRoleId = [Guid]'dc50a0fb-09a3-484d-be87-e023b12c6440'

    $exchangeResources = @(Get-CompleteInventory -Operation 'exchange.resourceLookupMalformed' -Payload (
        Invoke-GraphRestRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$exchangeResourceAppId'&`$select=id,appId" -TenantId $TenantId
      ))
    if ($exchangeResources.Count -ne 1 -or $exchangeResources[0].appId -ne $exchangeResourceAppId -or -not $exchangeResources[0].id) {
      throw 'Expected one Exchange Online resource service principal in the selected tenant.'
    }
    $exchangeResourceId = $exchangeResources[0].id
    $exoAssigned = @($postGraphAssignments | Where-Object {
        $_.resourceId -eq $exchangeResourceId -and $_.appRoleId -eq $exchangeManageAsAppRoleId
      }).Count -gt 0
    $exoGrantAction = Assert-WorkloadPrivilegeGrantGate `
      -PrivilegeName 'Exchange.ManageAsApp' `
      -PrincipalObjectId $servicePrincipal.Id `
      -AlreadyAssigned $exoAssigned `
      -SkipGraphGrantChanges ([bool]$SkipGraphGrantChanges) `
      -ApproveGraphGrantChanges ([bool]$ApproveGraphGrantChanges)

    if ($exoGrantAction -eq 'AlreadyAssigned') {
      Write-Host 'Exchange.ManageAsApp is already assigned to the Azure DevOps workload identity.'
    }
    else {
      $body = @{
        principalId = $servicePrincipal.Id
        resourceId  = $exchangeResourceId
        appRoleId   = $exchangeManageAsAppRoleId
      } | ConvertTo-Json
      $created = Invoke-GraphRestRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$($servicePrincipal.Id)/appRoleAssignments" -Body $body -ContentType 'application/json' -TenantId $TenantId
      $assignmentId = [string](Get-OptionalPropertyValue -InputObject $created -PropertyNames 'id')
      if ($assignmentId -notmatch '^[A-Za-z0-9_-]+$') {
        throw 'receipt.unknownCreation: Exchange.ManageAsApp creation returned no valid assignment ID.'
      }
      Save-CreatedGrantId -Name 'AZDO_CREATED_APP_ROLE_ASSIGNMENTS' -Id "$($servicePrincipal.Id)/$assignmentId"
      Write-Host 'Assigned Exchange.ManageAsApp to the Azure DevOps workload identity.'
    }
    $exchangeAppRoleOk = $true
  }
  catch {
    if ($_.Exception.Message -like 'consent.*' -or $_.Exception.Message -like 'receipt.*') {
      throw
    }
    $action = Resolve-StepFailureAction -StepName 'Exchange app role assignment (Exchange.ManageAsApp)' -Message $_.Exception.Message
    if ($action -eq 'Stop') {
      throw
    }
  }

  try {
    $exoServicePrincipalDisplayName = $servicePrincipal.DisplayName
    $installMsg = "Exchange Online PowerShell is required to grant the workload identity the Exchange RBAC role 'View-Only Configuration'."
    if (-not (Test-ModuleAvailable -ModuleName 'ExchangeOnlineManagement' -InstallMessage $installMsg)) {
      throw 'ExchangeOnlineManagement module is not available. Install it and rerun setup with -IncludeExchange.'
    }

    $exoOrganization = $null
    try {
      $orgResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri 'https://graph.microsoft.com/v1.0/organization?$select=verifiedDomains'
      if ($orgResponse.value -and $orgResponse.value.Count -gt 0) {
        $initialDomain = @($orgResponse.value[0].verifiedDomains | Where-Object { $_.isInitial -eq $true }) | Select-Object -First 1
        if ($initialDomain) {
          $exoOrganization = $initialDomain.name
        }
      }
    }
    catch {
      Write-Verbose "Could not resolve tenant initial domain: $($_.Exception.Message)"
    }

    Connect-ExchangeOnlineSilent -Organization $exoOrganization

    $exchangeMappings = @(Get-ServicePrincipal -ErrorAction Stop | Where-Object {
        $_.AppId -eq $servicePrincipal.AppId -or $_.ObjectId -eq $servicePrincipal.Id
      })
    if ($exchangeMappings.Count -gt 1 -or ($exchangeMappings.Count -eq 1 -and
        ($exchangeMappings[0].AppId -ne $servicePrincipal.AppId -or $exchangeMappings[0].ObjectId -ne $servicePrincipal.Id))) {
      throw 'Exchange returned conflicting service principal mappings for the workload identity.'
    }
    if ($exchangeMappings.Count -eq 0) {
      $mapping = New-ServicePrincipal -AppId $servicePrincipal.AppId -ObjectId $servicePrincipal.Id -DisplayName $servicePrincipal.DisplayName -ErrorAction Stop
      $mappingId = [guid]::Empty
      if (-not [guid]::TryParse([string](Get-OptionalPropertyValue -InputObject $mapping -PropertyNames 'Guid'), [ref]$mappingId) -or
          $mappingId -in @([guid]::Empty, [guid]$servicePrincipal.Id, [guid]$servicePrincipal.AppId)) {
        throw 'receipt.unknownCreation: Exchange did not return a distinct GUID for the created service principal mapping.'
      }
      Save-CreatedGrantId -Name 'EXO_CREATED_SP_MAPPING_IDS' -Id $mappingId
      Write-Host "Created Exchange service principal mapping '$mappingId'."
    }

    $exchangeRoles = @(Get-ManagementRoleAssignment -RoleAssignee $servicePrincipal.Id -ErrorAction Stop)
    $hasViewOnlyRole = @($exchangeRoles | Where-Object { $_.Role -eq 'View-Only Configuration' }).Count -gt 0
    if (-not $hasViewOnlyRole) {
      $roleAssignment = New-ManagementRoleAssignment -Role 'View-Only Configuration' -App $servicePrincipal.Id -ErrorAction Stop
      $roleAssignmentId = [guid]::Empty
      if (-not [guid]::TryParse([string](Get-OptionalPropertyValue -InputObject $roleAssignment -PropertyNames 'Guid'), [ref]$roleAssignmentId) -or
          $roleAssignmentId -eq [guid]::Empty) {
        throw 'receipt.unknownCreation: Exchange did not return a GUID for the created management role assignment.'
      }
      Save-CreatedGrantId -Name 'EXO_CREATED_RBAC_ASSIGNMENT_IDS' -Id $roleAssignmentId
      Write-Host "Assigned Exchange RBAC role 'View-Only Configuration' to '$exoServicePrincipalDisplayName'."
    }
    $exchangeRbacOk = $true
  }
  catch {
    if ($_.Exception.Message -like 'receipt.*') { throw }
    $action = Resolve-StepFailureAction -StepName 'Exchange RBAC assignment (View-Only Configuration)' -Message $_.Exception.Message
    if ($action -eq 'Stop') {
      throw
    }
  }

  if ($exchangeAppRoleOk -and $exchangeRbacOk) {
    $exchangeSetupStatus = 'configured'
  }
  else {
    $exchangeSetupStatus = 'skipped'
  }
}

if ($IncludeTeams -and $teamsSetupStatus -eq 'pending') {
  try {
    $teamsRoleCandidates = @(
      'Teams Reader',
      'Teams Administrator'
    )

    $existingDirRoleResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments?`$filter=principalId eq '$($servicePrincipal.Id)' and directoryScopeId eq '/'&`$select=id,roleDefinitionId"
    $existingDirRoles = @(Get-CompleteInventory -Payload $existingDirRoleResponse -Operation 'teams.assignmentLookupMalformed')
    $existingDirRoleDefIds = @($existingDirRoles | ForEach-Object { $_.roleDefinitionId })
    $selectedTeamsRole = $null
    $availableTeamsRoles = @(foreach ($candidateRole in $teamsRoleCandidates) {
        $defResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/roleManagement/directory/roleDefinitions?`$filter=displayName eq '$candidateRole'&`$select=id,displayName"
        $definitions = @(Get-CompleteInventory -Payload $defResponse -Operation 'teams.definitionLookupMalformed')
        if ($definitions.Count -gt 1) { throw "Multiple directory role definitions match '$candidateRole'." }
        if ($definitions.Count -eq 1) {
          if (-not $definitions[0].id) { throw "The directory role definition '$candidateRole' is missing an ID." }
          $definitions[0]
        }
      })
    $existingTeamsRole = $availableTeamsRoles | Where-Object { $_.id -in $existingDirRoleDefIds } | Select-Object -First 1

    $teamsGrantAction = Assert-WorkloadPrivilegeGrantGate `
      -PrivilegeName 'Teams directory role (Teams Reader / Teams Administrator)' `
      -PrincipalObjectId $servicePrincipal.Id `
      -AlreadyAssigned ([bool]$existingTeamsRole) `
      -SkipGraphGrantChanges ([bool]$SkipGraphGrantChanges) `
      -ApproveGraphGrantChanges ([bool]$ApproveGraphGrantChanges)

    if ($teamsGrantAction -eq 'AlreadyAssigned') {
      $selectedTeamsRole = $existingTeamsRole.displayName
      Write-Host "Entra directory role '$selectedTeamsRole' is already assigned to the Azure DevOps workload identity."
    }
    else {
      if ($availableTeamsRoles.Count -eq 0) {
        throw 'No supported Teams directory role definition is available.'
      }
      # Prefer Teams Reader. An uncertain write must not trigger a broader grant.
      $selectedTeamsRole = $availableTeamsRoles[0].displayName
      $body = @{
        principalId      = $servicePrincipal.Id
        roleDefinitionId = $availableTeamsRoles[0].id
        directoryScopeId = '/'
      } | ConvertTo-Json
      $created = Invoke-GraphRestRequest -TenantId $TenantId -Method POST -Uri 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments' -Body $body -ContentType 'application/json'
      $assignmentId = [string](Get-OptionalPropertyValue -InputObject $created -PropertyNames 'id')
      if ($assignmentId -notmatch '^[A-Za-z0-9_-]+$') {
        throw 'receipt.unknownCreation: Teams directory role creation returned no valid assignment ID.'
      }
      Save-CreatedGrantId -Name 'TEAMS_READER_ROLE_ASSIGNMENT_IDS' -Id $assignmentId
      Write-Host "Assigned Entra directory role '$selectedTeamsRole' to the Azure DevOps workload identity."
    }
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'TEAMS_DIRECTORY_ROLE' -Value $selectedTeamsRole

    $teamsSetupStatus = 'configured'
  }
  catch {
    if ($_.Exception.Message -like 'consent.*' -or $_.Exception.Message -like 'receipt.*') {
      throw
    }
    $action = Resolve-StepFailureAction -StepName 'Teams directory role assignment' -Message $_.Exception.Message
    if ($action -eq 'Stop') {
      throw
    }
    $teamsSetupStatus = 'skipped'
  }
}

if ($IncludeAzure -and $azureSetupStatus -eq 'pending') {
  $succeededScopes = 0
  foreach ($scope in @($AzureScopes)) {
    if ([string]::IsNullOrWhiteSpace($scope)) {
      continue
    }

    try {
      $scopeSubscriptionId = if ($scope -match '^/subscriptions/([^/]+)') { $Matches[1] } else { $SubscriptionId }
      $newAzureAssignmentId = Test-AzureRoleAssignment -Scope $scope -PrincipalObjectId $servicePrincipal.Id -RoleDefinitionGuid 'acdd72a7-3385-48ef-bd42-f606fba81ae7' -SubscriptionId $scopeSubscriptionId
      if ($newAzureAssignmentId) {
        Save-CreatedGrantId -Name 'AZURE_ROLE_ASSIGNMENT_IDS' -Id $newAzureAssignmentId
        Write-Host "Granted Azure RBAC Reader to Azure DevOps workload identity at scope: $scope"
      }
      else {
        Write-Host "Azure RBAC Reader already exists or was already satisfied at scope: $scope"
      }
      $succeededScopes++
    }
    catch {
      if ($_.Exception.Message -like 'receipt.*') { throw }
      $action = Resolve-StepFailureAction -StepName "Azure RBAC Reader assignment at scope $scope" -Message $_.Exception.Message
      if ($action -eq 'Stop') {
        throw
      }
      continue
    }
  }

  $azureSetupStatus = if ($succeededScopes -gt 0) { 'configured' } else { 'skipped' }
}

Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'SETUP_EXCHANGE_STATUS' -Value $exchangeSetupStatus
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'SETUP_TEAMS_STATUS' -Value $teamsSetupStatus
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'SETUP_AZURE_STATUS' -Value $azureSetupStatus
if ($exoServicePrincipalDisplayName) {
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EXO_SERVICE_PRINCIPAL_DISPLAY_NAME' -Value $exoServicePrincipalDisplayName
}
$includeWebApp = [bool]$webAppResource
if ($includeWebApp) {
  $securityGroupSource = 'parameter'
  if (-not $PSBoundParameters.ContainsKey('SecurityGroupObjectId') -and -not $PSBoundParameters.ContainsKey('SecurityGroupDisplayName')) {
    if ($env:SECURITY_GROUP_OBJECT_ID -or $env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID) {
      $securityGroupSource = 'environment'
    }
  }

  if (-not $SecurityGroupObjectId -and -not [string]::IsNullOrWhiteSpace($SecurityGroupDisplayName)) {
    Assert-GraphAccess -TenantId $TenantId -Scopes 'Group.Read.All','Directory.Read.All'

    $escapedDisplayName = [System.Uri]::EscapeDataString("'$SecurityGroupDisplayName'")
    $groupsResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/groups?`$filter=displayName eq $escapedDisplayName&`$select=id,displayName,description&`$top=25"
    $groupMatches = @($groupsResponse.value)

    if ($groupMatches.Count -eq 0) {
      throw "No Entra security groups found with display name '$SecurityGroupDisplayName'."
    }

    if ($groupMatches.Count -eq 1) {
      $SecurityGroupObjectId = $groupMatches[0].id
      Write-Host "Resolved security group '$SecurityGroupDisplayName' to object ID '$SecurityGroupObjectId'."
    }
    else {
      throw "Multiple Entra security groups matched '$SecurityGroupDisplayName'. Provide SecurityGroupObjectId to avoid ambiguity."
    }
  }

  if (-not $SecurityGroupObjectId) {
    throw 'SecurityGroupObjectId is required to configure Easy Auth when includeWebApp=true. Provide -SecurityGroupObjectId, set SECURITY_GROUP_OBJECT_ID, or set EASY_AUTH_SECURITY_GROUP_OBJECT_ID.'
  }

  Assert-GraphAccess -TenantId $TenantId -Scopes 'Application.ReadWrite.All','Directory.Read.All','DelegatedPermissionGrant.ReadWrite.All'

  $webAppName = $webAppResource.name
  $webAppHostName = $null

  $webAppProperties = Get-OptionalPropertyValue -InputObject $webAppResource -PropertyNames @('properties')
  if ($webAppProperties) {
    $webAppHostName = [string](Get-OptionalPropertyValue -InputObject $webAppProperties -PropertyNames @('defaultHostName'))
  }

  if ([string]::IsNullOrWhiteSpace($webAppHostName)) {
    $webAppDetailPath = "$($webAppResource.id)?api-version=2023-12-01"
    $webAppDetailResponse = Invoke-AzRestMethod -Method GET -Path $webAppDetailPath
    if ($webAppDetailResponse.StatusCode -in @(200, 201) -and -not [string]::IsNullOrWhiteSpace($webAppDetailResponse.Content)) {
      $webAppDetail = $webAppDetailResponse.Content | ConvertFrom-Json
      if ($webAppDetail -and $webAppDetail.properties -and $webAppDetail.properties.defaultHostName) {
        $webAppHostName = [string]$webAppDetail.properties.defaultHostName
      }
    }
  }

  if ([string]::IsNullOrWhiteSpace($webAppHostName)) {
    throw "Could not determine default host name for Web App '$webAppName'."
  }

  $redirectUri = "https://$webAppHostName/.auth/login/aad/callback"
  $easyAuthDisplayName = "maester-easyauth-$webAppName"

  $previousEasyAuthAppObjectId = Get-EnvValue -Lines $envLines -Name 'EASY_AUTH_ENTRA_APP_OBJECT_ID'
  $previousEasyAuthAppCreated = ConvertTo-BoolOrDefault -Value (Get-EnvValue -Lines $envLines -Name 'EASY_AUTH_ENTRA_APP_CREATED') -Default $false
  $easyAuthAppCreatedNow = $false
  $encodedDisplayName = [System.Uri]::EscapeDataString("'$easyAuthDisplayName'")
  $existingAppResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=displayName eq $encodedDisplayName"
  $desiredRedirectUris = @($redirectUri)
  $existingApp = Select-UniqueMaesterApplication -Response $existingAppResponse -DisplayName $easyAuthDisplayName
  $aadApp = if ($existingApp) {
    $easyAuthAppOwned = Resolve-AdoResourceOwnership `
      -PreviouslyCreatedByEnvironment $previousEasyAuthAppCreated `
      -PreviousResourceId $previousEasyAuthAppObjectId `
      -CurrentResourceId ([string]$existingApp.id) `
      -CreatedNow $false
    if (-not $easyAuthAppOwned) {
      throw "ownership.unownedEasyAuthAppMutationBlocked: Existing Entra application '$easyAuthDisplayName' ($($existingApp.id)) is not owned by this environment. Refusing to PATCH an unowned viewer app."
    }

    $existingRedirectUris = @()
    if ($existingApp.web -and $existingApp.web.redirectUris) {
      $existingRedirectUris = @($existingApp.web.redirectUris)
    }

    $mergedRedirectUris = @($existingRedirectUris + $desiredRedirectUris | Sort-Object -Unique)
    $updateAppBody = @{
      groupMembershipClaims = 'SecurityGroup'
      web = @{
        redirectUris = $mergedRedirectUris
        implicitGrantSettings = @{
          enableIdTokenIssuance = $true
          enableAccessTokenIssuance = $false
        }
      }
    } | ConvertTo-Json -Depth 10

    Invoke-GraphRestRequest -TenantId $TenantId -Method PATCH -Uri "https://graph.microsoft.com/v1.0/applications/$($existingApp.id)" -Body $updateAppBody -ContentType 'application/json' | Out-Null
    Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/applications/$($existingApp.id)?`$select=id,appId,displayName,groupMembershipClaims,web"
  }
  else {
    $createAppBody = @{
      displayName = $easyAuthDisplayName
      signInAudience = 'AzureADMyOrg'
      groupMembershipClaims = 'SecurityGroup'
      web = @{
        redirectUris = $desiredRedirectUris
        implicitGrantSettings = @{
          enableIdTokenIssuance = $true
          enableAccessTokenIssuance = $false
        }
      }
    } | ConvertTo-Json -Depth 10
    $easyAuthAppCreatedNow = $true
    Invoke-GraphRestRequest -TenantId $TenantId -Method POST -Uri 'https://graph.microsoft.com/v1.0/applications' -Body $createAppBody -ContentType 'application/json'
  }
  $easyAuthAppCreatedByEnvironment = Resolve-AdoResourceOwnership `
    -PreviouslyCreatedByEnvironment $previousEasyAuthAppCreated `
    -PreviousResourceId $previousEasyAuthAppObjectId `
    -CurrentResourceId ([string]$aadApp.id) `
    -CreatedNow $easyAuthAppCreatedNow

  Save-AdoResourceOwnership -IdKey 'EASY_AUTH_ENTRA_APP_OBJECT_ID' -CreatedKey 'EASY_AUTH_ENTRA_APP_CREATED' -Id $aadApp.id -Owned $easyAuthAppCreatedByEnvironment
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EASY_AUTH_ENTRA_APP_CLIENT_ID' -Value $aadApp.appId
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EASY_AUTH_ENTRA_APP_DISPLAY_NAME' -Value $aadApp.displayName

  $servicePrincipalResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$($aadApp.appId)'"
  $easyAuthPrincipals = @(Get-CompleteInventory -Payload $servicePrincipalResponse -Operation 'easyAuth.principalLookupMalformed')
  if ($easyAuthPrincipals.Count -gt 1) { throw 'Multiple service principals match the Easy Auth application.' }
  $easyAuthServicePrincipal = $null
  if ($easyAuthPrincipals.Count -eq 0) {
    $spBody = @{ appId = $aadApp.appId } | ConvertTo-Json
    $easyAuthServicePrincipal = Invoke-GraphRestRequest -TenantId $TenantId -Method POST -Uri 'https://graph.microsoft.com/v1.0/servicePrincipals' -Body $spBody -ContentType 'application/json'
  }
  else {
    $easyAuthServicePrincipal = $easyAuthPrincipals[0]
  }

  $graphSpResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id"
  $easyAuthGraphPrincipals = @(Get-CompleteInventory -Payload $graphSpResponse -Operation 'easyAuth.graphPrincipalLookupMalformed')
  if ($easyAuthGraphPrincipals.Count -ne 1 -or -not $easyAuthGraphPrincipals[0].id) {
    throw 'Expected one Microsoft Graph service principal while configuring Easy Auth admin consent.'
  }

  $graphSpId = $easyAuthGraphPrincipals[0].id
  $consentScope = 'openid profile email User.Read'
  $existingGrantResponse = Invoke-GraphRestRequest -TenantId $TenantId -Method GET -Uri "https://graph.microsoft.com/v1.0/oauth2PermissionGrants?`$filter=clientId eq '$($easyAuthServicePrincipal.id)' and resourceId eq '$graphSpId' and consentType eq 'AllPrincipals'"
  $existingGrants = @(Get-CompleteInventory -Payload $existingGrantResponse -Operation 'easyAuth.grantLookupMalformed')
  if ($existingGrants.Count -gt 1) { throw 'Multiple tenant-wide grants match the Easy Auth service principal.' }
  if ($existingGrants.Count -eq 1) {
    $existingGrant = $existingGrants[0]
    $currentScopes = @()
    if ($existingGrant.scope) {
      $currentScopes = @($existingGrant.scope -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }

    $requiredScopes = @($consentScope -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $mergedScopes = @($currentScopes + $requiredScopes | Sort-Object -Unique)
    $mergedScopeString = $mergedScopes -join ' '

    if (@($requiredScopes | Where-Object { $_ -cnotin $currentScopes }).Count -gt 0) {
      if ($SkipGraphGrantChanges) {
        throw "consent.grantChangesRequiredWhileSkipped: Narrow lab mode (-SkipGraphGrantChanges) cannot proceed because Easy Auth Web App '$webAppName' requires Graph oauth2PermissionGrants updates ($mergedScopeString)."
      }
      if (-not $ApproveGraphGrantChanges) {
        throw ("consent.explicitApprovalRequired: Updating Easy Auth Graph oauth2PermissionGrants ($mergedScopeString) for Web App '$webAppName' " +
          "requires the #36 tenant-owned setup client and explicit consent review, or explicit -ApproveGraphGrantChanges / APPROVE_GRAPH_GRANT_CHANGES=true.")
      }
      $patchGrantBody = @{ scope = $mergedScopeString } | ConvertTo-Json
      Invoke-GraphRestRequest -TenantId $TenantId -Method PATCH -Uri "https://graph.microsoft.com/v1.0/oauth2PermissionGrants/$($existingGrant.id)" -Body $patchGrantBody -ContentType 'application/json' | Out-Null
    }
  }
  else {
    if ($SkipGraphGrantChanges) {
      throw "consent.grantChangesRequiredWhileSkipped: Narrow lab mode (-SkipGraphGrantChanges) cannot proceed because Easy Auth Web App '$webAppName' requires creating a Graph oauth2PermissionGrants entry ($consentScope)."
    }
    if (-not $ApproveGraphGrantChanges) {
      throw ("consent.explicitApprovalRequired: Creating Easy Auth Graph oauth2PermissionGrants ($consentScope) for Web App '$webAppName' " +
        "requires the #36 tenant-owned setup client and explicit consent review, or explicit -ApproveGraphGrantChanges / APPROVE_GRAPH_GRANT_CHANGES=true.")
    }
    $grantBody = @{
      clientId = $easyAuthServicePrincipal.id
      consentType = 'AllPrincipals'
      resourceId = $graphSpId
      scope = $consentScope
    } | ConvertTo-Json

    $created = Invoke-GraphRestRequest -TenantId $TenantId -Method POST -Uri 'https://graph.microsoft.com/v1.0/oauth2PermissionGrants' -Body $grantBody -ContentType 'application/json'
    $grantId = [string](Get-OptionalPropertyValue -InputObject $created -PropertyNames 'id')
    if ($grantId -notmatch '^[A-Za-z0-9_-]+$') {
      throw 'receipt.unknownCreation: Easy Auth tenant-wide consent creation returned no valid grant ID.'
    }
    Save-CreatedGrantId -Name 'EASY_AUTH_CREATED_OAUTH2_GRANT_IDS' -Id $grantId
  }

  $authPayload = @{
    properties = @{
      platform = @{
        enabled = $true
      }
      globalValidation = @{
        requireAuthentication = $true
        unauthenticatedClientAction = 'RedirectToLoginPage'
      }
      httpSettings = @{
        requireHttps = $true
      }
      identityProviders = @{
        azureActiveDirectory = @{
          enabled = $true
          registration = @{
            clientId = $aadApp.appId
            openIdIssuer = "https://login.microsoftonline.com/$TenantId/v2.0"
          }
          validation = @{
            allowedAudiences = @("https://$webAppHostName")
            defaultAuthorizationPolicy = @{
              allowedPrincipals = @{
                groups = @($SecurityGroupObjectId)
              }
            }
          }
        }
      }
      login = @{
        routes = @{}
      }
    }
  } | ConvertTo-Json -Depth 15

  $authPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$webAppName/config/authsettingsV2?api-version=2023-12-01"
  Invoke-AzRestMethod -Method PUT -Path $authPath -Payload $authPayload | Out-Null

  Write-Host "Configured Easy Auth for Web App '$webAppName'."
  Write-Host "Easy Auth security group: $SecurityGroupObjectId (source: $securityGroupSource)"
}
$pipelineTemplatePath = Join-Path -Path $projectRoot -ChildPath 'pipelines/template-maester.yml'
if (-not (Test-Path -Path $pipelineTemplatePath)) {
  throw "Pipeline template was not found: $pipelineTemplatePath"
}

$pipelineRepoPath = $PipelineYamlPath.Trim()
if ([string]::IsNullOrWhiteSpace($pipelineRepoPath)) {
  $pipelineRepoPath = '/azure-pipelines.yml'
}
$pipelineRepoPath = $pipelineRepoPath.TrimStart('/')

$templateContent = Get-Content -Path $pipelineTemplatePath -Raw
$runnerScriptBytes = [IO.File]::ReadAllBytes((Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-MaesterAzureDevOpsRun.ps1'))
$evidenceModuleBytes = [IO.File]::ReadAllBytes((Join-Path -Path $PSScriptRoot -ChildPath 'Maester.AssessmentEvidence.psm1'))
$moduleInstallerBytes = [IO.File]::ReadAllBytes((Join-Path -Path $PSScriptRoot -ChildPath 'Install-LockedModules.ps1'))
$moduleLockBytes = [IO.File]::ReadAllBytes((Join-Path -Path $projectRoot -ChildPath 'runtime-packages.lock.json'))

$replacementMap = @{
  '__SERVICE_CONNECTION__' = $AdoServiceConnectionName
  '__DEFAULT_BRANCH__' = $DefaultBranch
  '__SCHEDULE_CRON__' = $ScheduleCron
  '__INCLUDE_EXCHANGE__' = ([bool]$IncludeExchange).ToString().ToLower()
  '__INCLUDE_TEAMS__' = ([bool]$IncludeTeams).ToString().ToLower()
  '__INCLUDE_AZURE__' = ([bool]$IncludeAzure).ToString().ToLower()
  '__INCLUDE_WEB_APP__' = ([bool]$includeWebApp).ToString().ToLower()
  '__STORAGE_ACCOUNT_NAME__' = $storageResource.name
  '__WEB_APP_NAME__' = $(if ($webAppResource) { $webAppResource.name } else { '' })
  '__WEB_APP_RESOURCE_GROUP__' = $(if ($webAppResource) { $ResourceGroupName } else { '' })
  '__TENANT_ID__' = $TenantId
  '__SUBSCRIPTION_ID__' = $SubscriptionId
  '__CLIENT_ID__' = $aadApplication.AppId
  '__MAIL_RECIPIENT__' = $mailConfig.MailRecipient
  '__MAIL_SENDER__' = $mailConfig.MailSender
  '__FAIL_ON_TEST_FAILURES__' = $FailOnTestFailures.ToString().ToLower()
}

$renderedPipeline = $templateContent
foreach ($key in $replacementMap.Keys) {
  $renderedPipeline = $renderedPipeline.Replace($key, [string]$replacementMap[$key])
}

$gitAttributesContent = @(
  '# Preserve exact byte digests for evidence-hashed runtime files across core.autocrlf=true checkouts (e.g. windows-2022 agents).'
  'scripts/Invoke-MaesterAzureDevOpsRun.ps1 -text'
  'scripts/Maester.AssessmentEvidence.psm1 -text'
  'scripts/Install-LockedModules.ps1 -text'
  'runtime-packages.lock.json -text'
) -join "`n"
$gitAttributesContent += "`n"

$pipelineFiles = @(
  [pscustomobject]@{
    Path = '.gitattributes'
    Bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($gitAttributesContent)
  },
  [pscustomobject]@{
    Path = $pipelineRepoPath
    Bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($renderedPipeline)
  },
  [pscustomobject]@{
    Path = 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    Bytes = $runnerScriptBytes
  },
  [pscustomobject]@{
    Path = 'scripts/Maester.AssessmentEvidence.psm1'
    Bytes = $evidenceModuleBytes
  },
  [pscustomobject]@{
    Path = 'scripts/Install-LockedModules.ps1'
    Bytes = $moduleInstallerBytes
  },
  [pscustomobject]@{
    Path = 'runtime-packages.lock.json'
    Bytes = $moduleLockBytes
  }
)

$pushResult = [pscustomobject]@{
  Pushed     = $false
  Changed    = $false
  Branch     = $DefaultBranch
  Repository = $repositoryUrl
  CommitSha  = ''
}

$manualFilesPath = $null
if ($PushPipelineFiles) {
  # Same-name reused repository must NEVER receive a generated push before verifying
  # pipeline binding and non-mutating repository pipeline permissions.
  if (-not $repositoryCreatedByEnvironment) {
    $preflightRepoPipeline = Get-ADOPSPipeline -Project $AdoProject -Name $AdoPipelineName -Organization $AdoOrganization -ErrorAction Stop
    $preflightRepoPipelineId = 0
    if (-not $preflightRepoPipeline -or -not [int]::TryParse([string]$preflightRepoPipeline.id, [ref]$preflightRepoPipelineId) -or $preflightRepoPipelineId -le 0) {
      throw "ownership.reusedRepositoryPipelineMissing: Reused repository '$AdoRepositoryName' cannot receive generated pipeline files until pipeline '$AdoPipelineName' exists and is bound to it."
    }
    $null = Assert-AdoPipelineBinding `
      -Organization $AdoOrganization `
      -Project $AdoProject `
      -PipelineId $preflightRepoPipelineId `
      -ExpectedRepositoryId $repositoryId `
      -ExpectedYamlPath "/$pipelineRepoPath" `
      -TenantId $TenantId
    Set-AdoRepositoryAuthorizedForPipelines `
      -Organization $AdoOrganization `
      -Project $AdoProject `
      -ProjectId $projectId `
      -RepositoryId $repositoryId `
      -RepositoryName $AdoRepositoryName `
      -PipelineId $preflightRepoPipelineId `
      -OwnedResource $false `
      -TenantId $TenantId
  }

  try {
    $pushResult = Push-RepositoryFiles -RepositoryUrl $repositoryUrl -Branch $DefaultBranch -BearerToken $devOpsToken -Files $pipelineFiles
    if ($pushResult.Pushed) {
      Write-Host "Pipeline files pushed to repository '$AdoRepositoryName' branch '$DefaultBranch' (commit $($pushResult.CommitSha))."
    }
    elseif (-not $pushResult.Changed) {
      Write-Host "Pipeline files were already up to date at commit $($pushResult.CommitSha). No push was required."
    }
  }
  catch {
    $manualFilesPath = Join-Path -Path $projectRoot -ChildPath ("outputs/{0}-pipeline-files" -f $EnvironmentName)
    if (Test-Path -Path $manualFilesPath) {
      Remove-DirectoryQuiet -Path $manualFilesPath
    }
    New-Item -Path $manualFilesPath -ItemType Directory -Force | Out-Null

    foreach ($file in $pipelineFiles) {
      $target = Join-Path -Path $manualFilesPath -ChildPath $file.Path
      $targetDir = Split-Path -Path $target -Parent
      if (-not (Test-Path -Path $targetDir)) {
        New-Item -Path $targetDir -ItemType Directory -Force | Out-Null
      }
      if ($file.PSObject.Properties['Bytes'] -and $null -ne $file.Bytes) {
        [IO.File]::WriteAllBytes($target, [byte[]]$file.Bytes)
      }
      else {
        [IO.File]::WriteAllText($target, [string]$file.Content, [System.Text.UTF8Encoding]::new($false))
      }
    }

    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_PIPELINE_FILES_PUSHED' -Value 'false'
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_MANUAL_PIPELINE_FILES_PATH' -Value $manualFilesPath
    throw ("Automatic pipeline file push to repository '$AdoRepositoryName' failed. " +
      "Diagnostic files were written to '$manualFilesPath'. Setup stopped to prevent reusing or validating an older pipeline commit. " +
      "Error: $($_.Exception.Message)")
  }
}

if (-not $PushPipelineFiles) {
  Write-Host 'PushPipelineFiles=false, skipping automatic repository push.'
}

$expectedCommitSha = [string](Get-OptionalPropertyValue -InputObject $pushResult -PropertyNames @('CommitSha'))
if ($PushPipelineFiles -and $expectedCommitSha -notmatch '^[0-9a-fA-F]{40}$') {
  throw "Generated pipeline push did not return a valid 40-character Git commit SHA (got '$expectedCommitSha')."
}

Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_PIPELINE_FILES_PUSHED' -Value $pushResult.Pushed.ToString().ToLower()
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_PIPELINE_COMMIT_SHA' -Value $expectedCommitSha.ToLowerInvariant()
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_FAIL_ON_TEST_FAILURES' -Value $FailOnTestFailures.ToString().ToLower()
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_MANUAL_PIPELINE_FILES_PATH' -Value ''

$pipelineCreatedNow = $false
$pipeline = $ownedPipeline
if (-not $previousPipelineCreated) {
  try {
    $pipeline = Get-ADOPSPipeline -Project $AdoProject -Name $AdoPipelineName -Organization $AdoOrganization -ErrorAction Stop
  }
  catch {
    $pipeline = $null
  }
}

if (-not $pipeline) {
  Write-Host "Creating pipeline '$AdoPipelineName'..."
  $pipeline = New-ADOPSPipeline -Project $AdoProject -Name $AdoPipelineName -Repository $AdoRepositoryName -YamlPath "/$pipelineRepoPath" -Organization $AdoOrganization
  $pipelineCreatedNow = $true
}

$pipelineIdInt = 0
if (-not [int]::TryParse([string]$pipeline.id, [ref]$pipelineIdInt) -or $pipelineIdInt -le 0) {
  throw "Could not determine numeric pipeline id for '$AdoPipelineName'."
}
$pipelineCreatedByEnvironment = Resolve-AdoResourceOwnership `
  -PreviouslyCreatedByEnvironment $previousPipelineCreated `
  -PreviousResourceId $previousPipelineId `
  -CurrentResourceId ([string]$pipelineIdInt) `
  -CreatedNow $pipelineCreatedNow

Save-AdoResourceOwnership -IdKey 'AZDO_PIPELINE_ID' -CreatedKey 'AZDO_PIPELINE_CREATED' -Id $pipelineIdInt -Owned $pipelineCreatedByEnvironment

$null = Assert-AdoPipelineBinding `
  -Organization $AdoOrganization `
  -Project $AdoProject `
  -PipelineId $pipelineIdInt `
  -ExpectedRepositoryId $repositoryId `
  -ExpectedYamlPath "/$pipelineRepoPath" `
  -TenantId $TenantId

Set-AdoRepositoryAuthorizedForPipelines `
  -Organization $AdoOrganization `
  -Project $AdoProject `
  -ProjectId $projectId `
  -RepositoryId $repositoryId `
  -RepositoryName $AdoRepositoryName `
  -PipelineId $pipelineIdInt `
  -OwnedResource ([bool]$repositoryCreatedByEnvironment) `
  -TenantId $TenantId

$serviceConnectionAuthorized = Test-AdoServiceConnectionAuthorizedForPipelines `
  -Organization $AdoOrganization `
  -Project $AdoProject `
  -ServiceConnectionId $serviceConnectionId `
  -ServiceConnectionName $AdoServiceConnectionName `
  -PipelineId $pipelineIdInt `
  -OwnedResource ([bool]$serviceConnectionCreatedByEnvironment) `
  -TenantId $TenantId

Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_SERVICE_CONNECTION_AUTHORIZED' -Value $serviceConnectionAuthorized.ToString().ToLower()
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_PIPELINE_NAME' -Value $AdoPipelineName

$pipelineUrl = "https://dev.azure.com/$AdoOrganization/$AdoProject/_build?definitionId=$pipelineIdInt"
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_PIPELINE_URL' -Value $pipelineUrl

$validationResult = [pscustomobject]@{
  ValidationPassed = 'skipped'
  PipelineName     = $AdoPipelineName
  PipelineId       = [string]$pipelineIdInt
  RunId            = 'n/a'
  FinalState       = 'skipped'
  FinalResult      = 'skipped'
  RunUrl           = $pipelineUrl
  CompletedAt      = (Get-Date).ToString('o')
}

$expectedWorkloads = @('Graph')
if ($IncludeExchange) { $expectedWorkloads += @('ExchangeOnline', 'SecurityCompliance') }
if ($IncludeTeams) { $expectedWorkloads += 'Teams' }
if ($IncludeAzure) { $expectedWorkloads += 'Azure' }

if ($ValidatePipelineRun) {
  Write-Host 'Starting and validating initial Azure DevOps pipeline run...'
  $expectedSourceHashes = Get-MaesterEvidenceSource -ScriptsRoot $PSScriptRoot -LockPath (Join-Path $projectRoot 'runtime-packages.lock.json')
  $validationStartedAt = [datetimeoffset]::UtcNow
  $validationResult = & "$PSScriptRoot\Invoke-PipelineValidation.ps1" `
    -AdoOrganization $AdoOrganization `
    -AdoProject $AdoProject `
    -PipelineName $AdoPipelineName `
    -ExpectedPipelineId $pipelineIdInt `
    -ExpectedRepositoryId $repositoryId `
    -ExpectedYamlPath "/$pipelineRepoPath" `
    -ExpectedCommitSha $expectedCommitSha.ToLowerInvariant() `
    -ExpectedSource $expectedSourceHashes `
    -ExpectedTenantId $TenantId `
    -ExpectedClientId $aadApplication.AppId `
    -ExpectedSubscriptionId $SubscriptionId `
    -ExpectedWorkloads $expectedWorkloads `
    -ExpectStorage ([bool](-not [string]::IsNullOrWhiteSpace($storageResource.name))) `
    -ExpectWebApp ([bool]$includeWebApp) `
    -ExpectMail ([bool]$mailConfig.Enabled) `
    -StorageAccountName $storageResource.name `
    -NotBefore $validationStartedAt `
    -Branch $DefaultBranch `
    -TimeoutMinutes 30 `
    -SubscriptionId $SubscriptionId `
    -TenantId $TenantId `
    -PassThru

  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_LAST_PIPELINE_RUN_ID' -Value ([string]$validationResult.RunId)
  if ($validationResult.RunUrl) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AZDO_LAST_PIPELINE_RUN_URL' -Value $validationResult.RunUrl
  }
}
$summaryDir = Join-Path -Path $projectRoot -ChildPath 'outputs'
if (-not (Test-Path -Path $summaryDir)) {
  New-Item -Path $summaryDir -ItemType Directory -Force | Out-Null
}

$summaryPath = Join-Path -Path $summaryDir -ChildPath ("{0}-setup-summary.md" -f $EnvironmentName)
$summaryLines = @()
$summaryLines += '# Deployment and Validation Summary'
$summaryLines += ''
$summaryLines += "Generated: $(Get-Date -Format u)"
$summaryLines += "Environment: $EnvironmentName"
$summaryLines += "Subscription: $SubscriptionId"
$summaryLines += "Resource group: $ResourceGroupName"
$summaryLines += "Azure DevOps organization: $AdoOrganization"
$summaryLines += "Azure DevOps project: $AdoProject"
$summaryLines += "Azure DevOps repository: $AdoRepositoryName"
$summaryLines += "Azure DevOps repository id: $repositoryId"
$summaryLines += "Azure DevOps pipeline: $AdoPipelineName"
$summaryLines += "Azure DevOps pipeline id: $($pipeline.id)"
$summaryLines += "Azure DevOps pipeline url: $pipelineUrl"
$summaryLines += "Azure DevOps service connection: $AdoServiceConnectionName"
$summaryLines += "Azure DevOps service connection id: $serviceConnectionId"
$summaryLines += "Workload identity app display name: $workloadIdentityDisplayName"
$summaryLines += "Workload identity appId: $($aadApplication.AppId)"
$summaryLines += "Workload identity app objectId: $($aadApplication.Id)"
$summaryLines += "Workload identity service principal objectId: $($servicePrincipal.Id)"
$summaryLines += "Repository auto-create enabled: $($CreateRepositoryIfMissing.ToString().ToLower())"
$summaryLines += "Pipeline auto-push enabled: $($PushPipelineFiles.ToString().ToLower())"
$summaryLines += "Pipeline validation enabled: $($ValidatePipelineRun.ToString().ToLower())"
$summaryLines += "Fail pipeline step on Maester failed tests: $($FailOnTestFailures.ToString().ToLower())"
$summaryLines += "Pipeline files push result: $($pushResult.Pushed.ToString().ToLower())"
$summaryLines += "Pipeline commit SHA: $(if ($expectedCommitSha) { $expectedCommitSha.ToLowerInvariant() } else { 'n/a' })"
$summaryLines += "Graph consent gate action: $($consentDecision.Action)"
$summaryLines += "Mail delivery enabled: $($mailConfig.Enabled.ToString().ToLower())"
$summaryLines += "Mail sender: $(if ($mailConfig.MailSender) { $mailConfig.MailSender } else { 'n/a' })"
$summaryLines += "Manual pipeline files path: $(if ($manualFilesPath) { $manualFilesPath } else { 'n/a' })"
$summaryLines += "Schedule cron: $ScheduleCron"
$summaryLines += "Default branch: $DefaultBranch"
$summaryLines += "Include web app: $($includeWebApp.ToString().ToLower())"
$summaryLines += "Include Exchange: $([bool]$IncludeExchange)"
$summaryLines += "Include Teams: $([bool]$IncludeTeams)"
$summaryLines += "Include Azure: $([bool]$IncludeAzure)"
$summaryLines += "Permission profile: $PermissionProfile"
$summaryLines += "Azure RBAC scopes: $(@($AzureScopes) -join ';')"
$summaryLines += "Exchange setup status: $exchangeSetupStatus"
$summaryLines += "Teams setup status: $teamsSetupStatus"
$summaryLines += "Azure setup status: $azureSetupStatus"
$summaryLines += "Security group object id: $(if ($SecurityGroupObjectId) { $SecurityGroupObjectId } else { 'n/a' })"
$summaryLines += "Security group display name: $(if ($SecurityGroupDisplayName) { $SecurityGroupDisplayName } else { 'n/a' })"
$summaryLines += ''
$summaryLines += '## Resources Created'
$summaryLines += "- Storage Account: $($storageResource.name)"
$summaryLines += "- Web App: $(if ($webAppResource) { $webAppResource.name } else { 'not deployed' })"
$summaryLines += ''
$summaryLines += '## Role Assignments Created'
$summaryLines += "- Base Azure role assignment ids: $($deploymentValues['AZDO_BASE_ROLE_ASSIGNMENT_IDS'])"
$summaryLines += "- Workload app role assignment receipts: $($deploymentValues['AZDO_CREATED_APP_ROLE_ASSIGNMENTS'])"
$summaryLines += "- Teams role assignment ids: $($deploymentValues['TEAMS_READER_ROLE_ASSIGNMENT_IDS'])"
$summaryLines += "- Azure role assignment ids: $($deploymentValues['AZURE_ROLE_ASSIGNMENT_IDS'])"
$summaryLines += ''
$summaryLines += '## Validation Results'
$summaryLines += "- Initial pipeline run status: $($validationResult.FinalResult)"
$summaryLines += "- Initial pipeline run id: $($validationResult.RunId)"
$summaryLines += "- Initial pipeline run url: $($validationResult.RunUrl)"
$summaryLines += "- Validation completed at: $($validationResult.CompletedAt)"

Set-Content -Path $summaryPath -Value ($summaryLines -join [Environment]::NewLine) -Encoding utf8
Write-Host "Deployment summary written to: $summaryPath"








