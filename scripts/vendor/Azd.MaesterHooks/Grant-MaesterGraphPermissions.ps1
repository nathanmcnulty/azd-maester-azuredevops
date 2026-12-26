[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'ExpectedFederatedCredentialIssuer', Justification = 'The federation issuer is a nonsecret trust identifier included in the approval plan, not credential material.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'ExpectedFederatedCredentialSubject', Justification = 'The federation subject is a nonsecret trust identifier included in the approval plan, not credential material.')]
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$TenantId,

  [Parameter(Mandatory = $true)]
  [string]$PrincipalObjectId,

  [Parameter(Mandatory = $false)]
  [AllowEmptyString()]
  [string]$PermissionProfile = 'Full',

  [Parameter(Mandatory = $false)]
  [string[]]$AppRoleValues,

  [Parameter(Mandatory = $false)]
  [bool]$IncludeMailSend = $false,

  [bool]$IncludeReportSettingsWrite = $false,

  [switch]$Apply,

  [string]$ApprovedPlanHash,

  [string]$FunctionContractId,
  [string]$FunctionResourceId,
  [string]$FunctionOwnershipId,
  [string]$FunctionReviewSha256,

  [ValidateSet('ManagedIdentity', 'FederatedApplication')]
  [string]$TargetType = 'ManagedIdentity',

  [string]$ExpectedApplicationId,
  [string]$ExpectedApplicationObjectId,
  [string]$ExpectedFederatedCredentialIssuer,
  [string]$ExpectedFederatedCredentialSubject,

  # Optional for independent direct use; azd setup callers must supply their
  # lifetime-locked journal so each successful grant survives later failures.
  $OwnershipSession,

  [ValidateSet('2.2.0', '2.3.0')]
  [string]$MaesterVersion = '2.3.0',

  [ValidateSet('Common','FunctionReview','FunctionApply')]
  [string]$PlannerMode = 'Common',
  [string]$AutomationFirstGenerationId,
  [string]$AutomationReceiptSha256,
  [string]$AutomationResourceId
)

$TargetType = if ($TargetType -ieq 'FederatedApplication') { 'FederatedApplication' } else { 'ManagedIdentity' }

if ($MaesterVersion -ceq '2.2.0') {
  Import-Module (Join-Path $PSScriptRoot 'Maester-SetupHelpers.psm1')
  $requestedProfile = if ($PSBoundParameters.ContainsKey('PermissionProfile')) { $PermissionProfile } else { $null }
  $PermissionProfile = Resolve-Maester22PermissionProfile $requestedProfile
} elseif ($PermissionProfile -notin @('Minimal', 'Full', 'Extended')) {
  throw 'Unsupported Maester permission profile. Choose Minimal, Full, or Extended.'
}
$functionMode = $PlannerMode -cin 'FunctionReview','FunctionApply'
$automationMode = @($PSBoundParameters.Keys | Where-Object { $_ -like 'Automation*' }).Count -gt 0
if ($automationMode -and ($functionMode -or $TargetType -cne 'ManagedIdentity' -or $MaesterVersion -cne '2.2.0' -or
    $PSBoundParameters.ContainsKey('AppRoleValues') -or $IncludeMailSend -or $IncludeReportSettingsWrite -or
    $AutomationFirstGenerationId -cnotmatch '\A[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\z' -or
    $AutomationFirstGenerationId -ceq [guid]::Empty.ToString() -or $AutomationReceiptSha256 -cnotmatch '\A[a-f0-9]{64}\z' -or
    $AutomationResourceId -cnotmatch '\A/subscriptions/[a-f0-9-]{36}/resourceGroups/[A-Za-z0-9_().-]+/providers/Microsoft.Automation/automationAccounts/[A-Za-z0-9_-]+\z' -or
    ($Apply -and $null -eq $OwnershipSession))) {
  throw 'Invalid Automation first-install plan or missing setup session.'
}
$hasFunctionParameters = @($PSBoundParameters.Keys | Where-Object { $_ -like 'Function*' }).Count -gt 0
if ($PlannerMode -cnotin 'Common','FunctionReview','FunctionApply' -or $functionMode -ne $hasFunctionParameters -or
    ($Apply -and $PlannerMode -ceq 'FunctionReview')) {
  throw 'Explicit matching Function planner mode is required.'
}
if ($functionMode) {
  $owner = [guid]::Empty
  $subscription = [guid]::Empty
  if ($MaesterVersion -cne '2.2.0' -or $TargetType -cne 'ManagedIdentity' -or $IncludeReportSettingsWrite -or
      -not $PSBoundParameters.ContainsKey('PermissionProfile') -or -not $PSBoundParameters.ContainsKey('AppRoleValues') -or
      -not $AppRoleValues.Count -or $FunctionResourceId -cnotmatch '\A/subscriptions/[a-f0-9-]{36}/resourceGroups/[\w().-]+/providers/Microsoft.Web/sites/[A-Za-z0-9-]+\z' -or
      -not [guid]::TryParseExact($FunctionResourceId.Split('/')[2],'D',[ref]$subscription) -or $subscription -eq [guid]::Empty -or
      -not [guid]::TryParseExact($FunctionOwnershipId,'D',[ref]$owner) -or $owner -eq [guid]::Empty -or
      $FunctionReviewSha256 -cnotmatch '\A[a-f0-9]{64}\z' -or ($Apply -and $null -eq $OwnershipSession)) {
    throw 'Invalid Function contract, target, approval or journal.'
  }
  $functionContract = Get-MaesterFunction22Contract -PermissionProfile $PermissionProfile -IncludeMailSend $IncludeMailSend
  if ($FunctionContractId -cne $functionContract.id) { throw 'Unsupported Function contract identity.' }
}
$manifestPath = Join-Path $PSScriptRoot 'Maester-GraphPermissions.json'
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
if ($manifest.schemaVersion -cne '1.0' -or $manifest.maesterVersion -cne '2.3.0' -or
    -not $manifest.profiles.ContainsKey($PermissionProfile)) {
  throw 'Unsupported Maester permission manifest or profile.'
}
if (-not $PSBoundParameters.ContainsKey('AppRoleValues')) {
  $AppRoleValues = @($manifest.profiles[$PermissionProfile])
  if ($IncludeMailSend) { $AppRoleValues += @($manifest.optionalCapabilities.MailSend) }
  if ($IncludeReportSettingsWrite) { $AppRoleValues += @($manifest.optionalCapabilities.ReportSettingsWrite) }
}
$allowedRoles = @($manifest.profiles.Values | ForEach-Object { $_ }) +
  @($manifest.optionalCapabilities.Values | ForEach-Object { $_ })
if ($MaesterVersion -ceq '2.2.0') {
  # The reviewed 2.3 manifest retains the exact legacy Minimal/Extended sets and IDs.
  $allowedRoles = @($manifest.profiles[$PermissionProfile])
  if ($IncludeMailSend) { $allowedRoles += @($manifest.optionalCapabilities.MailSend) }
  if ($IncludeReportSettingsWrite) { $allowedRoles += @($manifest.optionalCapabilities.ReportSettingsWrite) }
}
if ($functionMode) {
  # This is a distinct operation contract. Never union it with a general profile.
  $allowedRoles = @($functionContract.roles.Keys)
  if ($AppRoleValues.Count -ne @($AppRoleValues | Sort-Object -Unique).Count) { throw 'Duplicate Function role.' }
}
foreach ($roleValue in $AppRoleValues) {
  if ($MaesterVersion -ceq '2.2.0' -and [Array]::IndexOf($allowedRoles, $roleValue) -lt 0) {
    throw "Role '$roleValue' is outside the selected Maester 2.2.0 permission profile and enabled capabilities."
  }
  if ($roleValue -match '(?i)(ReadWrite|AccessAsUser|(^|\.)(Write|Create|Delete|Manage)(\.|$))' -and
      $roleValue -ne 'ReportSettings.ReadWrite.All') {
    throw "Runtime permission '$roleValue' is write-capable or permission-managing and is not an approved assessment capability."
  }
  if ($roleValue -notin $allowedRoles) { throw "Role '$roleValue' is not in the reviewed assessment/capability manifest." }
  if ($roleValue -eq 'Mail.Send' -and -not $IncludeMailSend) { throw 'Mail.Send requires the separate IncludeMailSend capability.' }
  if ($roleValue -eq 'ReportSettings.ReadWrite.All' -and -not $IncludeReportSettingsWrite) { throw 'ReportSettings.ReadWrite.All requires the separate IncludeReportSettingsWrite capability.' }
}
if (@($AppRoleValues).Count -eq 0) { throw 'At least one reviewed application role must be selected.' }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Complete enumeration is required before any grant decision. Never send a token
# to a continuation outside this principal's Microsoft Graph collection.
function Get-MaesterGraphAssignmentList {
  param([string]$TenantId, [string]$PrincipalObjectId)

  $collectionUri = "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalObjectId/appRoleAssignments"
  $nextUri = "${collectionUri}?`$top=999"
  $visited = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
  $assignments = [System.Collections.Generic.List[object]]::new()
  while ($nextUri) {
    $pageUri = $null
    if (-not [uri]::TryCreate($nextUri, [UriKind]::Absolute, [ref]$pageUri) -or
        $pageUri.Scheme -ne 'https' -or $pageUri.Host -ne 'graph.microsoft.com' -or
        $pageUri.Port -ne 443 -or $pageUri.UserInfo -or $pageUri.Fragment -or
        $pageUri.AbsolutePath -cne ([uri]$collectionUri).AbsolutePath) {
      throw 'Graph assignment continuation does not target the expected secure collection.'
    }
    if ($visited.Count -ge 100 -or -not $visited.Add($nextUri)) {
      throw 'Graph assignment pagination exceeded its limit or repeated a page.'
    }
    $page = Invoke-GraphRestRequest -Method GET -Uri $nextUri -TenantId $TenantId
    if ($null -eq $page -or -not $page.PSObject.Properties['value'] -or $null -eq $page.value) {
      throw 'Graph assignment response is missing its value collection.'
    }
    foreach ($assignment in @($page.value)) {
      $assignments.Add($assignment)
    }
    if ($page.PSObject.Properties['@odata.nextLink'] -and $null -ne $page.'@odata.nextLink' -and $page.'@odata.nextLink' -isnot [string]) {
      throw 'Graph collection continuation must be a string or null.'
    }
    $nextUri = if ($page.PSObject.Properties['@odata.nextLink']) { $page.'@odata.nextLink' } else { $null }
  }
  return $assignments.ToArray()
}

# Runtime applications are an explicit opt-in contract. The host must bind the
# expected app and federation to its own deployment endpoint before calling us.
function Get-MaesterFederatedCredentialInventory {
  param([string]$TenantId, [string]$ApplicationObjectId)
  $collectionUri = "https://graph.microsoft.com/v1.0/applications/$ApplicationObjectId/federatedIdentityCredentials"
  $nextUri = $collectionUri
  $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $trusts = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $credentials = [Collections.Generic.List[object]]::new()
  while ($nextUri) {
    $pageUri = $null
    if (-not [uri]::TryCreate($nextUri, [UriKind]::Absolute, [ref]$pageUri) -or
        $pageUri.Scheme -cne 'https' -or $pageUri.Host -ine 'graph.microsoft.com' -or
        $pageUri.Port -ne 443 -or $pageUri.UserInfo -or $pageUri.Fragment -or
        $pageUri.AbsolutePath -cne ([uri]$collectionUri).AbsolutePath) {
      throw 'Federated credential continuation does not target the expected secure collection.'
    }
    if ($visited.Count -ge 100 -or -not $visited.Add($nextUri)) {
      throw 'Federated credential pagination exceeded its limit or repeated a page.'
    }
    $page = Invoke-GraphRestRequest -Method GET -Uri $nextUri -TenantId $TenantId
    if ($null -eq $page -or -not $page.PSObject.Properties['value'] -or $page.value -isnot [array]) {
      throw 'Federated credential response is missing its value array.'
    }
    foreach ($credential in $page.value) {
      foreach ($property in @('id', 'name', 'issuer', 'subject')) {
        if ($null -eq $credential -or -not $credential.PSObject.Properties[$property] -or
            $credential.$property -isnot [string] -or [string]::IsNullOrWhiteSpace($credential.$property)) {
          throw "Federated credential inventory contains a missing or malformed $property."
        }
      }
      if (-not $credential.PSObject.Properties['audiences'] -or $credential.audiences -isnot [array] -or
          $credential.audiences.Count -ne 1 -or
          @($credential.audiences | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count) {
        throw 'Federated credential inventory contains malformed audiences; exactly one non-empty audience is required.'
      }
      if (-not $ids.Add($credential.id)) { throw 'Federated credential inventory contains a duplicate credential ID.' }
      if (-not $names.Add($credential.name)) { throw 'Federated credential inventory contains a duplicate credential name.' }
      $trustKey = '{0}:{1}{2}:{3}' -f $credential.issuer.Length, $credential.issuer, $credential.subject.Length, $credential.subject
      if (-not $trusts.Add($trustKey)) { throw 'Federated credential inventory contains a duplicate issuer and subject trust.' }
      $credentials.Add([ordered]@{
        id = $credential.id; name = $credential.name; issuer = $credential.issuer
        subject = $credential.subject; audiences = @($credential.audiences | Sort-Object -CaseSensitive)
      })
    }
    if ($page.PSObject.Properties['@odata.nextLink'] -and $null -ne $page.'@odata.nextLink' -and $page.'@odata.nextLink' -isnot [string]) {
      throw 'Graph collection continuation must be a string or null.'
    }
    $nextUri = if ($page.PSObject.Properties['@odata.nextLink']) { $page.'@odata.nextLink' } else { $null }
  }
  return @($credentials.ToArray() | Sort-Object { $_.id })
}

function ConvertTo-MaesterCredentialTimestamp {
  param($Value, [string]$Property)

  $culture = [Globalization.CultureInfo]::InvariantCulture
  $timestamp = [DateTimeOffset]::MinValue
  if ($Value -is [DateTimeOffset]) {
    $timestamp = $Value
  } elseif ($Value -is [datetime] -and $Value.Kind -eq [DateTimeKind]::Utc) {
    $timestamp = [DateTimeOffset]::new($Value)
  } elseif ($Value -isnot [string] -or
      $Value -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?(?:Z|[+-][0-9]{2}:[0-9]{2})\z' -or
      -not [DateTimeOffset]::TryParse($Value, $culture, [Globalization.DateTimeStyles]::None, [ref]$timestamp)) {
    # Local and Unspecified DateTime values cannot supply a host-independent offset.
    throw "Runtime credential inventory contains a missing or invalid $Property timestamp. Use UTC DateTime, DateTimeOffset, or an ISO 8601 timestamp with an explicit offset."
  }
  return $timestamp.ToUniversalTime().ToString('o', $culture)
}

function Get-MaesterExistingCredentialMetadata {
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
      # Deliberately exclude secretText, certificate material, hints and display names.
      [ordered]@{
        ownerType = $OwnerType; type = $type; keyId = $keyId.ToString()
        startDateTime = ConvertTo-MaesterCredentialTimestamp $credential.startDateTime 'startDateTime'
        endDateTime = ConvertTo-MaesterCredentialTimestamp $credential.endDateTime 'endDateTime'
      }
    }
  }
}

function Assert-MaesterGraphStringProperties {
  param($Object, [string[]]$Properties)
  foreach ($property in $Properties) {
    if ($null -eq $Object -or -not $Object.PSObject.Properties[$property] -or
        $Object.$property -isnot [string] -or [string]::IsNullOrWhiteSpace($Object.$property)) {
      throw "Runtime identity response contains a missing or malformed $property."
    }
  }
}

$federationParameters = @('ExpectedApplicationId', 'ExpectedApplicationObjectId', 'ExpectedFederatedCredentialIssuer', 'ExpectedFederatedCredentialSubject')
if ($TargetType -ceq 'ManagedIdentity' -and @($federationParameters | Where-Object { $PSBoundParameters.ContainsKey($_) }).Count) {
  throw 'Federated application parameters require explicit TargetType FederatedApplication.'
}
if ($TargetType -ceq 'FederatedApplication') {
  foreach ($name in @('TenantId', 'ExpectedApplicationId', 'ExpectedApplicationObjectId')) {
    $value = [guid]::Empty
    if (-not [guid]::TryParse([string](Get-Variable -Name $name -ValueOnly), [ref]$value) -or $value -eq [guid]::Empty) {
      throw "$name must be a non-empty GUID for a federated application target."
    }
    Set-Variable -Name $name -Value $value.ToString()
  }
  $issuerUri = $null
  if (-not [uri]::TryCreate($ExpectedFederatedCredentialIssuer, [UriKind]::Absolute, [ref]$issuerUri) -or
      $issuerUri.Scheme -cne 'https' -or $issuerUri.Port -ne 443 -or $issuerUri.UserInfo -or $issuerUri.Query -or $issuerUri.Fragment -or
      $ExpectedFederatedCredentialIssuer -cmatch '\s' -or
      [string]::IsNullOrWhiteSpace($ExpectedFederatedCredentialSubject) -or $ExpectedFederatedCredentialSubject -cmatch '[\x00-\x1f\x7f]') {
    throw 'A federated application target requires an exact HTTPS issuer and non-empty subject without control characters.'
  }
}

if ([string]::IsNullOrWhiteSpace($TenantId)) { throw 'TenantId must identify the selected deployment tenant.' }
$principalGuid = [guid]::Empty
if (-not [guid]::TryParse($PrincipalObjectId, [ref]$principalGuid) -or $principalGuid -eq [guid]::Empty) {
  throw 'PrincipalObjectId must be a non-empty GUID.'
}
$PrincipalObjectId = $principalGuid.ToString()

Import-Module (Join-Path $PSScriptRoot 'Maester-SetupHelpers.psm1')
# A caller can initialize a broader, explicitly selected setup union once. This
# standalone command also reuses only an already authorized matching session.
if ($functionMode) {
  Assert-MaesterFunctionSession -TenantId $TenantId -PlannerMode $PlannerMode
  $setupClient = Get-MaesterGraphSetupClientId -TenantId $TenantId
} elseif (-not (Test-MaesterGraphSession -TenantId $TenantId -CommonPlanner)) {
  Assert-GraphAccess -TenantId $TenantId -Scopes (Get-MaesterSetupScopes)
}
# Reuse the caller's consent module so nested planning preserves its approval commands.
Import-Module (Join-Path $PSScriptRoot 'Maester-ConsentPlan.psm1')
$principalSelect = 'id,appId,servicePrincipalType'
if ($TargetType -ceq 'FederatedApplication') { $principalSelect += ',appOwnerOrganizationId,keyCredentials,passwordCredentials' }
$principal = Invoke-GraphRestRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/${PrincipalObjectId}?`$select=$principalSelect" -TenantId $TenantId -PreserveDateStrings:($TargetType -ceq 'FederatedApplication')
Assert-MaesterGraphStringProperties -Object $principal -Properties @('id', 'appId', 'servicePrincipalType')
$targetProvenance = [ordered]@{ targetType = $TargetType; applicationId = $principal.appId }
if ($automationMode) {
  $targetProvenance.automationFirstGenerationId = $AutomationFirstGenerationId
  $targetProvenance.automationReceiptSha256 = $AutomationReceiptSha256
  $targetProvenance.automationResourceId = $AutomationResourceId
}
if ($functionMode) {
  if ($principal.appId -ieq $setupClient -or $PrincipalObjectId -ieq $setupClient) { throw 'Setup and Function identities must be distinct.' }
  $targetProvenance.plannerMode = 'Function'
  $targetProvenance.functionContract = $functionContract
  $targetProvenance.functionResourceId = $FunctionResourceId
  $targetProvenance.ownershipId = $FunctionOwnershipId
  $targetProvenance.setupClientId = $setupClient
  $targetProvenance.reviewSha256 = $FunctionReviewSha256
}
if ($TargetType -ceq 'ManagedIdentity') {
  if ([string]$principal.id -ine $PrincipalObjectId -or [string]$principal.servicePrincipalType -cne 'ManagedIdentity') {
    throw 'Assessment application roles may only target the explicitly selected managed identity, never the setup client.'
  }
} else {
  Assert-MaesterGraphStringProperties -Object $principal -Properties @('appOwnerOrganizationId')
  $setupClientId = Get-MaesterGraphSetupClientId -TenantId $TenantId
  if ($ExpectedApplicationId -ieq $setupClientId) { throw 'The runtime application must never be the verified setup client.' }
  if ([string]$principal.id -ine $PrincipalObjectId -or [string]$principal.servicePrincipalType -cne 'Application' -or
      [string]$principal.appId -ine $ExpectedApplicationId -or [string]$principal.appOwnerOrganizationId -ine $TenantId) {
    throw 'The federated runtime service principal must match the explicit application and belong to the selected tenant.'
  }
  $application = Invoke-GraphRestRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/applications/${ExpectedApplicationObjectId}?`$select=id,appId,signInAudience,keyCredentials,passwordCredentials" -TenantId $TenantId -PreserveDateStrings
  Assert-MaesterGraphStringProperties -Object $application -Properties @('id', 'appId', 'signInAudience')
  if ([string]$application.id -ine $ExpectedApplicationObjectId -or [string]$application.appId -ine $ExpectedApplicationId -or
      [string]$application.signInAudience -cne 'AzureADMyOrg') {
    throw 'The federated runtime application must match the explicit object/client IDs and be single-tenant.'
  }
  $existingCredentials = @(
    Get-MaesterExistingCredentialMetadata -Object $application -OwnerType 'application'
    Get-MaesterExistingCredentialMetadata -Object $principal -OwnerType 'servicePrincipal'
  ) | Sort-Object { $_.ownerType }, { $_.type }, { $_.keyId }
  $federatedCredentials = @(Get-MaesterFederatedCredentialInventory -TenantId $TenantId -ApplicationObjectId $ExpectedApplicationObjectId)
  $matchingCredentials = @($federatedCredentials | Where-Object {
    $_.issuer -ceq $ExpectedFederatedCredentialIssuer -and $_.subject -ceq $ExpectedFederatedCredentialSubject -and
    $_.audiences.Count -eq 1 -and $_.audiences[0] -ceq 'api://AzureADTokenExchange'
  })
  if ($matchingCredentials.Count -ne 1) {
    throw 'Exactly one federated credential must match the expected issuer, subject and single token-exchange audience.'
  }
  $targetProvenance = [ordered]@{
    targetType = $TargetType; applicationId = $ExpectedApplicationId; applicationObjectId = $ExpectedApplicationObjectId
    appOwnerOrganizationId = $TenantId; signInAudience = 'AzureADMyOrg'
    selectedFederatedCredentialId = $matchingCredentials[0].id
    expectedIssuer = $ExpectedFederatedCredentialIssuer; expectedSubject = $ExpectedFederatedCredentialSubject
    audience = 'api://AzureADTokenExchange'
    preservedFederatedCredentials = @($federatedCredentials)
    existingApplicationCredentials = @($existingCredentials)
    existingTrustNotice = 'All existing federated trusts and application/service-principal credentials are preserved and can exercise the new application grants. Approval applies to this whole runtime identity, not only the selected pipeline trust. Credential metadata is displayed; secret and certificate material is excluded.'
  }
}

$graphServicePrincipal = Invoke-GraphRestRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'" -TenantId $TenantId
if (@($graphServicePrincipal.value).Count -ne 1 -or
    ($graphServicePrincipal.PSObject.Properties['@odata.nextLink'] -and $graphServicePrincipal.'@odata.nextLink')) {
  throw 'Exactly one Microsoft Graph service principal must be returned in the selected tenant.'
}

$resourceServicePrincipal = $graphServicePrincipal.value[0]
if ($resourceServicePrincipal.appId -ne '00000003-0000-0000-c000-000000000000') {
  throw 'The returned service principal is not Microsoft Graph.'
}
$appRoles = @($resourceServicePrincipal.appRoles | Where-Object { $_.value -and $_.isEnabled -and $_.allowedMemberTypes -contains 'Application' })
$existingAssignmentList = @(Get-MaesterGraphAssignmentList -TenantId $TenantId -PrincipalObjectId $PrincipalObjectId)

# Validate the complete requested role set before making the first assignment.
$requestedRoles = @(
  foreach ($appRoleValue in @($AppRoleValues | Select-Object -Unique)) {
    $match = @($appRoles | Where-Object { $_.value -eq $appRoleValue })
    if ($match.Count -ne 1) {
      throw "Exactly one enabled application role '$appRoleValue' must exist on Microsoft Graph."
    }
    if ($functionMode) {
      if ($match[0].value -cne $appRoleValue -or $match[0].id -isnot [string] -or
          $match[0].id -ine $functionContract.roles[$appRoleValue] -or
          $match[0].isEnabled -isnot [bool] -or $match[0].allowedMemberTypes -isnot [array] -or
          'Application' -cnotin $match[0].allowedMemberTypes) { throw 'Function application role identifier mismatch.' }
    } elseif (-not $manifest.applicationRoles.ContainsKey($appRoleValue) -or
        [string]$match[0].id -ine [string]$manifest.applicationRoles[$appRoleValue].applicationRoleId) {
      throw "Application role '$appRoleValue' does not match the reviewed manifest identifier."
    }
    $match[0]
  }
)
$missingRoles = @($requestedRoles | Where-Object {
  $roleId = $_.id
  -not @($existingAssignmentList | Where-Object {
    $_.principalId -eq $PrincipalObjectId -and $_.resourceId -eq $resourceServicePrincipal.id -and $_.appRoleId -eq $roleId
  }).Count
})
if ($functionMode) {
  $delta = @(foreach ($entry in $functionContract.roles.GetEnumerator()) {
    if (-not @($existingAssignmentList | Where-Object {
      $_.principalId -ieq $PrincipalObjectId -and $_.resourceId -ieq $resourceServicePrincipal.id -and $_.appRoleId -ieq $entry.Value
    }).Count) { $entry.Key }
  })
  if ($delta.Count -ne $AppRoleValues.Count -or @($delta | Where-Object { $_ -cnotin $AppRoleValues }).Count) {
    throw 'Function delta requires exact assigned roles and every missing operation. Review existing alternatives separately.'
  }
}
# A narrower desired profile does not revoke previously granted capabilities.
# Show their effective permission surface, including optional writes, during review.
$existingGraphRoles = @(
  foreach ($assignment in $existingAssignmentList) {
    if ($assignment.principalId -ne $PrincipalObjectId -or $assignment.resourceId -ne $resourceServicePrincipal.id) { continue }
    $existingRole = @($resourceServicePrincipal.appRoles | Where-Object { $_.id -eq $assignment.appRoleId })
    $roleName = if ($existingRole.Count -eq 1) { [string]$existingRole[0].value } else { 'unresolved-role' }
    "$($resourceServicePrincipal.id)/$($assignment.appRoleId)/$roleName"
  }
) | Sort-Object -Unique
$existingOptionalCapabilities = @(
  foreach ($name in @('Mail.Send', 'ReportSettings.ReadWrite.All', 'Sites.Read.All')) {
    $roleId = $manifest.applicationRoles[$name].applicationRoleId
    if (@($existingAssignmentList | Where-Object {
      $_.principalId -eq $PrincipalObjectId -and $_.resourceId -eq $resourceServicePrincipal.id -and $_.appRoleId -eq $roleId
    }).Count) { $name }
  }
)
$effectiveRoles = @($AppRoleValues) + @($existingOptionalCapabilities)
$consequences = [ordered]@{}
foreach ($supplement in @($manifest.reviewedSupplements)) {
  if ($supplement.role -in $effectiveRoles -and $supplement.ContainsKey('consequence')) {
    $consequences[$supplement.role] = $supplement.consequence
  }
}
if ('Mail.Send' -in $effectiveRoles) { $consequences['Mail.Send'] = $manifest.capabilityConsequences.MailSend }
if ('ReportSettings.ReadWrite.All' -in $effectiveRoles) { $consequences['ReportSettings.ReadWrite.All'] = $manifest.capabilityConsequences.ReportSettingsWrite }
$plan = New-MaesterConsentPlan -TenantId $TenantId -PrincipalObjectId $PrincipalObjectId `
  -Capability 'GraphApplicationRoles' -ManifestVersion $manifest.manifestVersion `
  -ManifestSha256 (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant() `
  -Desired @($requestedRoles | ForEach-Object { "$($resourceServicePrincipal.id)/$($_.id)/$($_.value)" }) `
  -Missing @($missingRoles | ForEach-Object { "$($resourceServicePrincipal.id)/$($_.id)/$($_.value)" }) `
  -Details @{ targetProvenance = $targetProvenance; maesterVersion = $MaesterVersion; profile = $PermissionProfile; includeMailSend = $IncludeMailSend; includeReportSettingsWrite = $IncludeReportSettingsWrite; consequences = $consequences; preservedExistingGraphRoles = @($existingGraphRoles); preservedExistingOptionalCapabilities = @($existingOptionalCapabilities); existingAccessNotice = 'Existing grants are preserved. A disabled desired capability does not revoke existing access; existing report-setting write authority can still permit tenant privacy changes during assessment. Existing Mail.Send authority alone does not configure or trigger report delivery.' }
if (-not $Apply) { return $plan }
Assert-MaesterConsentPlanApproval -Plan $plan -ApprovedPlanHash $ApprovedPlanHash

if ($null -ne $OwnershipSession) {
  Import-Module (Join-Path $PSScriptRoot 'Maester-OwnershipJournal.psm1') -ErrorAction Stop
  $guard = @{}
  if ($functionMode) { $guard.ExpectedFunctionOwnershipId = $plan.details.targetProvenance.ownershipId }
  $journal = Get-MaesterOwnershipJournal -Session $OwnershipSession @guard
  if ($automationMode -ne $journal.binding.Contains('automationFirstGenerationId') -or
      ($automationMode -and ($journal.records.Count -or $journal.binding.automationGrantPlanHash -cne $plan.planHash -or
        $journal.binding.automationFirstGenerationId -cne $AutomationFirstGenerationId -or
        $journal.binding.automationReceiptSha256 -cne $AutomationReceiptSha256 -or
        ![string]::Equals($journal.binding.runtimeResourceId,$AutomationResourceId,[StringComparison]::OrdinalIgnoreCase)))) {
    throw 'Automation approval requires its matching unused first-generation journal.'
  }
  if (-not $functionMode -and $journal.binding.Contains('functionFirstGenerationId')) {
    throw 'A first-generation Function journal cannot authorize a common grant.'
  }
  if ($functionMode -and $journal.records.Count) { throw 'Function setup requires an unused journal.' }
  if ($journal.binding.tenantId -ine $TenantId -or
      $journal.binding.setupClientId -ine (Get-MaesterGraphSetupClientId -TenantId $TenantId)) {
    throw 'The ownership journal does not match this Graph grant target.'
  }
  if (@($journal.records | Where-Object { $_.state -in @('pending', 'deleting', 'conflict') }).Count) {
    throw 'The ownership journal contains unresolved operations. Resolve them before granting more access.'
  }
  $binding = $journal.binding
  if ($functionMode -and ($binding.solutionName -cne 'function-app' -or
      $binding.runtimeResourceId -ine $FunctionResourceId -or
      -not $FunctionResourceId.StartsWith("$($binding.resourceGroupId)/providers/Microsoft.Web/sites/", [StringComparison]::OrdinalIgnoreCase))) {
    throw 'Function journal must match the exact runtime resource.'
  }
  $hasExplicitBinding = $binding.Contains('runtimePrincipalId')
  $boundPrincipalMatches = $hasExplicitBinding -and $binding.runtimePrincipalId -ieq $PrincipalObjectId
  if ($TargetType -ceq 'FederatedApplication') {
    $endpointProofCount = 0
    foreach ($receipt in $journal.records) {
      if ($receipt.kind -cne 'AdoServiceConnectionBinding' -or $receipt.state -cne 'applied') { continue }

      $expected = $receipt.expected
      $after = $receipt.after
      $objectMatches = $expected['applicationObjectId'] -is [string] -and
        [string]::Equals($expected['applicationObjectId'], $ExpectedApplicationObjectId, [StringComparison]::OrdinalIgnoreCase)
      $clientMatches = $expected['appId'] -is [string] -and
        [string]::Equals($expected['appId'], $ExpectedApplicationId, [StringComparison]::OrdinalIgnoreCase)
      $afterClientMatches = $after['appId'] -is [string] -and
        [string]::Equals($after['appId'], $ExpectedApplicationId, [StringComparison]::OrdinalIgnoreCase)
      if (-not ($objectMatches -or $clientMatches -or $afterClientMatches)) { continue }

      # Related receipts can contradict the verified identity even without proving ownership.
      if (($expected.Contains('applicationObjectId') -and -not $objectMatches) -or
          ($expected.Contains('appId') -and -not $clientMatches) -or
          ($after.Contains('appId') -and -not $afterClientMatches)) {
        throw 'An applied endpoint receipt contradicts the verified application and cannot establish an exact deployment binding.'
      }
      foreach ($field in @('runtimePrincipalId', 'servicePrincipalId')) {
        # Journal GUIDs and the verified principal ID use lowercase canonical form.
        if ($expected.Contains($field) -and
            ($expected[$field] -isnot [string] -or
             -not [string]::Equals($expected[$field], $PrincipalObjectId, [StringComparison]::Ordinal))) {
          throw 'An applied endpoint receipt contradicts the verified principal and cannot establish an exact deployment binding.'
        }
      }

      if (-not $hasExplicitBinding -and $binding.solutionName -ceq 'azure-devops' -and
          $binding.Contains('organizationId') -and $binding.Contains('projectId') -and
          $expected.organizationId -ceq $binding.organizationId -and $expected.projectId -ceq $binding.projectId -and
          $expected.serviceConnectionId -ceq $receipt.exactIds.serviceConnectionId -and
          $objectMatches -and $clientMatches -and $afterClientMatches -and
          $after['issuer'] -ceq $ExpectedFederatedCredentialIssuer -and $after['subject'] -ceq $ExpectedFederatedCredentialSubject -and
          $after['isReady'] -is [bool] -and $after['isReady'] -and $after['isDraft'] -is [bool] -and -not $after['isDraft']) {
        $endpointProofCount++
      }
    }
    if (-not $hasExplicitBinding) { $boundPrincipalMatches = $endpointProofCount -eq 1 }
  }
  if (-not $boundPrincipalMatches) {
    throw 'The ownership journal lacks an exact deployment binding for this verified Graph grant principal.'
  }
}
$createdAssignment = $false
foreach ($role in $requestedRoles) {
  $alreadyAssigned = @($existingAssignmentList | Where-Object {
    $_.principalId -eq $PrincipalObjectId -and $_.resourceId -eq $resourceServicePrincipal.id -and $_.appRoleId -eq $role.id
  })
  if ($alreadyAssigned.Count -gt 0) {
    Write-Host "App role '$($role.value)' already assigned."
    continue
  }

  $body = @{
    principalId = $PrincipalObjectId
    resourceId  = $resourceServicePrincipal.id
    appRoleId   = $role.id
  } | ConvertTo-Json

  if ($functionMode -or $automationMode) {
    $assignment = @{
      PlannerMode=$PlannerMode; Plan=$plan; ApprovedPlanHash=$ApprovedPlanHash; Session=$OwnershipSession
      ResourceId=$resourceServicePrincipal.id; RoleName=$role.value; RoleId=$role.id
    }
    $transport = if ($automationMode) { @{AutomationAssignment=$assignment} } else { @{FunctionAssignment=$assignment} }
    $result = Invoke-GraphRestRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalObjectId/appRoleAssignments" -TenantId $TenantId @transport
    $response = $result.Response
    $ownershipOperation = $result.Operation
    $expected = $ownershipOperation.expected
  } else {
    $ownershipOperation = $null
    if ($null -ne $OwnershipSession) {
      $expected = @{ principalId = $PrincipalObjectId.ToLowerInvariant(); resourceId = ([string]$resourceServicePrincipal.id).ToLowerInvariant(); appRoleId = ([string]$role.id).ToLowerInvariant() }
      $ownershipOperation = Start-MaesterOwnedOperation -Session $OwnershipSession -Key "graph-role:$($expected.principalId):$($expected.resourceId):$($expected.appRoleId)" `
        -Kind GraphAppRoleAssignment -Ownership Created -PlanHash $plan.planHash -Expected $expected
    }
    $response = Invoke-GraphRestRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalObjectId/appRoleAssignments" -Body $body -ContentType 'application/json' -TenantId $TenantId
  }
  if ($null -ne $OwnershipSession) {
    # A missing/malformed response remains pending; never discover an ID by name
    # or automatically repeat the POST after an uncertain outcome.
    $hasId = $null -ne $response -and $(if ($response -is [System.Collections.IDictionary]) { $response.Contains('id') } else { $null -ne $response.PSObject.Properties['id'] })
    if (-not $hasId -or $response.id -isnot [string] -or [string]::IsNullOrWhiteSpace($response.id)) {
      throw 'Graph grant returned no exact assignment ID. Ownership remains pending; stop and review the uncertain write.'
    }
    $exactIds = @{ assignmentId = $response.id }
    foreach ($field in @('principalId', 'resourceId', 'appRoleId')) {
      $hasField = if ($response -is [System.Collections.IDictionary]) { $response.Contains($field) } else { $null -ne $response.PSObject.Properties[$field] }
      if (-not $hasField -or $response.$field -isnot [string] -or $response.$field -ine $expected[$field]) {
        $null = Set-MaesterOwnedOperationState -Session $OwnershipSession -OperationId $ownershipOperation.operationId -State conflict -ExactIds $exactIds
        throw 'Graph grant response identity differs from the approved tuple. The exact returned ID is retained as a conflict; no later grants were attempted.'
      }
    }
    $null = Complete-MaesterOwnedOperation -Session $OwnershipSession -OperationId $ownershipOperation.operationId -ExactIds $exactIds
  }
  if ($automationMode) { $null = Get-MaesterOwnershipJournal -Session $OwnershipSession }
  $createdAssignment = $true
}

# Read back exact principal/resource/role tuples before reporting completion.
# A short, read-only retry permits normal directory propagation after creation.
if ($createdAssignment) {
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    $observedAssignments = @(Get-MaesterGraphAssignmentList -TenantId $TenantId -PrincipalObjectId $PrincipalObjectId)
    $missingRoles = @($requestedRoles | Where-Object {
      $roleId = $_.id
      -not @($observedAssignments | Where-Object {
        $_.principalId -eq $PrincipalObjectId -and $_.resourceId -eq $resourceServicePrincipal.id -and $_.appRoleId -eq $roleId
      }).Count
    })
    if ($missingRoles.Count -eq 0) { break }
    if ($attempt -lt 3) { Start-Sleep -Seconds 2 }
  }
  if ($missingRoles.Count -gt 0) {
    throw "Graph assignments could not be verified for: $($missingRoles.value -join ', '). Rerun after directory propagation; existing grants will be preserved."
  }
}

Write-Host 'Graph app role assignment completed and verified.'
return $plan
