#Requires -Version 7.6
# Setup-only helpers. Never copied into the federated assessment runtime.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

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
    [string]$TenantId,

    [switch]$ExactPermissionInventory,
    [switch]$ExactEndpointInventory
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

  if ($ExactPermissionInventory -or $ExactEndpointInventory) {
    # Retain the wire JSON: Invoke-RestMethod can normalize duplicate names
    # before the exact-object decoder has a chance to reject them.
    $response = Invoke-WebRequest @invokeParams -SkipHttpErrorCheck -MaximumRedirection 0
    # A range contradicts a complete response even on HTTP 200. Inspect
    # header names before decoding so empty or null values cannot hide it.
    $continuation = $false
    foreach ($header in $response.Headers.GetEnumerator()) {
      if ($header.Key -ieq 'Content-Range') { throw 'Azure DevOps exact inventory cannot accept Content-Range.' }
      if ($header.Key -ieq 'x-ms-continuationtoken') { $continuation = $true }
    }
    return [pscustomobject]@{
      StatusCode = [int]$response.StatusCode
      Content = $response.Content
      ContinuationToken = $continuation
    }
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
    $response | ConvertTo-Json -Depth 50
  }

  return [pscustomobject]@{
    StatusCode = [int]$responseStatus
    Content    = $content
    ContinuationToken = $(if ($responseHeaders) { $responseHeaders['x-ms-continuationtoken'] } else { $null })
  }
}


function Get-MaesterAdoProperty {
  param($Object, [string]$Name, $Default = $null)
  if ($null -eq $Object) { return $Default }
  if ($Object -is [Collections.IDictionary]) { if ($Object.Contains($Name)) { return ,$Object[$Name] } }
  elseif ($Object.PSObject.Properties[$Name]) { return ,$Object.$Name }
  return $Default
}
function Assert-MaesterAdoGuid {
  param([string]$Value, [string]$Name)
  $guid = [guid]::Empty
  if (-not [guid]::TryParse($Value, [ref]$guid) -or $guid -eq [guid]::Empty) { throw "$Name must be a non-empty GUID." }
}
function Assert-MaesterEndpointObject {
  param($Object)
  if ($Object -isnot [Collections.IDictionary]) { throw 'Incomplete Azure DevOps endpoint inventory object.' }
  foreach ($key in $Object.psbase.Keys) {
    if ($key -iin @('error','errors','@odata.nextLink','nextLink','continuationToken')) {
      throw 'Azure DevOps endpoint inventory contains an error or continuation member.'
    }
  }
}

function Read-MaesterEndpointResponse {
  param($Response, [switch]$BindingWrite)
  if ($Response.StatusCode -ne 200 -or (Get-MaesterAdoProperty $Response 'ContinuationToken')) {
    throw 'Azure DevOps endpoint inventory requires HTTP 200 without continuation.'
  }
  try { $item = ConvertFrom-MaesterExactJsonObject -Json $Response.Content }
  catch { throw 'Azure DevOps endpoint inventory is not an exact JSON object.' }
  Assert-MaesterEndpointObject $item
  if ($BindingWrite) {
    # This ID is provisional. Only the independent snapshot can complete the intent.
    if ($item['id'] -isnot [string]) { throw 'Azure DevOps endpoint binding returned no exact identifier.' }
    return $item
  }

  $rows = $item['value']
  if ($rows -isnot [array] -or ($item.Contains('count') -and
      (($item['count'] -isnot [int] -and $item['count'] -isnot [long]) -or $item['count'] -ne $rows.Length))) {
    throw 'Incomplete Azure DevOps endpoint inventory array or count.'
  }
  foreach ($row in $rows) {
    # Check shapes before PowerShell can project a field across an array or
    # coerce a null inventory row into apparent absence.
    Assert-MaesterEndpointObject $row
    Assert-MaesterEndpointObject $row['data']
    Assert-MaesterEndpointObject $row['authorization']
    $parameters = $row['authorization']['parameters']
    Assert-MaesterEndpointObject $parameters
    $references = $row['serviceEndpointProjectReferences']
    if ($row['id'] -isnot [string] -or $row['name'] -isnot [string] -or $row['type'] -isnot [string] -or
        $row['url'] -isnot [string] -or $row['isReady'] -isnot [bool] -or $row['isShared'] -isnot [bool] -or
        $row['data']['subscriptionId'] -isnot [string] -or $row['data']['isDraft'] -isnot [bool] -or
        $row['authorization']['scheme'] -isnot [string] -or $parameters['tenantid'] -isnot [string] -or
        $parameters['workloadIdentityFederationIssuer'] -isnot [string] -or
        $parameters['workloadIdentityFederationSubject'] -isnot [string] -or
        ($parameters.Contains('serviceprincipalid') -and $parameters['serviceprincipalid'] -isnot [string]) -or
        ($parameters.Contains('scope') -and $parameters['scope'] -isnot [string]) -or
        $references -isnot [array] -or $references.Length -ne 1) {
      throw 'Incomplete Azure DevOps endpoint inventory row.'
    }
    Assert-MaesterEndpointObject $references[0]
    Assert-MaesterEndpointObject $references[0]['projectReference']
    if ($references[0]['projectReference']['id'] -isnot [string]) { throw 'Incomplete Azure DevOps endpoint inventory project.' }
  }
  return [pscustomobject]@{ value = $rows }
}

function Invoke-MaesterAdoRequest {
  param([string]$Uri, [string]$TenantId, [string]$Method = 'GET', $Body)
  $parameters = @{ Method = $Method; Uri = $Uri; TenantId = $TenantId }
  if ($null -ne $Body) { $parameters.Payload = $Body | ConvertTo-Json -Depth 40 -Compress }
  $permissionRead = $Method -ceq 'GET' -and $Uri -cmatch '/_apis/pipelines/pipelinePermissions/(endpoint|repository)/[0-9a-fA-F.-]+\?api-version=7\.1-preview\.1\z'
  if ($permissionRead) { $parameters.ExactPermissionInventory = $true }
  $endpointRead = $Method -ceq 'GET' -and $Uri -cmatch '/_apis/serviceendpoint/endpoints\?endpointNames=[^&]+&api-version=7\.1\z'
  $bindingWrite = $Method -ceq 'PUT' -and $Uri -cmatch '/_apis/serviceendpoint/endpoints/[^/?]+\?api-version=7\.1\z'
  if ($endpointRead -or $bindingWrite) { $parameters.ExactEndpointInventory = $true }
  $response = Invoke-AdoRestMethod @parameters
  if ($endpointRead -or $bindingWrite) { return Read-MaesterEndpointResponse $response -BindingWrite:$bindingWrite }
  if ($permissionRead) {
    if ($response.StatusCode -ne 200 -or (Get-MaesterAdoProperty $response 'ContinuationToken')) {
      throw 'Azure DevOps pipeline authorization inventory requires HTTP 200 without continuation.'
    }
    try { return ConvertFrom-MaesterExactJsonObject -Json $response.Content }
    catch { throw 'Azure DevOps pipeline authorization inventory is not an exact JSON object.' }
  }
  if ($response.StatusCode -lt 200 -or $response.StatusCode -ge 300 -or [string]::IsNullOrWhiteSpace($response.Content)) {
    throw "Azure DevOps $Method failed or returned no inventory: $Uri (HTTP $($response.StatusCode))."
  }
  if ((Get-MaesterAdoProperty $response 'ContinuationToken')) { throw 'Azure DevOps inventory is incomplete; continuation must be resolved before planning.' }
  return ($response.Content | ConvertFrom-Json)
}
function Get-MaesterAdoCollection {
  param([string]$Uri, [string]$TenantId, [switch]$Graph)
  $response = if ($Graph) { Invoke-GraphRestRequest -Method GET -Uri $Uri } else { Invoke-MaesterAdoRequest -Uri $Uri -TenantId $TenantId }
  if ($null -eq $response -or -not $response.PSObject.Properties['value'] -or $response.value -isnot [array]) { throw "Incomplete identity inventory: $Uri" }
  foreach ($name in @('@odata.nextLink', 'nextLink', 'continuationToken')) {
    if (Get-MaesterAdoProperty $response $name) { throw "Paginated identity inventory must be completed before planning: $Uri" }
  }
  return @($response.value)
}
function Get-MaesterAdoCredentialMetadata {
  param($Object, [string]$OwnerType)
  foreach ($type in @('keyCredentials', 'passwordCredentials')) {
    if ($null -eq $Object -or -not $Object.PSObject.Properties[$type] -or $Object.$type -isnot [array]) {
      throw "Runtime $OwnerType response is missing its $type inventory."
    }
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($credential in $Object.$type) {
      $keyId = [guid]::Empty
      if ($null -eq $credential -or -not $credential.PSObject.Properties['keyId'] -or
          $credential.keyId -isnot [string] -or
          -not [guid]::TryParse($credential.keyId, [ref]$keyId) -or $keyId -eq [guid]::Empty -or
          -not $ids.Add($keyId.ToString())) {
        throw "Runtime $OwnerType $type inventory contains a missing, invalid or duplicate keyId."
      }
      foreach ($dateName in @('startDateTime', 'endDateTime')) {
        $parsedDate = [DateTimeOffset]::MinValue
        if (-not $credential.PSObject.Properties[$dateName] -or
            ($credential.$dateName -isnot [string] -and $credential.$dateName -isnot [datetime] -and $credential.$dateName -isnot [DateTimeOffset]) -or
            -not [DateTimeOffset]::TryParse([string]$credential.$dateName, [ref]$parsedDate)) {
          throw "Runtime $OwnerType $type inventory contains a missing or invalid $dateName."
        }
      }
      # Deliberately exclude secretText, certificate material, hints and display names.
      [ordered]@{
        ownerType = $OwnerType; type = $type; keyId = $keyId.ToString()
        startDateTime = ([DateTimeOffset]::Parse([string]$credential.startDateTime)).ToUniversalTime().ToString('o')
        endDateTime = ([DateTimeOffset]::Parse([string]$credential.endDateTime)).ToUniversalTime().ToString('o')
      }
    }
  }
}

function Get-MaesterAdoBootstrapSnapshot {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName, [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$Organization, [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$RepositoryName, [Parameter(Mandatory)][string]$ServiceConnectionName,
    [string]$ExpectedServiceConnectionId, [string]$ExpectedApplicationId,
    [string]$ExpectedApplicationObjectId, [string]$ExpectedPrincipalObjectId,
    [string]$SubscriptionName, [string[]]$SetupScopes = @('Application.Read.All','AppRoleAssignment.ReadWrite.All','Directory.Read.All','Application.ReadWrite.All'), [bool]$CreateRepositoryIfMissing = $true
  )
  Assert-MaesterAdoGuid $TenantId TenantId; Assert-MaesterAdoGuid $SubscriptionId SubscriptionId
  foreach ($name in @('ExpectedServiceConnectionId','ExpectedApplicationId','ExpectedApplicationObjectId','ExpectedPrincipalObjectId')) {
    $value = Get-Variable -Name $name -ValueOnly
    if ($value) { Assert-MaesterAdoGuid $value $name }
  }
  if ($Organization -notmatch '^[A-Za-z0-9][A-Za-z0-9-]*$') { throw 'Use an exact Azure DevOps organization name.' }
  foreach ($value in @($Project, $RepositoryName, $ServiceConnectionName, $ResourceGroupName, $EnvironmentName)) {
    if ([string]::IsNullOrWhiteSpace($value) -or $value -match '[\r\n]') { throw 'Explicit single-line bootstrap target names are required.' }
  }
  # Resolve the organization independently of endpoint-provided trust strings.
  # ConnectionData.instanceId is the authoritative host instance identifier.
  $connectionData = Invoke-MaesterAdoRequest -Uri "https://dev.azure.com/$Organization/_apis/connectionData?api-version=7.1-preview.1" -TenantId $TenantId
  Assert-MaesterAdoGuid ([string](Get-MaesterAdoProperty $connectionData 'instanceId' '')) OrganizationId
  $organizationId = ([guid]$connectionData.instanceId).ToString()
  $projectEncoded = [uri]::EscapeDataString($Project)
  $root = "https://dev.azure.com/$Organization/$projectEncoded/_apis"
  $projectInfo = Invoke-MaesterAdoRequest -Uri "https://dev.azure.com/$Organization/_apis/projects/${projectEncoded}?api-version=7.1" -TenantId $TenantId
  Assert-MaesterAdoGuid ([string]$projectInfo.id) ProjectId
  if ($projectInfo.name -cne $Project -or $projectInfo.state -ine 'wellFormed') { throw 'The exact Azure DevOps project must exist and be well formed.' }
  $repositories = @(Get-MaesterAdoCollection -Uri "$root/git/repositories?api-version=7.1" -TenantId $TenantId | Where-Object { $_.name -ceq $RepositoryName })
  $connections = @(Get-MaesterAdoCollection -Uri "$root/serviceendpoint/endpoints?endpointNames=$([uri]::EscapeDataString($ServiceConnectionName))&api-version=7.1" -TenantId $TenantId)
  if ($repositories.Count -gt 1 -or $connections.Count -gt 1) { throw 'Repository or service connection inventory is ambiguous.' }
  $repository = if ($repositories.Count) { $repositories[0] } else { $null }
  $endpoint = if ($connections.Count) { $connections[0] } else { $null }
  if ($repository) {
    Assert-MaesterAdoGuid ([string]$repository.id) RepositoryId
    if ($repository.project.id -ine $projectInfo.id) { throw 'Repository does not belong to the selected project.' }
    $cloneUri = $null
    if (-not [uri]::TryCreate([string]$repository.remoteUrl, [UriKind]::Absolute, [ref]$cloneUri) -or
        $cloneUri.Scheme -cne 'https' -or $cloneUri.Host -cne 'dev.azure.com' -or $cloneUri.Port -ne 443 -or
        $cloneUri.UserInfo -or $cloneUri.Query -or $cloneUri.Fragment) { throw 'Repository clone URL is not the selected official Azure DevOps destination.' }
    $segments = @($cloneUri.AbsolutePath.Trim('/').Split('/') | ForEach-Object { [uri]::UnescapeDataString($_) })
    if ($segments.Count -ne 4 -or $segments[0] -cne $Organization -or $segments[1] -notin @($Project, [string]$projectInfo.id) -or
        $segments[2] -cne '_git' -or $segments[3] -notin @($RepositoryName, [string]$repository.id)) { throw 'Repository clone URL differs from the selected organization, project or repository.' }

  }
  if ($ExpectedServiceConnectionId -and (-not $endpoint -or $endpoint.id -ine $ExpectedServiceConnectionId)) { throw 'The selected service connection differs from the recorded exact endpoint.' }
  $clientId = ''
  if ($endpoint) {
    Assert-MaesterAdoGuid ([string]$endpoint.id) ServiceConnectionId
    if ($endpoint.name -cne $ServiceConnectionName -or $endpoint.type -ine 'azurerm' -or
        $endpoint.authorization.scheme -cne 'WorkloadIdentityFederation' -or
        $endpoint.authorization.parameters.tenantid -ine $TenantId -or $endpoint.data.subscriptionId -ine $SubscriptionId -or
        $endpoint.url -cne 'https://management.azure.com/') { throw 'Service connection type, scheme, tenant or subscription differs from the selected target.' }
    if ((Get-MaesterAdoProperty $endpoint 'isShared') -isnot [bool] -or $endpoint.isShared -ne $false) { throw 'The runtime service connection must be explicitly nonshared.' }
    $refs = @($endpoint.serviceEndpointProjectReferences)
    if ($refs.Count -ne 1 -or $refs[0].projectReference.id -ine $projectInfo.id) { throw 'The runtime service connection must belong only to the selected project.' }
    $clientId = [string](Get-MaesterAdoProperty $endpoint.authorization.parameters 'serviceprincipalid' '')
    if ($clientId) { Assert-MaesterAdoGuid $clientId RuntimeApplicationId }
  }
  if ($ExpectedApplicationId -and $clientId -and $clientId -ine $ExpectedApplicationId) { throw 'The service connection references a different runtime application.' }
  $displayName = "sc-app-maester-$($EnvironmentName.ToLowerInvariant())"
  $appFilter = if ($clientId) { "appId eq '$clientId'" } elseif ($ExpectedApplicationId) { "appId eq '$ExpectedApplicationId'" } else { "displayName eq '$($displayName.Replace("'", "''"))'" }
  $apps = @(Get-MaesterAdoCollection -Graph -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=$([uri]::EscapeDataString($appFilter))&`$select=id,appId,displayName,signInAudience,passwordCredentials,keyCredentials,identifierUris,groupMembershipClaims,web")
  if ($apps.Count -gt 1) { throw 'Runtime application inventory is ambiguous.' }
  $app = if ($apps.Count) { $apps[0] } else { $null }
  if (($clientId -or $ExpectedApplicationId -or $ExpectedApplicationObjectId) -and -not $app) { throw 'The recorded runtime application is missing; never replace it by display name.' }
  if ($app) {
    Assert-MaesterAdoGuid ([string]$app.id) ApplicationObjectId; Assert-MaesterAdoGuid ([string]$app.appId) ApplicationId
    if ($app.appId -ieq (Get-MaesterGraphSetupClientId -TenantId $TenantId)) { throw 'The runtime application must be separate from the authenticated setup client.' }
    if ($app.signInAudience -cne 'AzureADMyOrg' -or
        ($clientId -and $app.appId -ine $clientId) -or
        ($ExpectedApplicationId -and $app.appId -ine $ExpectedApplicationId) -or
        ($ExpectedApplicationObjectId -and $app.id -ine $ExpectedApplicationObjectId)) { throw 'Runtime application is not the exact selected single-tenant application.' }
  }
  $principals = @(if ($app) { Get-MaesterAdoCollection -Graph -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$($app.appId)'&`$select=id,appId,displayName,servicePrincipalType,appOwnerOrganizationId,passwordCredentials,keyCredentials" })
  if ($principals.Count -gt 1) { throw 'Runtime service principal inventory is ambiguous.' }
  $principal = if ($principals.Count) { $principals[0] } else { $null }
  if ($ExpectedPrincipalObjectId -and (-not $principal -or $principal.id -ine $ExpectedPrincipalObjectId)) { throw 'Runtime principal differs from the recorded exact identity.' }
  if ($principal) {
    Assert-MaesterAdoGuid ([string]$principal.id) PrincipalObjectId
    if ($principal.appId -ine $app.appId -or $principal.appOwnerOrganizationId -ine $TenantId -or $principal.servicePrincipalType -cne 'Application') { throw 'Runtime principal must be the tenant-owned Application service principal.' }
  }
  $credentialMetadata = @(
    if ($app) { Get-MaesterAdoCredentialMetadata -Object $app -OwnerType application }
    if ($principal) { Get-MaesterAdoCredentialMetadata -Object $principal -OwnerType servicePrincipal }
  )
  $existingAppRoles = @(); $existingDirectoryRoles = @()
  if ($principal) {
    $existingAppRoles = @(Get-MaesterAdoCollection -Graph -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$($principal.id)/appRoleAssignments?`$top=999")
    foreach ($assignment in $existingAppRoles) {
      if ($assignment.principalId -ine $principal.id -or -not $assignment.id -or -not $assignment.resourceId -or -not $assignment.appRoleId) { throw 'Incomplete or unexpected existing application role assignment.' }
      $resource = Invoke-GraphRestRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$($assignment.resourceId)?`$select=id,appId,displayName,appRoles"
      if ($resource.id -ine $assignment.resourceId) { throw 'Existing application role resource could not be verified.' }
      $roles = @($resource.appRoles | Where-Object { $_.id -ieq $assignment.appRoleId })
      if ($roles.Count -ne 1) { throw 'Existing application role cannot be resolved for bootstrap review.' }
      $assignment | Add-Member -NotePropertyName resolvedPermission -NotePropertyValue ([ordered]@{ resource = $resource.displayName; resourceAppId = $resource.appId; role = $roles[0].value }) -Force
    }
    $existingDirectoryRoles = @(Get-MaesterAdoCollection -Graph -Uri "https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments?`$filter=principalId eq '$($principal.id)'&`$expand=roleDefinition")
    foreach ($role in $existingDirectoryRoles) {
      if ($role.principalId -ine $principal.id -or -not $role.id -or -not $role.roleDefinitionId -or -not $role.directoryScopeId -or -not $role.roleDefinition.displayName) { throw 'Incomplete directory-role inventory for bootstrap review.' }
    }
  }
  $federations = @(if ($app) { Get-MaesterAdoCollection -Graph -Uri "https://graph.microsoft.com/v1.0/applications/$($app.id)/federatedIdentityCredentials?`$select=id,name,issuer,subject,audiences" })
  $issuer = if ($endpoint) { [string](Get-MaesterAdoProperty $endpoint.authorization.parameters 'workloadIdentityFederationIssuer' '') } else { '' }
  $subject = if ($endpoint) { [string](Get-MaesterAdoProperty $endpoint.authorization.parameters 'workloadIdentityFederationSubject' '') } else { '' }
  if ($endpoint -and ([string]::IsNullOrWhiteSpace($issuer) -or [string]::IsNullOrWhiteSpace($subject))) { throw 'The selected endpoint did not return a complete federation issuer and subject.' }
  if ($endpoint) {
    $issuerUri = $null
    if (-not [uri]::TryCreate($issuer, [UriKind]::Absolute, [ref]$issuerUri) -or $issuerUri.Scheme -cne 'https' -or
        $issuerUri.Port -ne 443 -or $issuerUri.UserInfo -or $issuerUri.Query -or $issuerUri.Fragment -or
        $issuerUri.Host -notin @('vstoken.dev.azure.com', 'login.microsoftonline.com')) { throw 'Unrecognized Azure DevOps workload federation issuer.' }
    if ($issuerUri.Host -ceq 'vstoken.dev.azure.com') {
      if ($issuer -cne "https://vstoken.dev.azure.com/$organizationId" -or $subject -cne "sc://$Organization/$Project/$ServiceConnectionName") {
        throw 'Legacy federation does not bind the selected organization, project and service connection.'
      }
    } else {
      # Microsoft Entra owns the opaque prefix. Bind its stable ADO suffix to the
      # independently read organization and exact endpoint; never synthesize it.
      $suffix = "/sc/$organizationId/$(([guid]$endpoint.id).ToString())"
      if ($issuer -cne "https://login.microsoftonline.com/$(([guid]$TenantId).ToString())/v2.0" -or
          $subject -match '[\s\x00-\x1f\x7f]' -or -not $subject.EndsWith($suffix, [StringComparison]::Ordinal) -or
          $subject.Length -le $suffix.Length) {
        throw 'Microsoft Entra federation does not bind the selected tenant, organization and exact service connection.'
      }
    }
  }
  $safeFederations = @(); $federationIds = @{}; $federationNames = @{}; $federationTrusts = @{}
  foreach ($f in $federations) {
    foreach ($property in @('id','name','issuer','subject')) {
      if ((Get-MaesterAdoProperty $f $property) -isnot [string] -or [string]::IsNullOrWhiteSpace($f.$property)) { throw 'Malformed existing federation inventory.' }
    }
    if ($f.audiences -isnot [array] -or $f.audiences.Count -ne 1 -or $f.audiences[0] -isnot [string] -or [string]::IsNullOrWhiteSpace($f.audiences[0])) { throw 'Malformed existing federation audience inventory.' }
    $trust = $f.issuer + [char]0 + $f.subject
    if ($federationIds.ContainsKey($f.id) -or $federationNames.ContainsKey($f.name) -or $federationTrusts.ContainsKey($trust)) { throw 'Ambiguous duplicate existing federation inventory.' }
    $federationIds[$f.id] = $true; $federationNames[$f.name] = $true; $federationTrusts[$trust] = $true
    $safeFederations += [pscustomobject][ordered]@{ id = $f.id; name = $f.name; issuer = $f.issuer; subject = $f.subject; audiences = @($f.audiences) }
  }
  $federations = @($safeFederations | Sort-Object id)
  $matching = @($federations | Where-Object { $_.issuer -ceq $issuer -and $_.subject -ceq $subject })
  if ($matching.Count -gt 1 -or ($matching.Count -eq 1 -and (@($matching[0].audiences).Count -ne 1 -or $matching[0].audiences[0] -cne 'api://AzureADTokenExchange'))) { throw 'Federated trust is ambiguous or has an unexpected audience.' }
  # Only nonsecret identity/binding fields may enter a displayed approval plan.
  $safeProject = [pscustomobject][ordered]@{ id = $projectInfo.id; name = $projectInfo.name; state = $projectInfo.state }
  $safeRepository = if ($repository) { [pscustomobject][ordered]@{ id = $repository.id; name = $repository.name; project = $safeProject; remoteUrl = $repository.remoteUrl; defaultBranch = (Get-MaesterAdoProperty $repository 'defaultBranch' '') } } else { $null }
  $safeApplication = if ($app) { [pscustomobject][ordered]@{ id = $app.id; appId = $app.appId; displayName = $app.displayName; signInAudience = $app.signInAudience; configuration = Get-MaesterApplicationCreationBaseline $app } } else { $null }
  $safePrincipal = if ($principal) { [pscustomobject][ordered]@{ id = $principal.id; appId = $principal.appId; displayName = $principal.displayName; servicePrincipalType = $principal.servicePrincipalType; appOwnerOrganizationId = $principal.appOwnerOrganizationId } } else { $null }
  $safeEndpoint = if ($endpoint) {
    $data = [ordered]@{}
    foreach ($field in @('subscriptionId','subscriptionName','environment','scopeLevel','creationMode','isDraft')) {
      $present = if ($endpoint.data -is [Collections.IDictionary]) { $endpoint.data.Contains($field) }
        else { $endpoint.data.PSObject.Properties[$field] }
      if ($present) { $data[$field] = $endpoint.data.$field }
    }
    [pscustomobject][ordered]@{
      id = $endpoint.id; name = $endpoint.name; type = $endpoint.type; url = $endpoint.url
      isReady = $endpoint.isReady; isShared = $endpoint.isShared; data = [pscustomobject]$data
      authorization = [pscustomobject][ordered]@{ scheme = $endpoint.authorization.scheme; parameters = [pscustomobject][ordered]@{
        tenantid = $TenantId; serviceprincipalid = $clientId; scope = [string](Get-MaesterAdoProperty $endpoint.authorization.parameters 'scope' '')
        workloadIdentityFederationIssuer = $issuer; workloadIdentityFederationSubject = $subject
      } }
      serviceEndpointProjectReferences = @([pscustomobject]@{ name = $ServiceConnectionName; projectReference = [pscustomobject]@{ id = $projectInfo.id; name = $projectInfo.name } })
    }
  } else { $null }
  $endpointBindingReceipt = $null
  if ($endpoint) {
    $endpointBindingReceipt = Get-MaesterEndpointBindingState $endpoint
  }
  [pscustomobject][ordered]@{ endpointBindingReceipt = $endpointBindingReceipt; organization = [pscustomobject][ordered]@{ id = $organizationId; name = $Organization }; project = $safeProject; repository = $safeRepository; endpoint = $safeEndpoint; application = $safeApplication; principal = $safePrincipal
    credentialMetadata = @($credentialMetadata | Sort-Object ownerType,type,keyId)
    existingAppRoles = @($existingAppRoles | ForEach-Object { [ordered]@{ id = $_.id; principalId = $_.principalId; resourceId = $_.resourceId; appRoleId = $_.appRoleId; resolvedPermission = $_.resolvedPermission } } | Sort-Object { $_.id })
    existingDirectoryRoles = @($existingDirectoryRoles | ForEach-Object { [ordered]@{ id = $_.id; principalId = $_.principalId; roleDefinitionId = $_.roleDefinitionId; directoryScopeId = $_.directoryScopeId; roleName = $_.roleDefinition.displayName } } | Sort-Object { $_.id })
    inventoryLimits = @('Inherited/group-based directory access, Azure RBAC outside the selected deployment scope and workload-specific Exchange/Teams RBAC are not fully enumerated here. New federation can exercise every existing permission of this application, including those outside the inventoried Graph roles. All existing passwords, keys and federations retain access.')
    federations = $federations; matchingFederation = $matching; issuer = $issuer; subject = $subject; root = $root
    scope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName"; displayName = $displayName
  }
}
function Get-MaesterAdoBootstrapPlan {
  param([Parameter(Mandatory)][hashtable]$Parameters)
  $s = Get-MaesterAdoBootstrapSnapshot @Parameters
  $operator = Invoke-GraphRestRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/me?$select=id,userPrincipalName'
  if ($operator.userPrincipalName -ine $env:MAESTER_SETUP_ACCOUNT) { throw 'Bootstrap requires the explicitly selected setup account.' }
  $ops = [Collections.Generic.List[object]]::new()
  if (-not $s.repository) {
    if (-not $Parameters.CreateRepositoryIfMissing) { throw 'The selected repository is missing and repository creation is disabled.' }
    $ops.Add(@{ method = 'POST'; uri = "$($s.root)/git/repositories?api-version=7.1"; body = @{ name = $Parameters.RepositoryName; project = @{ id = $s.project.id } }; kind = 'Repository' })
  }
  if (-not $s.endpoint) {
    $body = @{ name = $Parameters.ServiceConnectionName; type = 'AzureRM'; url = 'https://management.azure.com/'; isShared = $false; isReady = $true
      data = @{ subscriptionId = $Parameters.SubscriptionId; subscriptionName = $Parameters.SubscriptionName; environment = 'AzureCloud'; scopeLevel = 'Subscription'; creationMode = 'Manual'; isDraft = $true }
      authorization = @{ scheme = 'WorkloadIdentityFederation'; parameters = @{ tenantid = $Parameters.TenantId; scope = $s.scope } }
      serviceEndpointProjectReferences = @(@{ name = $Parameters.ServiceConnectionName; projectReference = @{ id = $s.project.id; name = $s.project.name } }) }
    $ops.Add(@{ method = 'POST'; uri = "$($s.root)/serviceendpoint/endpoints?api-version=7.1"; body = $body; kind = 'Endpoint' })
  }
  if (-not $s.application) {
    $ops.Add(@{ method = 'POST'; uri = 'https://graph.microsoft.com/v1.0/applications'; body = @{ displayName = $s.displayName; signInAudience = 'AzureADMyOrg'; identifierUris = @(); groupMembershipClaims = $null; web = @{ redirectUris = @(); implicitGrantSettings = @{ enableIdTokenIssuance = $false; enableAccessTokenIssuance = $false } } }; kind = 'Application' })
  } elseif (-not $s.principal) {
    $ops.Add(@{ method = 'POST'; uri = 'https://graph.microsoft.com/v1.0/servicePrincipals'; body = @{ appId = $s.application.appId }; kind = 'Principal' })
  }
  # Trust is planned only after endpoint, app and principal IDs exist. Newly
  # created identifiers never authorize an unreviewed federation or rebind.
  if ($s.endpoint -and $s.application -and $s.principal) {
    if ($s.matchingFederation.Count -eq 0) {
      $name = "ado-$($Parameters.EnvironmentName.ToLowerInvariant())"
      if (@($s.federations | Where-Object name -eq $name).Count) { throw 'The planned federation name already identifies another trust.' }
      $ops.Add(@{ method = 'POST'; uri = "https://graph.microsoft.com/v1.0/applications/$($s.application.id)/federatedIdentityCredentials"; body = @{ name = $name; issuer = $s.issuer; subject = $s.subject; audiences = @('api://AzureADTokenExchange') }; kind = 'Federation' })
    }
    $ep = $s.endpoint
    $needsBinding = ([string](Get-MaesterAdoProperty $ep.authorization.parameters 'serviceprincipalid' '') -ine $s.application.appId) -or
      ([string](Get-MaesterAdoProperty $ep.authorization.parameters 'scope' '') -ine $s.scope) -or
      ((Get-MaesterAdoProperty $ep.data 'isDraft' $false) -eq $true) -or $ep.isReady -ne $true
    if ($needsBinding) {
      $body = $ep | ConvertTo-Json -Depth 40 | ConvertFrom-Json -AsHashtable
      $body.authorization.parameters.serviceprincipalid = $s.application.appId
      $body.authorization.parameters.scope = $s.scope
      $body.data.isDraft = $false
      $body.isReady = $true
      $ops.Add(@{ method = 'PUT'; uri = "$($s.root)/serviceendpoint/endpoints/$($ep.id)?api-version=7.1"; body = $body; kind = 'EndpointBinding' })
    }
  }
  $requested = @{}; foreach ($k in $Parameters.Keys) { $requested[$k] = $Parameters[$k] }
  $values = @($ops | ForEach-Object { "$($_.kind):$($_.method):$($_.uri)" })
  New-MaesterConsentPlan -TenantId $Parameters.TenantId -PrincipalObjectId $operator.id -Capability 'AzureDevOpsRuntimeBootstrap' `
    -ManifestVersion '1.0' -ManifestSha256 ((Get-FileHash $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()) `
    -Desired $values -Missing $values -Details @{ setupClientId = $env:MAESTER_SETUP_CLIENT_ID; setupAccount = $env:MAESTER_SETUP_ACCOUNT; parameters = $requested; setupScopes = $Parameters.SetupScopes; inventory = $s; operations = @($ops.ToArray()); nextStep = 'Stop after these exact operations. Regenerate a fresh bootstrap plan for newly resolved identities or a separate setup access plan. No Graph grants, RBAC, pipeline permissions or assessment run is authorized here.' }
}
function Get-MaesterOwnershipOperationKey {
  param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Target)
  $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Target))).ToLowerInvariant()
  return "$Kind`:$hash"
}

function Get-MaesterAdoOwnershipBinding {
  param([Parameter(Mandatory)][hashtable]$Parameters, [Parameter(Mandatory)]$Snapshot)
  if ([string]$Snapshot.organization.name -cne [string]$Parameters.Organization -or [string]$Snapshot.organization.name -notmatch '^[A-Za-z0-9][A-Za-z0-9-]*$') { throw 'Ownership organization must match the exact reviewed Azure DevOps organization.' }
  @{
    environmentName = $Parameters.EnvironmentName; tenantId = $Parameters.TenantId.ToLowerInvariant()
    subscriptionId = $Parameters.SubscriptionId.ToLowerInvariant(); solutionName = 'azure-devops'
    resourceGroupId = "/subscriptions/$($Parameters.SubscriptionId.ToLowerInvariant())/resourceGroups/$($Parameters.ResourceGroupName)"
    setupClientId = $env:MAESTER_SETUP_CLIENT_ID.ToLowerInvariant()
    organizationName = [string]$Snapshot.organization.name; organizationId = [string]$Snapshot.organization.id
    projectName = [string]$Snapshot.project.name; projectId = [string]$Snapshot.project.id
    adoOrganizationUrl = "https://dev.azure.com/$($Snapshot.organization.name)"; adoProjectId = [string]$Snapshot.project.id
  }
}

function Assert-MaesterOwnershipApplyReady {
  param([Parameter(Mandatory)]$Session)
  $journal = Get-MaesterOwnershipJournal -Session $Session
  if (@($journal.records | Where-Object { $_.state -in @('pending', 'deleting', 'conflict') }).Count) {
    throw 'An earlier ownership operation has an unresolved outcome or conflict. Inspect its exact receipt before applying more changes.'
  }
}

function Find-MaesterOwnedOperationId {
  param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$Kind,
    [Parameter(Mandatory)][string]$IdField, [string]$Id)
  if (-not $Id) { return '' }
  $records = @((Get-MaesterOwnershipJournal -Session $Session).records | Where-Object {
    $_.kind -ceq $Kind -and $_.ownership -ceq 'Created' -and $_.state -ceq 'applied' -and
    (Get-MaesterAdoProperty $_.exactIds $IdField '') -ceq $Id
  })
  if ($records.Count -gt 1) { throw 'Ownership journal has ambiguous parent receipts.' }
  if ($records.Count -eq 1) { return [string]$records[0].operationId }
  return ''
}

function Get-MaesterEndpointBindingState {
  param($Endpoint)

  $refs = Get-MaesterAdoProperty $Endpoint 'serviceEndpointProjectReferences'
  $data = Get-MaesterAdoProperty $Endpoint 'data'
  $authorization = Get-MaesterAdoProperty (Get-MaesterAdoProperty $Endpoint 'authorization') 'parameters'
  $isDraft = Get-MaesterAdoProperty $data 'isDraft'
  $isReady = Get-MaesterAdoProperty $Endpoint 'isReady'
  $isShared = Get-MaesterAdoProperty $Endpoint 'isShared'
  if ($refs -isnot [Collections.IList] -or $refs.Count -lt 1 -or $refs.Count -gt 256 -or
      $isDraft -isnot [bool] -or $isReady -isnot [bool] -or $isShared -isnot [bool]) { return }
  $state = [ordered]@{ isDraft = $isDraft; isReady = $isReady; isShared = $isShared }
  $fields = [ordered]@{ appId='serviceprincipalid'; scope='scope'; issuer='workloadIdentityFederationIssuer'; subject='workloadIdentityFederationSubject' }
  foreach ($field in $fields.GetEnumerator()) {
    $value = Get-MaesterAdoProperty $authorization $field.Value $(if ($field.Key -ceq 'appId') { '' })
    if ($value -isnot [string]) { return }
    $state[$field.Key] = $value
  }
  $projects = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $references = [Collections.Generic.List[object]]::new()
  foreach ($ref in $refs) {
    $project = Get-MaesterAdoProperty $ref 'projectReference'
    $id = Get-MaesterAdoProperty $project 'id'
    $projectId = [guid]::Empty
    if ($id -isnot [string] -or -not [guid]::TryParseExact($id, 'D', [ref]$projectId) -or
        $projectId -eq [guid]::Empty -or -not $projects.Add($projectId.ToString())) { return }
    $entry = [ordered]@{ projectId = $projectId.ToString() }
    $text = @{
      projectNameSha256 = Get-MaesterAdoProperty $project 'name'
      nameSha256 = Get-MaesterAdoProperty $ref 'name'
      descriptionSha256 = Get-MaesterAdoProperty $ref 'description'
    }
    foreach ($key in @('projectNameSha256', 'nameSha256', 'descriptionSha256')) {
      $value = $text[$key]
      if ($null -ne $value -and $value -isnot [string]) { return }
      $entry[$key] = if ($null -ne $value) {
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($value))).ToLowerInvariant()
      } else { $null }
    }
    $references.Add($entry)
  }
  $state.projectReferences = $references.ToArray()
  return $state
}

function ConvertTo-MaesterEndpointBindingEvidence {
  param($State, [switch]$ReferencesOnly)

  if ($null -eq $State) { return }
  $references = @($State.projectReferences | ForEach-Object {
    [ordered]@{ projectId = $_.projectId; projectNameSha256 = $_.projectNameSha256; nameSha256 = $_.nameSha256; descriptionSha256 = $_.descriptionSha256 }
  })
  if ($ReferencesOnly) { return ConvertTo-Json -InputObject $references -Depth 5 -Compress }
  $projection = [ordered]@{
    appId = $State.appId; scope = $State.scope; isDraft = $State.isDraft; isReady = $State.isReady
    issuer = $State.issuer; subject = $State.subject; isShared = $State.isShared; projectReferences = $references
  }
  return ConvertTo-Json -InputObject $projection -Depth 5 -Compress
}

function Get-MaesterApplicationCreationBaseline {
  param($Application)
  $web = Get-MaesterAdoProperty $Application 'web'
  $implicit = Get-MaesterAdoProperty $web 'implicitGrantSettings'
  $groups = [string](Get-MaesterAdoProperty $Application 'groupMembershipClaims' '')
  $redirects = Get-MaesterAdoProperty $web 'redirectUris' @()
  $identifiers = Get-MaesterAdoProperty $Application 'identifierUris' @()
  @{
    redirectUris = @($redirects | Where-Object { $null -ne $_ })
    identifierUris = @($identifiers | Where-Object { $null -ne $_ })
    groupMembershipClaims = $(if ($groups) { $groups } else { 'None' })
    enableIdTokenIssuance = [bool](Get-MaesterAdoProperty $implicit 'enableIdTokenIssuance' $false)
    enableAccessTokenIssuance = [bool](Get-MaesterAdoProperty $implicit 'enableAccessTokenIssuance' $false)
    signInAudience = [string](Get-MaesterAdoProperty $Application 'signInAudience' 'AzureADMyOrg')
  }
}

function Assert-MaesterApplicationCreationState {
  param($Application, [hashtable]$Baseline, [switch]$Partial)
  $has = { param($value, $name) $null -ne $value -and $(if ($value -is [Collections.IDictionary]) { $value.Contains($name) } else { $null -ne $value.PSObject.Properties[$name] }) }
  $web = Get-MaesterAdoProperty $Application 'web'
  $implicit = Get-MaesterAdoProperty $web 'implicitGrantSettings'
  $actual = Get-MaesterApplicationCreationBaseline $Application
  foreach ($field in $Baseline.Keys) {
    $source = switch ($field) { redirectUris { $web }; { $_ -in @('enableIdTokenIssuance','enableAccessTokenIssuance') } { $implicit }; default { $Application } }
    if (-not (& $has $source $field)) {
      if ($Partial) { continue }
      throw "Application creation readback omitted baseline field '$field'."
    }
    $raw = Get-MaesterAdoProperty $source $field
    if ($field -in @('enableIdTokenIssuance','enableAccessTokenIssuance') -and $raw -isnot [bool]) { throw "Application creation returned malformed baseline field '$field'." }
    $expectedValue = $Baseline[$field]; $actualValue = $actual[$field]
    if ($expectedValue -is [array]) {
      if ($raw -isnot [Collections.IList] -or (@($actualValue | Sort-Object -CaseSensitive) -join [char]0) -cne (@($expectedValue | Sort-Object -CaseSensitive) -join [char]0)) { throw "Application creation differs from approved baseline field '$field'." }
    } elseif ($actualValue -cne $expectedValue) { throw "Application creation differs from approved baseline field '$field'." }
  }
}

function Start-MaesterAdoBootstrapOwnership {
  param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)]$Plan, [Parameter(Mandatory)]$Operation)
  $s = $Plan.details.inventory
  $args = @{ Session = $Session; Key = (Get-MaesterOwnershipOperationKey -Kind "Bootstrap-$($Operation.kind)" -Target $Operation.uri); PlanHash = $Plan.planHash; Ownership = 'Created' }
  switch ($Operation.kind) {
    Repository { $args.Kind = 'AdoRepository'; $args.Expected = @{ organizationId = $s.organization.id; projectId = $s.project.id; repositoryName = $Operation.body.name } }
    Endpoint {
      $args.Kind = 'AdoServiceConnection'; $args.Expected = @{ organizationId = $s.organization.id; projectId = $s.project.id
        serviceConnectionName = $Operation.body.name; tenantId = $Plan.details.parameters.TenantId; subscriptionId = $Plan.details.parameters.SubscriptionId; scope = $s.scope; isShared = $false }
    }
    Application { $args.Kind = 'EntraApplication'; $args.Expected = @{ purpose = 'Runtime'; displayName = $Operation.body.displayName; creatorPrincipalId = $Plan.principalObjectId }; $args.After = Get-MaesterApplicationCreationBaseline $Operation.body }
    Principal { $args.Kind = 'EntraServicePrincipal'; $args.Expected = @{ appId = $Operation.body.appId; creatorPrincipalId = $Plan.principalObjectId } }
    Federation {
      $args.Kind = 'FederatedIdentityCredential'; $args.Expected = @{ applicationObjectId = $s.application.id
        issuer = $Operation.body.issuer; subject = $Operation.body.subject; audiences = @($Operation.body.audiences) }
    }
    EndpointBinding {
      $args.Kind = 'AdoServiceConnectionBinding'; $args.Ownership = 'Mutation'
      $args.Expected = @{ organizationId = $s.organization.id; projectId = $s.project.id; serviceConnectionId = $s.endpoint.id
        applicationObjectId = $s.application.id; appId = $s.application.appId }
      $args.Before = $s.endpointBindingReceipt
      $args.After = Get-MaesterEndpointBindingState $Operation.body
      if ($null -eq $args.Before -or $null -eq $args.After) { throw 'Endpoint binding requires complete before and planned project-reference inventories.' }
      $parent = Find-MaesterOwnedOperationId -Session $Session -Kind AdoServiceConnection -IdField serviceConnectionId -Id $s.endpoint.id
      if ($parent) { $args.CoveredByOperationId = $parent }
    }
    default { throw 'Unsupported bootstrap ownership operation.' }
  }
  (Start-MaesterOwnedOperation @args).operationId
}

function Invoke-MaesterAdoBootstrapPlan {
  param([Parameter(Mandatory)][hashtable]$Parameters, [Parameter(Mandatory)][string]$ApprovedPlanHash, $OwnershipSession)
  if (-not $OwnershipSession) { throw 'An open ownership journal session is required before bootstrap application.' }
  Assert-MaesterOwnershipApplyReady -Session $OwnershipSession
  $plan = Get-MaesterAdoBootstrapPlan -Parameters $Parameters
  if ($plan.planHash -cne $ApprovedPlanHash) { throw 'Bootstrap inventory changed. Review and approve a fresh bootstrap plan.' }
  Assert-MaesterConsentPlanApproval -Plan $plan -ApprovedPlanHash $ApprovedPlanHash
  if (@($plan.details.operations | Where-Object kind -CEQ 'EndpointBinding').Count) {
    $endpointId = [string]$plan.details.inventory.endpoint.id
    if (-not (Find-MaesterOwnedOperationId -Session $OwnershipSession -Kind AdoServiceConnection -IdField serviceConnectionId -Id $endpointId)) {
      throw 'The selected service endpoint is adopted. Binding updates are blocked because shared restoration is unqualified.'
    }
    $binding = $plan.details.operations | Where-Object kind -CEQ 'EndpointBinding'
    $before = $plan.details.inventory.endpointBindingReceipt
    $after = Get-MaesterEndpointBindingState $binding.body
    if ($null -eq $before -or $null -eq $after) {
      throw 'Endpoint binding requires complete before and planned project-reference inventories.'
    }
    $beforeReferences = ConvertTo-MaesterEndpointBindingEvidence $before -ReferencesOnly
    $afterReferences = ConvertTo-MaesterEndpointBindingEvidence $after -ReferencesOnly
    if (-not [string]::Equals($beforeReferences, $afterReferences, [StringComparison]::Ordinal)) {
      throw 'Endpoint binding cannot preserve the existing project-reference metadata. No bootstrap operation was applied.'
    }
  }
  $receipts = [Collections.Generic.List[object]]::new()
  foreach ($op in $plan.details.operations) {
    if ($op.kind -ceq 'EndpointBinding') {
      $freshParameters = $Parameters.Clone()
      $freshParameters.ExpectedServiceConnectionId = $plan.details.inventory.endpoint.id
      $current = Get-MaesterAdoBootstrapSnapshot @freshParameters
      $plannedBefore = ConvertTo-MaesterEndpointBindingEvidence $plan.details.inventory.endpointBindingReceipt
      $currentBefore = ConvertTo-MaesterEndpointBindingEvidence $current.endpointBindingReceipt
      if ($current.organization.id -cne $plan.details.inventory.organization.id -or
          $current.project.id -cne $plan.details.inventory.project.id -or
          -not [string]::Equals($plannedBefore, $currentBefore, [StringComparison]::Ordinal)) {
        throw 'Endpoint binding before inventory changed after approval. Review a fresh plan before any binding write.'
      }
    }
    $operationId = Start-MaesterAdoBootstrapOwnership -Session $OwnershipSession -Plan $plan -Operation $op
    $response = if ($op.uri.StartsWith('https://graph.microsoft.com/')) {
      Invoke-GraphRestRequest -Method $op.method -Uri $op.uri -Body ($op.body | ConvertTo-Json -Depth 40 -Compress) -ContentType 'application/json'
    } else { Invoke-MaesterAdoRequest -Uri $op.uri -TenantId $Parameters.TenantId -Method $op.method -Body $op.body }
    if (-not $response.id) { throw "Bootstrap $($op.kind) returned no exact identifier; stop and inspect before retrying." }
    $ids = switch ($op.kind) {
      Repository { @{ repositoryId = [string]$response.id } }
      Endpoint { @{ serviceConnectionId = [string]$response.id } }
      EndpointBinding { @{ serviceConnectionId = [string]$response.id } }
      Application { @{ applicationObjectId = [string]$response.id; appId = [string]$response.appId } }
      Principal { @{ servicePrincipalId = [string]$response.id } }
      Federation { @{ federatedCredentialId = [string]$response.id } }
    }
    # Checkpoint the exact response BEFORE subsequent writes or readback. A
    # failing readback must not erase evidence of an already-created object.
    if ($op.kind -ceq 'EndpointBinding') {
      if (-not [string]::Equals([string]$response.id, $plan.details.inventory.endpoint.id, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Bootstrap endpoint binding returned an identity outside the approved target. The pending receipt blocks retry.'
      }
    } else {
      Complete-MaesterOwnedOperation -Session $OwnershipSession -OperationId $operationId -ExactIds $ids | Out-Null
    }
    if ($op.kind -eq 'Repository') {
      $responseName = Get-MaesterAdoProperty $response 'name'
      $responseProject = Get-MaesterAdoProperty (Get-MaesterAdoProperty $response 'project') 'id'
      if (($null -ne $responseName -and ($responseName -isnot [string] -or
            -not [string]::Equals($responseName, $op.body.name, [StringComparison]::Ordinal))) -or
          ($null -ne $responseProject -and ($responseProject -isnot [string] -or
            -not [string]::Equals($responseProject, $op.body.project.id, [StringComparison]::OrdinalIgnoreCase)))) {
        Set-MaesterOwnedOperationState -Session $OwnershipSession -OperationId $operationId -State conflict | Out-Null
        throw 'Repository creation returned a name or project outside the approved target. Its exact response ID is retained for reconciliation.'
      }
    }
    if ($op.kind -eq 'Application') {
      try {
        $baseline = Get-MaesterApplicationCreationBaseline $op.body
        Assert-MaesterApplicationCreationState -Application $response -Baseline $baseline -Partial
        $createdApp = Invoke-GraphRestRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/applications/$($response.id)?`$select=id,appId,signInAudience,identifierUris,groupMembershipClaims,web"
        if ($createdApp.id -ine $response.id -or $createdApp.appId -ine $response.appId) { throw 'Application creation readback returned a different exact identity.' }
        Assert-MaesterApplicationCreationState -Application $createdApp -Baseline $baseline
      } catch {
        Set-MaesterOwnedOperationState -Session $OwnershipSession -OperationId $operationId -State conflict | Out-Null
        throw
      }
    }
    $receipts.Add([pscustomobject]@{ kind = $op.kind; id = [string]$response.id; operationId = $operationId; baseline = $(if ($op.kind -eq 'Application') { $baseline } else { $null }) })
  }
  # Fresh service inventories verify all outputs and reveal any next-stage delta.
  $result = Get-MaesterAdoBootstrapPlan -Parameters $Parameters
  $snapshot = $result.details.inventory
  foreach ($receipt in $receipts) {
    $actualId = switch ($receipt.kind) {
      Repository { [string]$snapshot.repository.id }
      Endpoint { [string]$snapshot.endpoint.id }
      EndpointBinding { [string]$snapshot.endpoint.id }
      Application { [string]$snapshot.application.id }
      Principal { [string]$snapshot.principal.id }
      Federation { if (@($snapshot.matchingFederation).Count -eq 1) { [string]$snapshot.matchingFederation[0].id } else { '' } }
    }
    if ($receipt.kind -ceq 'EndpointBinding') {
      $ids = @{ serviceConnectionId = $receipt.id }
      try {
        if ($receipt.id -ine $actualId -or $snapshot.organization.id -cne $plan.details.inventory.organization.id -or
            $snapshot.project.id -cne $plan.details.inventory.project.id -or $null -eq $snapshot.endpointBindingReceipt) {
          throw 'The readback did not contain the exact endpoint and complete inventory.'
        }
        Complete-MaesterOwnedOperation -Session $OwnershipSession -OperationId $receipt.operationId -ExactIds $ids -After $snapshot.endpointBindingReceipt | Out-Null
      } catch {
        Set-MaesterOwnedOperationState -Session $OwnershipSession -OperationId $receipt.operationId -State conflict -ExactIds $ids | Out-Null
        throw [InvalidOperationException]::new('Bootstrap endpoint binding readback differs from the approved endpoint or complete project-reference inventory.', $_.Exception)
      }
      continue
    }
    if ($receipt.id -ine $actualId) { Set-MaesterOwnedOperationState -Session $OwnershipSession -OperationId $receipt.operationId -State conflict | Out-Null; throw "Bootstrap $($receipt.kind) exact readback could not be verified. Stop and inspect before retrying." }
    if ($receipt.kind -eq 'Application') {
      foreach ($field in $receipt.baseline.Keys) {
        $expected = $receipt.baseline[$field] | ConvertTo-Json -Depth 5 -Compress
        $actual = $snapshot.application.configuration[$field] | ConvertTo-Json -Depth 5 -Compress
        if ($actual -cne $expected) {
          Set-MaesterOwnedOperationState -Session $OwnershipSession -OperationId $receipt.operationId -State conflict | Out-Null
          throw "Application creation stage readback differs from approved baseline field '$field'."
        }
      }
    }
  }
  [pscustomobject]@{ AppliedPlan = $plan; NextPlan = $result; Snapshot = $result.details.inventory }
}
function Get-MaesterAdoIdentity {
  param([Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName, [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$Organization, [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$RepositoryName, [Parameter(Mandatory)][string]$ServiceConnectionName,
    [string]$ExpectedServiceConnectionId, [string]$ExpectedApplicationId, [string]$ExpectedApplicationObjectId,
    [string]$ExpectedPrincipalObjectId, [string]$SubscriptionName, [string[]]$SetupScopes = @('Application.Read.All','AppRoleAssignment.ReadWrite.All','Directory.Read.All','Application.ReadWrite.All'), [bool]$CreateRepositoryIfMissing = $true)
  $s = Get-MaesterAdoBootstrapSnapshot @PSBoundParameters
  if (-not $s.repository -or -not $s.endpoint -or -not $s.application -or -not $s.principal -or $s.matchingFederation.Count -ne 1) { throw 'Runtime bootstrap is incomplete. Review a -Bootstrap plan before setup access.' }
  if ($s.endpoint.authorization.parameters.serviceprincipalid -ine $s.application.appId -or
      [string](Get-MaesterAdoProperty $s.endpoint.authorization.parameters 'scope' '') -ine $s.scope -or
      (Get-MaesterAdoProperty $s.endpoint.data 'isDraft' $false) -eq $true -or $s.endpoint.isReady -ne $true) { throw 'The exact endpoint binding or resource-group scope requires a reviewed -Bootstrap update.' }
  [pscustomobject]@{ principalId = $s.principal.id; principal = $s.principal; snapshot = $s; inventory = $s
    grantTarget = @{ TargetType = 'FederatedApplication'; ExpectedApplicationId = $s.application.appId; ExpectedApplicationObjectId = $s.application.id; ExpectedFederatedCredentialIssuer = $s.issuer; ExpectedFederatedCredentialSubject = $s.subject } }
}
function Get-MaesterAdoPipelineInventory {
  param($Identity, [hashtable]$Configuration, [hashtable]$Parameters)
  $s = $Identity.snapshot
  if (-not $Configuration.pipelineName -or -not $Configuration.yamlPath -or -not $Configuration.branch) { throw 'Exact pipeline name, YAML path and branch are required for setup planning.' }
  if ($Configuration.branch -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Configuration.branch.Contains('..') -or $Configuration.branch.EndsWith('/')) { throw 'Unsupported pipeline branch name.' }
  if ($Configuration.yamlPath -match '(^/|[\\:\x00-\x1f\x7f]|(^|/)\.\.?(/|$))') { throw 'Pipeline YAML must be a repository-relative path without traversal.' }
  $definitions = @(Get-MaesterAdoCollection -Uri "$($s.root)/build/definitions?name=$([uri]::EscapeDataString($Configuration.pipelineName))&api-version=7.1" -TenantId $Parameters.TenantId)
  if ($definitions.Count -gt 1) { throw 'Pipeline name is ambiguous.' }
  $pipeline = $null
  $ordinal = [StringComparison]::Ordinal
  $ordinalIgnoreCase = [StringComparison]::OrdinalIgnoreCase
  $expectedBranch = "refs/heads/$($Configuration.branch)"
  if ($definitions.Count -eq 1) {
    $id = [string]$definitions[0].id
    if ($id -notmatch '^[1-9][0-9]*$') { throw 'Pipeline inventory returned an invalid exact definition ID.' }
    $definition = Invoke-MaesterAdoRequest -Uri "$($s.root)/build/definitions/${id}?api-version=7.1" -TenantId $Parameters.TenantId
    if ([string]$definition.revision -cnotmatch '^[1-9][0-9]*$') { throw 'Pipeline inventory returned no valid definition revision.' }
    $actualYaml = $definition.process.yamlFilename
    if ($actualYaml -is [string] -and $actualYaml.StartsWith('/', $ordinal)) { $actualYaml = $actualYaml.Substring(1) }
    if (-not [string]::Equals([string]$definition.id, $id, $ordinal) -or
        -not [string]::Equals($definition.name, $Configuration.pipelineName, $ordinal) -or
        -not [string]::Equals($definition.project.id, $s.project.id, $ordinalIgnoreCase) -or
        -not [string]::Equals($definition.repository.id, $s.repository.id, $ordinalIgnoreCase) -or
        -not [string]::Equals((Get-MaesterAdoProperty $definition.repository 'type'), 'TfsGit', $ordinalIgnoreCase) -or
        $actualYaml -isnot [string] -or -not [string]::Equals($actualYaml, $Configuration.yamlPath, $ordinal) -or
        -not [string]::Equals($definition.repository.defaultBranch, $expectedBranch, $ordinal)) {
      throw 'Existing pipeline does not match the exact selected project, repository, YAML path and branch.'
    }
    $triggers = @()
    $rawTriggers = Get-MaesterAdoProperty $definition 'triggers'
    if ($null -ne $rawTriggers) { $triggers = @($rawTriggers) }
    $pipeline = [ordered]@{ id = $definition.id; name = $definition.name; revision = $definition.revision; projectId = $s.project.id; repositoryId = $definition.repository.id; yamlPath = $definition.process.yamlFilename; branch = $definition.repository.defaultBranch; queueStatus = [string](Get-MaesterAdoProperty $definition 'queueStatus' ''); triggers = $triggers }
  }
  $refs = @(Get-MaesterAdoCollection -Uri "$($s.root)/git/repositories/$($s.repository.id)/refs?filter=$([uri]::EscapeDataString('heads/' + $Configuration.branch))&api-version=7.1" -TenantId $Parameters.TenantId |
    Where-Object { [string]::Equals($_.name, $expectedBranch, $ordinal) })
  if ($refs.Count -gt 1 -or ($refs.Count -eq 1 -and $refs[0].objectId -cnotmatch '^[a-f0-9]{40}$')) { throw 'Selected branch inventory is ambiguous or malformed.' }
  if (-not $refs.Count -and (Get-MaesterAdoProperty $s.repository 'defaultBranch')) { throw 'The selected branch is absent from an existing non-empty repository. Create and review it separately before setup.' }
  [ordered]@{ pipeline = $pipeline; branchObjectId = $(if ($refs.Count) { $refs[0].objectId } else { '' }) }
}
function Assert-MaesterAdoPipelineBinding {
  param([Parameter(Mandatory)]$Identity, [Parameter(Mandatory)][hashtable]$Configuration,
    [Parameter(Mandatory)][hashtable]$Parameters, $ExpectedPipeline, [string]$CreatedPipelineId)
  $current = (Get-MaesterAdoPipelineInventory -Identity $Identity -Configuration $Configuration -Parameters $Parameters).pipeline
  if ($CreatedPipelineId) {
    if ($CreatedPipelineId -notmatch '^[1-9][0-9]*$' -or -not $current -or [string]$current.id -cne $CreatedPipelineId) {
      throw 'Created pipeline could not be read back against the approved exact targets.'
    }
  } elseif ($ExpectedPipeline) {
    if (-not $current -or [string]$current.id -cne [string]$ExpectedPipeline.id -or
        [string]$current.revision -cne [string]$ExpectedPipeline.revision) {
      throw 'Pipeline identity or definition revision changed after approval.'
    }
  } elseif ($current) { throw 'A pipeline appeared after the reviewed creation plan; review a fresh plan.' }
  return $current
}
function Get-MaesterAdoPipelinePreparationPlan {
  param([Parameter(Mandatory)]$Identity, [Parameter(Mandatory)][hashtable]$Configuration,
    [Parameter(Mandatory)][hashtable]$Parameters)
  $pipelineInventory = Get-MaesterAdoPipelineInventory -Identity $Identity -Configuration $Configuration -Parameters $Parameters
  if ($pipelineInventory.pipeline) { throw 'Pipeline preparation requires a fresh pipeline name; an existing definition is never replaced or republished.' }
  if (-not $Configuration.pushFiles) { throw 'Fresh pipeline preparation requires reviewed runtime file publication. Use PushPipelineFiles=true.' }
  $creation = @{ method = 'POST'; uri = "$($Identity.snapshot.root)/pipelines?api-version=7.1"; body = @{ name = $Configuration.pipelineName; folder = '\'; configuration = @{ type = 'yaml'; path = "/$($Configuration.yamlPath)"; repository = @{ id = $Identity.snapshot.repository.id; type = 'azureReposGit' } } } }
  $actions = @("RepositoryPublish:$($Identity.snapshot.repository.id):$($Configuration.branch)", "PipelineCreate:$($Configuration.pipelineName)")
  New-MaesterConsentPlan -TenantId $Parameters.TenantId -PrincipalObjectId $Identity.principalId -Capability 'AdoPipelinePreparation' `
    -ManifestVersion '1.0' -ManifestSha256 ((Get-FileHash $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()) `
    -Desired $actions -Missing $actions -Details @{
      setupClientId = $env:MAESTER_SETUP_CLIENT_ID; setupAccount = $env:MAESTER_SETUP_ACCOUNT
      inventory = $Identity.inventory; pipelineInventory = $pipelineInventory; pipelineConfiguration = $Configuration; pipelineCreation = $creation
      nextStep = 'Publish only these reviewed files and create one unrun pipeline without CI, PR or scheduled triggers. Stop and review a fresh setup access plan binding its exact ID, revision and source commit. No access grants or run are authorized.'
    }
}
function Invoke-MaesterAdoPipelineCreation {
  param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][string]$ApprovedPlanHash, [Parameter(Mandatory)][hashtable]$Parameters)
  if ($Plan.capability -cne 'AdoPipelinePreparation' -or $ApprovedPlanHash -cne $Plan.planHash) { throw 'Exact pipeline preparation approval is required before definition creation.' }
  Assert-MaesterConsentPlanApproval -Plan $Plan -ApprovedPlanHash $ApprovedPlanHash
  $creation = $Plan.details.pipelineCreation
  Invoke-MaesterAdoRequest -Uri $creation.uri -TenantId $Parameters.TenantId -Method $creation.method -Body $creation.body
}
function Get-MaesterAdoPermissionState {
  param([Parameter(Mandatory)]$Permissions, [string]$ResourceType, [string]$ResourceId)

  $all = Get-MaesterAdoProperty (Get-MaesterAdoProperty $Permissions 'allPipelines') 'authorized'
  $pipelines = Get-MaesterAdoProperty $Permissions 'pipelines'
  $fields = if ($Permissions -is [Collections.IDictionary]) {
    $Permissions.GetEnumerator() | ForEach-Object Key
  } else {
    $Permissions.PSObject.Properties.Name
  }
  foreach ($field in $fields) {
    if ($field -iin @('error', 'errors', '@odata.nextLink', 'nextLink', 'continuationToken')) {
      throw 'Azure DevOps pipeline authorization inventory contains an error or continuation member.'
    }
  }
  if ($all -isnot [bool] -or $pipelines -isnot [array] -or $pipelines.Count -gt 256) { throw 'Unreadable Azure DevOps pipeline authorization inventory.' }
  if ($all) { throw 'Unexpected all-pipelines authorization is broader than the exact selected pipeline. Review and remove broad access separately before setup.' }
  $resource = Get-MaesterAdoProperty $Permissions 'resource'
  $type = Get-MaesterAdoProperty $resource 'type'
  $id = Get-MaesterAdoProperty $resource 'id'
  if ($type -isnot [string] -or $id -isnot [string] -or
      -not [string]::Equals($type, $ResourceType, [StringComparison]::Ordinal) -or
      -not [string]::Equals($id, $ResourceId, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Azure DevOps pipeline authorization inventory does not identify the exact requested resource.'
  }
  $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $values = @()
  foreach ($pipeline in $pipelines) {
    $id = Get-MaesterAdoProperty $pipeline 'id'
    $authorized = Get-MaesterAdoProperty $pipeline 'authorized'
    if (($id -isnot [int] -and $id -isnot [long] -and $id -isnot [string]) -or
        [string]$id -cnotmatch '\A[1-9][0-9]{0,9}\z' -or [long]$id -gt [int]::MaxValue -or
        $authorized -isnot [bool] -or -not $ids.Add([string]$id)) { throw 'Malformed or ambiguous Azure DevOps pipeline authorization inventory.' }
    $values += [ordered]@{ id = [string]$id; authorized = $authorized }
  }
  [ordered]@{ resource = @{ type = $ResourceType; id = $ResourceId }; allPipelines = @{ authorized = $false }; pipelines = @($values | Sort-Object { [long]$_.id }) }
}
function Test-MaesterAdoPermissionStateEqual {
  param($Actual, $Expected)
  $actualValues = @($Actual.pipelines | ForEach-Object { "$($_.id):$($_.authorized)" }) -join ','
  $expectedValues = @($Expected.pipelines | ForEach-Object { "$($_.id):$($_.authorized)" }) -join ','
  return $actualValues -ceq $expectedValues
}
function Get-MaesterAdoAccessDelta {
  param($Identity, [hashtable]$Parameters, [Parameter(Mandatory)]$Pipeline)
  $s = $Identity.snapshot
  $pipelineId = [string]$Pipeline.id
  if ($pipelineId -cnotmatch '^[1-9][0-9]*$' -or $Pipeline.projectId -ine $s.project.id -or $Pipeline.repositoryId -ine $s.repository.id) { throw 'Exact verified pipeline ID, project and repository are required before access planning.' }
  $operations = @(); $inventory = [ordered]@{}; $resourceUris = [ordered]@{}
  foreach ($resource in @(@{ type = 'endpoint'; id = $s.endpoint.id }, @{ type = 'repository'; id = "$($s.project.id).$($s.repository.id)" })) {
    $uri = "$($s.root)/pipelines/pipelinePermissions/$($resource.type)/$($resource.id)?api-version=7.1-preview.1"
    $permissions = Get-MaesterAdoPermissionState (Invoke-MaesterAdoRequest -Uri $uri -TenantId $Parameters.TenantId) $resource.type $resource.id
    $inventory[$resource.type] = $permissions
    $resourceUris[$resource.type] = $uri
    $selected = @($permissions.pipelines | Where-Object { $_.id -ceq $pipelineId -and $_.authorized })
    if ($selected.Count -eq 0) {
      if ($permissions.pipelines.Count -eq 256 -and $pipelineId -cnotin $permissions.pipelines.id) {
        throw 'Azure DevOps pipeline authorization would exceed the complete journal inventory limit.'
      }
      # The PATCH is an exact per-pipeline delta, not a replacement list. All
      # unrelated existing pipeline authorizations remain untouched.
      $operations += @{ method = 'PATCH'; uri = $uri; body = @{ pipelines = @(@{ id = [long]$pipelineId; authorized = $true }) }; pipelineId = $pipelineId
        resourceType = $resource.type; resourceId = $resource.id; organizationId = $s.organization.id; projectId = $s.project.id; repositoryId = $s.repository.id
        consequence = "Authorize only pipeline $pipelineId to use this exact $($resource.type); preserve unrelated pipeline grants." }
    }
  }
  $definition = @{
    revision = [string](Get-MaesterAdoProperty $Pipeline 'revision')
    branch = Get-MaesterAdoProperty $Pipeline 'branch'
    yamlPath = Get-MaesterAdoProperty $Pipeline 'yamlPath'
  }
  if ($definition.yamlPath -is [string] -and -not $definition.yamlPath.StartsWith('/', [StringComparison]::Ordinal)) {
    $definition.yamlPath = '/' + $definition.yamlPath
  }
  [ordered]@{ pipelineId = $pipelineId; definition = $definition; inventory = $inventory; resourceUris = $resourceUris; operations = $operations; consequence = 'Only the exact selected pipeline is authorized. Broad all-pipelines access is rejected and unrelated existing per-pipeline grants are preserved.' }
}
function Get-MaesterOwnedAdoAccessParents {
  param([Parameter(Mandatory)]$Delta, [Parameter(Mandatory)]$OwnershipSession)
  $parents = @{}
  foreach ($op in $Delta.operations) {
    $parent = switch -CaseSensitive ($op.resourceType) {
      endpoint { Find-MaesterOwnedOperationId -Session $OwnershipSession -Kind AdoServiceConnection -IdField serviceConnectionId -Id $op.resourceId }
      repository { Find-MaesterOwnedOperationId -Session $OwnershipSession -Kind AdoRepository -IdField repositoryId -Id $op.repositoryId }
      default { throw 'Unknown Azure DevOps pipeline-permission resource kind.' }
    }
    if (-not $parent) { throw 'The selected pipeline-permission resource is adopted. New grants are blocked because shared restoration is unqualified.' }
    $parents[$op.uri] = $parent
  }
  if ($parents.Count) {
    $journal = Get-MaesterOwnershipJournal -Session $OwnershipSession
    $definitions = @($journal.records | Where-Object {
      $_.kind -ceq 'AdoPipeline' -and $_.ownership -ceq 'Created' -and
      $_.state -ceq 'applied' -and $_.exactIds.pipelineId -ceq $Delta.pipelineId
    })
    if ($definitions.Count -ne 1) { throw 'The selected pipeline definition is adopted or unresolved. New grants require an exact owned definition receipt.' }
    $definition = $definitions[0]
    $revision = Get-MaesterAdoProperty $definition.exactIds 'pipelineRevision' (Get-MaesterAdoProperty $definition.exactIds 'revision')
    $ordinal = [StringComparison]::Ordinal
    $expectedPath = $definition.expected.yamlPath
    if ($expectedPath -is [string] -and -not $expectedPath.StartsWith('/', $ordinal)) { $expectedPath = '/' + $expectedPath }
    if ($Delta.definition.revision -cnotmatch '^[1-9][0-9]*$' -or
        -not [string]::Equals([string]$revision, $Delta.definition.revision, $ordinal) -or
        -not [string]::Equals($definition.expected.branch, $Delta.definition.branch, $ordinal) -or
        -not [string]::Equals($expectedPath, $Delta.definition.yamlPath, $ordinal)) {
      throw 'The selected pipeline branch, YAML path or revision differs from the exact owned definition receipt.'
    }
    foreach ($op in $Delta.operations) {
      if ($op.pipelineId -cne $Delta.pipelineId -or $op.organizationId -cne $definitions[0].expected.organizationId -or
          $op.projectId -cne $definitions[0].expected.projectId -or $op.repositoryId -cne $definitions[0].expected.repositoryId) {
        throw 'The selected pipeline permission request differs from the recorded owned definition.'
      }
    }
  }
  return $parents
}

function Get-MaesterAdoPermissionReceipt {
  param([bool]$AllPipelinesAuthorized, [array]$Entries)

  @{
    allPipelinesAuthorized = $AllPipelinesAuthorized
    pipelineIds = @($Entries | Where-Object authorized | ForEach-Object id | Sort-Object -CaseSensitive)
    pipelinePermissions = @($Entries | ForEach-Object { @{ pipelineId = $_.id; authorized = $_.authorized } })
  }
}

function Invoke-MaesterAdoAccessDelta {
  param($Delta, [hashtable]$Parameters, $OwnershipSession, [string]$ApprovedPlanHash)
  if (-not $OwnershipSession) { throw 'An open ownership journal session is required before ADO authorization.' }
  Assert-MaesterOwnershipApplyReady -Session $OwnershipSession
  $parents = Get-MaesterOwnedAdoAccessParents -Delta $Delta -OwnershipSession $OwnershipSession
  # Recheck even already-authorized resources after Graph/ARM work. A no-op
  # grant does not permit later publication under newly broadened ADO access.
  foreach ($resourceType in $Delta.inventory.Keys) {
    $approved = $Delta.inventory[$resourceType]
    $live = Get-MaesterAdoPermissionState (Invoke-MaesterAdoRequest -Uri $Delta.resourceUris[$resourceType] -TenantId $Parameters.TenantId) $resourceType $approved.resource.id
    if (-not (Test-MaesterAdoPermissionStateEqual $live $approved)) { throw 'Azure DevOps pipeline authorization changed after approval; review a fresh plan.' }
  }
  foreach ($op in $Delta.operations) {
    $old = $Delta.inventory[$op.resourceType]
    $live = Get-MaesterAdoPermissionState (Invoke-MaesterAdoRequest -Uri $op.uri -TenantId $Parameters.TenantId) $op.resourceType $op.resourceId
    if (-not (Test-MaesterAdoPermissionStateEqual $live $old)) { throw 'Azure DevOps pipeline authorization changed after approval; review a fresh plan.' }
    $expectedEntries = @($old.pipelines | Where-Object id -CNE $op.pipelineId) + @(@{ id = $op.pipelineId; authorized = $true })
    $args = @{ Session = $OwnershipSession; Key = "Authorization:$($op.resourceType):$($op.resourceId):$($op.pipelineId)"; Kind = 'AdoPipelineAuthorization'
      PlanHash = $ApprovedPlanHash; Ownership = 'Mutation'; Expected = @{ organizationId = $op.organizationId; projectId = $op.projectId; resourceType = $op.resourceType; resourceId = $op.resourceId; pipelineId = [string]$op.pipelineId }
      Before = (Get-MaesterAdoPermissionReceipt $old.allPipelines.authorized $old.pipelines)
      After = (Get-MaesterAdoPermissionReceipt $old.allPipelines.authorized $expectedEntries)
      CoveredByOperationId = $parents[$op.uri] }
    $operationId = (Start-MaesterOwnedOperation @args).operationId
    $null = Invoke-MaesterAdoRequest -Uri $op.uri -TenantId $Parameters.TenantId -Method $op.method -Body $op.body
    $ids = @{ resourceId = $op.resourceId }
    try {
      $readback = Get-MaesterAdoPermissionState (Invoke-MaesterAdoRequest -Uri $op.uri -TenantId $Parameters.TenantId) $op.resourceType $op.resourceId
      $after = Get-MaesterAdoPermissionReceipt $readback.allPipelines.authorized $readback.pipelines
      Complete-MaesterOwnedOperation -Session $OwnershipSession -OperationId $operationId -ExactIds $ids -After $after | Out-Null
    } catch {
      Set-MaesterOwnedOperationState -Session $OwnershipSession -OperationId $operationId -State conflict -ExactIds $ids | Out-Null
      throw
    }
  }
}
Export-ModuleMember -Function Get-MaesterApplicationCreationBaseline, Assert-MaesterApplicationCreationState, Assert-MaesterOwnershipApplyReady, Get-MaesterOwnershipOperationKey, Get-MaesterAdoOwnershipBinding, Find-MaesterOwnedOperationId, Get-MaesterAdoBootstrapPlan, Invoke-MaesterAdoBootstrapPlan, Get-MaesterAdoIdentity, Get-MaesterAdoAccessDelta, Get-MaesterOwnedAdoAccessParents, Invoke-MaesterAdoAccessDelta, Get-MaesterAdoPipelineInventory, Assert-MaesterAdoPipelineBinding, Get-MaesterAdoPipelinePreparationPlan, Invoke-MaesterAdoPipelineCreation
