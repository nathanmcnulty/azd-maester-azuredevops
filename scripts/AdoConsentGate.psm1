#Requires -Version 7.4
Set-StrictMode -Version Latest

function Get-MaesterExpectedGraphRoleNames {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][ValidateSet('Minimal', 'Extended')][string]$PermissionProfile,
    [bool]$IncludeMailSend = $false
  )

  $minimal = @(
    'Directory.Read.All',
    'DirectoryRecommendations.Read.All',
    'IdentityRiskEvent.Read.All',
    'Policy.Read.All',
    'Policy.Read.ConditionalAccess',
    'RoleManagement.Read.All',
    'Reports.Read.All',
    'UserAuthenticationMethod.Read.All'
  )

  $extendedExtra = @(
    'DeviceManagementConfiguration.Read.All',
    'DeviceManagementServiceConfig.Read.All',
    'DeviceManagementManagedDevices.Read.All',
    'DeviceManagementRBAC.Read.All',
    'PrivilegedAccess.Read.AzureAD',
    'ReportSettings.Read.All',
    'RoleEligibilitySchedule.Read.Directory',
    'SecurityIdentitiesHealth.Read.All',
    'SecurityIdentitiesSensors.Read.All',
    'SharePointTenantSettings.Read.All',
    'ThreatHunting.Read.All'
  )

  $roles = if ($PermissionProfile -ceq 'Minimal') { @($minimal) } else { @($minimal + $extendedExtra) }
  if ($IncludeMailSend) {
    $roles += 'Mail.Send'
  }
  return @($roles | Select-Object -Unique)
}

function Assert-MaesterMailConfiguration {
  [CmdletBinding()]
  param(
    [AllowEmptyString()][string]$MailRecipient = '',
    [AllowEmptyString()][string]$MailSender = '',
    [bool]$ApproveMailSendGrant = $false,
    [bool]$VerifiedEffectiveSenderScope = $false,
    [AllowEmptyString()][string]$SenderScopeEvidence = ''
  )

  $recipientTrimmed = if ([string]::IsNullOrWhiteSpace($MailRecipient)) { '' } else { $MailRecipient.Trim() }
  $senderTrimmed = if ([string]::IsNullOrWhiteSpace($MailSender)) { '' } else { $MailSender.Trim() }
  $evidenceTrimmed = if ([string]::IsNullOrWhiteSpace($SenderScopeEvidence)) { '' } else { $SenderScopeEvidence.Trim() }

  if ([string]::IsNullOrWhiteSpace($recipientTrimmed)) {
    return [pscustomobject]@{
      Enabled       = $false
      MailRecipient = ''
      MailSender    = ''
    }
  }

  if ([string]::IsNullOrWhiteSpace($senderTrimmed)) {
    throw ("consent.mailSenderScopeRequired: MAIL_RECIPIENT is configured without an explicit approved sender mailbox (MAIL_SENDER / -MailSender). " +
      "Using the recipient as UserId does not scope tenant-wide Mail.Send. Configure MAIL_SENDER and prove effective mailbox restriction before enabling mail mode.")
  }

  if (-not $ApproveMailSendGrant) {
    throw ("consent.mailSendScopeApprovalRequired: Configuring mail delivery to '$recipientTrimmed' from approved sender '$senderTrimmed' " +
      "requires explicit mailbox-scope approval (-ApproveMailSendGrant / APPROVE_MAIL_SEND_GRANT=true) confirming Mail.Send is scoped to '$senderTrimmed'.")
  }

  if (-not $VerifiedEffectiveSenderScope -or [string]::IsNullOrWhiteSpace($evidenceTrimmed)) {
    throw ("consent.mailSenderScopeNotProven: Mail mode to '$recipientTrimmed' from '$senderTrimmed' remains blocked because effective mailbox restriction " +
      "is not separately proven. Microsoft documents that Exchange Application RBAC is additive with Entra application Mail.Send and can leave tenant-wide " +
      "send authority. Prove effective mailbox restriction separately (-VerifiedEffectiveSenderScope with -SenderScopeEvidence) before enabling mail mode.")
  }

  return [pscustomobject]@{
    Enabled             = $true
    MailRecipient       = $recipientTrimmed
    MailSender          = $senderTrimmed
    SenderScopeEvidence = $evidenceTrimmed
  }
}

function Resolve-MaesterGraphGrantPlan {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$PrincipalObjectId,
    [Parameter(Mandatory)]$GraphServicePrincipal,
    [AllowEmptyCollection()][object[]]$CurrentAssignments = @(),
    [Parameter(Mandatory)][ValidateSet('Minimal', 'Extended')][string]$PermissionProfile,
    [bool]$IncludeMailSend = $false
  )

  $graphResourceId = [string]$GraphServicePrincipal.id
  if ([string]::IsNullOrWhiteSpace($graphResourceId) -or [string]$GraphServicePrincipal.appId -cne '00000003-0000-0000-c000-000000000000') {
    throw 'consent.invalidGraphServicePrincipal: Expected Microsoft Graph service principal.'
  }

  $requiredNames = Get-MaesterExpectedGraphRoleNames -PermissionProfile $PermissionProfile -IncludeMailSend $IncludeMailSend
  $rolesByValue = @{}
  foreach ($role in @($GraphServicePrincipal.appRoles)) {
    if ($role -and $role.isEnabled -eq $true -and @($role.allowedMemberTypes) -contains 'Application' -and $role.value) {
      $rolesByValue[[string]$role.value] = [string]$role.id
    }
  }

  $assignedIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $currentAssignmentIds = [Collections.Generic.List[string]]::new()
  foreach ($assignment in @($CurrentAssignments)) {
    if ($null -eq $assignment) { continue }
    if ($assignment.PSObject.Properties['id'] -and -not [string]::IsNullOrWhiteSpace([string]$assignment.id)) {
      $currentAssignmentIds.Add([string]$assignment.id)
    }
    if ([string]$assignment.principalId -eq $PrincipalObjectId -and [string]$assignment.resourceId -eq $graphResourceId) {
      $null = $assignedIds.Add([string]$assignment.appRoleId)
    }
  }

  $missingRoles = [Collections.Generic.List[string]]::new()
  $satisfiedRoles = [Collections.Generic.List[string]]::new()
  foreach ($name in $requiredNames) {
    if (-not $rolesByValue.ContainsKey($name)) {
      throw "consent.missingGraphRoleDefinition: Enabled application role '$name' was not found on Microsoft Graph."
    }
    if ($assignedIds.Contains($rolesByValue[$name])) {
      $satisfiedRoles.Add($name)
    }
    else {
      $missingRoles.Add($name)
    }
  }

  return [pscustomobject]@{
    PrincipalObjectId    = $PrincipalObjectId
    GraphResourceId      = $graphResourceId
    PermissionProfile    = $PermissionProfile
    IncludeMailSend      = $IncludeMailSend
    RequiredRoles        = @($requiredNames)
    SatisfiedRoles       = @($satisfiedRoles)
    MissingRoles         = @($missingRoles)
    RequiresGrantChanges = ($missingRoles.Count -gt 0)
    CurrentAssignmentIds = @($currentAssignmentIds | Sort-Object -Unique)
  }
}

function Assert-MaesterConsentGate {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$GrantPlan,
    [bool]$ApproveGraphGrantChanges = $false,
    [bool]$ApproveMailSendGrant = $false,
    [bool]$SkipGraphGrantChanges = $false
  )

  if (-not $GrantPlan.RequiresGrantChanges) {
    return [pscustomobject]@{
      Action = 'NoGrantChangesRequired'
      Reason = 'All required Graph application roles are already assigned to this workload identity.'
    }
  }

  $missingList = ($GrantPlan.MissingRoles -join ', ')
  if ($SkipGraphGrantChanges) {
    throw "consent.grantChangesRequiredWhileSkipped: Narrow lab mode (-SkipGraphGrantChanges) cannot proceed because required Graph roles are missing ($missingList)."
  }

  if (-not $ApproveGraphGrantChanges) {
    throw ("consent.explicitApprovalRequired: Applying missing Graph roles ($missingList) to principal '$($GrantPlan.PrincipalObjectId)' " +
      "requires the #36 tenant-owned setup client and explicit consent review, or explicit -ApproveGraphGrantChanges / APPROVE_GRAPH_GRANT_CHANGES=true " +
      "after reviewing the consent plan. Use -SkipGraphGrantChanges / SKIP_GRAPH_GRANT_CHANGES=true on an already-approved workload identity for narrow lab testing.")
  }

  if (@($GrantPlan.MissingRoles) -contains 'Mail.Send' -and -not $ApproveMailSendGrant) {
    throw ("consent.mailSendScopeApprovalRequired: Granting 'Mail.Send' to principal '$($GrantPlan.PrincipalObjectId)' " +
      "requires explicit mailbox-scope review (-ApproveMailSendGrant / APPROVE_MAIL_SEND_GRANT=true).")
  }

  return [pscustomobject]@{
    Action = 'ApplyApprovedGrantChanges'
    Reason = "Explicit consent approval supplied for missing Graph roles: $missingList"
  }
}

function Get-MaesterGraphAppRoleAssignments {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$PrincipalObjectId,
    [Parameter(Mandatory)][string]$TenantId
  )

  $items = [Collections.Generic.List[object]]::new()
  $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $expectedPath = "/v1.0/servicePrincipals/$PrincipalObjectId/appRoleAssignments"
  $uri = "https://graph.microsoft.com$expectedPath"
  for ($page = 0; $page -lt 100 -and $uri; $page++) {
    if (-not $visited.Add($uri)) {
      throw 'consent.graphPagingLoop: Graph appRoleAssignments paging repeated a page.'
    }
    $parsed = $null
    if (-not [uri]::TryCreate($uri, [UriKind]::Absolute, [ref]$parsed) -or
        $parsed.Scheme -cne 'https' -or $parsed.Host -cne 'graph.microsoft.com' -or
        -not $parsed.IsDefaultPort -or $parsed.UserInfo -or $parsed.AbsolutePath -cne $expectedPath) {
      throw "consent.unsafeNextLink: Graph continuation URI '$uri' is outside the expected secure collection."
    }
    $response = Invoke-GraphRestRequest -Method GET -Uri $uri -TenantId $TenantId
    if ($null -eq $response -or -not $response.PSObject.Properties['value'] -or $response.value -isnot [Collections.IList]) {
      throw 'consent.malformedGraphPage: Graph appRoleAssignments response is missing its value collection.'
    }
    foreach ($entry in @($response.value)) {
      $items.Add($entry)
    }
    $nextProp = $response.PSObject.Properties['@odata.nextLink']
    $uri = if ($nextProp -and $nextProp.Value) { [string]$nextProp.Value } else { $null }
  }
  if ($uri) {
    throw 'consent.graphPagingLimit: Graph appRoleAssignments paging exceeded its limit.'
  }
  return @($items.ToArray())
}

Export-ModuleMember -Function Get-MaesterExpectedGraphRoleNames, Assert-MaesterMailConfiguration, Resolve-MaesterGraphGrantPlan, Assert-MaesterConsentGate, Get-MaesterGraphAppRoleAssignments
