# Shared predown cleanup helpers for azd-maester solutions.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Maester-Helpers.psm1') -Force

function Resolve-TargetSubscriptionId {
  param([Parameter(Mandatory = $false)][string]$SubscriptionId)

  if ([string]::IsNullOrWhiteSpace($SubscriptionId)) {
    $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID
  }
  if ([string]::IsNullOrWhiteSpace($SubscriptionId)) {
    throw 'AZURE_SUBSCRIPTION_ID is required for cleanup.'
  }

  return $SubscriptionId
}

function Remove-ResourceGroupLocks {
  param(
    [Parameter(Mandatory = $true)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $true)]
    [string]$ResourceGroupName
  )

  if ([string]::IsNullOrWhiteSpace($SubscriptionId) -or [string]::IsNullOrWhiteSpace($ResourceGroupName)) {
    return
  }

  Write-Host "Removing resource locks in '$ResourceGroupName' (if any)..."
  $locksUrl = "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Authorization/locks?api-version=2016-09-01"
  $armToken = az account get-access-token --subscription $SubscriptionId --resource https://management.azure.com/ --query accessToken -o tsv 2>$null
  $locksPayload = $null
  try {
    $locksPayload = Invoke-RestMethod -Method GET -Uri $locksUrl -Headers @{ Authorization = "Bearer $armToken" }
  }
  catch {
    return
  }
  if (-not $locksPayload) {
    return
  }

  try {
    $lockIds = @($locksPayload.value | ForEach-Object { $_.id } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    foreach ($lockId in $lockIds) {
      Write-Host "  Removing lock: $($lockId.Split('/')[-1])"
      & az lock delete --ids $lockId --subscription $SubscriptionId | Out-Null
      if ($LASTEXITCODE -ne 0) {
        Write-Warning "Failed to remove lock: $lockId"
      }
    }
    if ($lockIds.Count -gt 0) {
      Write-Host '  Waiting for lock deletions to propagate...'
      Start-Sleep -Seconds 15
    }
  }
  catch {
    Write-Warning 'Failed to parse lock list response.'
  }
}

function Remove-TrackedDirectoryRoleAssignments {
  param(
    [Parameter(Mandatory = $false)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false)]
    [AllowEmptyCollection()]
    [string[]]$AssignmentIds = @()
  )

  if (@($AssignmentIds).Count -eq 0) {
    return
  }

  $SubscriptionId = Resolve-TargetSubscriptionId -SubscriptionId $SubscriptionId
  Write-Host 'Removing Teams Reader Entra role assignments created by this environment...'
  $graphToken = az account get-access-token --subscription $SubscriptionId --resource https://graph.microsoft.com/ --query accessToken -o tsv 2>$null
  $graphHeaders = @{ Authorization = "Bearer $graphToken" }
  foreach ($assignmentId in @($AssignmentIds)) {
    if ([string]::IsNullOrWhiteSpace($assignmentId)) {
      continue
    }

    try {
      Invoke-RestMethod -Method DELETE -Uri "https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments/$assignmentId" -Headers $graphHeaders | Out-Null
    }
    catch {
      Write-Warning "Failed to remove Teams Reader role assignment id '$assignmentId'."
    }
  }
}

function Remove-TrackedAzureRoleAssignments {
  param(
    [Parameter(Mandatory = $false)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false)]
    [AllowEmptyCollection()]
    [string[]]$RoleAssignmentIds = @()
  )

  if (@($RoleAssignmentIds).Count -eq 0) {
    return
  }

  $SubscriptionId = Resolve-TargetSubscriptionId -SubscriptionId $SubscriptionId
  Write-Host 'Removing Azure RBAC role assignments created by this environment...'
  foreach ($roleAssignmentId in @($RoleAssignmentIds)) {
    if ([string]::IsNullOrWhiteSpace($roleAssignmentId)) {
      continue
    }

    & az role assignment delete --ids $roleAssignmentId --subscription $SubscriptionId | Out-Null
    if ($LASTEXITCODE -ne 0) {
      Write-Warning "Failed to remove Azure RBAC role assignment id '$roleAssignmentId'."
    }
  }
}

function Remove-TrackedAppRoleAssignments {
  param(
    [Parameter(Mandatory = $false)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false)]
    [string]$PrincipalObjectId,

    [Parameter(Mandatory = $false)]
    [AllowEmptyCollection()]
    [string[]]$AssignmentIds = @()
  )

  if ([string]::IsNullOrWhiteSpace($PrincipalObjectId) -or @($AssignmentIds).Count -eq 0) {
    return
  }

  $SubscriptionId = Resolve-TargetSubscriptionId -SubscriptionId $SubscriptionId
  Write-Host 'Removing appRoleAssignments created by this environment...'
  $graphToken = az account get-access-token --subscription $SubscriptionId --resource https://graph.microsoft.com/ --query accessToken -o tsv 2>$null
  $graphHeaders = @{ Authorization = "Bearer $graphToken" }
  foreach ($assignmentId in @($AssignmentIds)) {
    if ([string]::IsNullOrWhiteSpace($assignmentId)) {
      continue
    }

    try {
      Invoke-RestMethod -Method DELETE -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalObjectId/appRoleAssignments/$assignmentId" -Headers $graphHeaders | Out-Null
    }
    catch {
      Write-Warning "Failed to remove appRoleAssignment id '$assignmentId'."
    }
  }
}

function Remove-ExchangeRbacAssignments {
  param(
    [Parameter(Mandatory = $false)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false)]
    [string]$RoleAssigneeDisplayName,
    [string[]]$AssignmentIds = @(),
    [string[]]$MappingIds = @()
  )

  $exactIdsOnly = $PSBoundParameters.ContainsKey('AssignmentIds') -or $PSBoundParameters.ContainsKey('MappingIds')
  if (($exactIdsOnly -and ($AssignmentIds.Count + $MappingIds.Count) -eq 0) -or
      (-not $exactIdsOnly -and [string]::IsNullOrWhiteSpace($RoleAssigneeDisplayName))) {
    return
  }

  $SubscriptionId = Resolve-TargetSubscriptionId -SubscriptionId $SubscriptionId
  Write-Host 'Attempting Exchange RBAC cleanup (best-effort)...'
  try {
    if (-not (Test-ModuleAvailable -ModuleName 'ExchangeOnlineManagement')) {
      Write-Warning 'ExchangeOnlineManagement module is not available. Skipping Exchange RBAC cleanup.'
      return
    }

    $exoToken = $null
    $exoOrganization = $null
    try {
      $exoToken = (az account get-access-token --subscription $SubscriptionId --resource https://outlook.office365.com --query accessToken -o tsv 2>$null)
      if ($exoToken) {
        try {
          $graphToken = az account get-access-token --subscription $SubscriptionId --resource https://graph.microsoft.com/ --query accessToken -o tsv 2>$null
          $orgData = Invoke-RestMethod -Method GET -Uri 'https://graph.microsoft.com/v1.0/organization?$select=verifiedDomains' -Headers @{ Authorization = "Bearer $graphToken" }
          if ($orgData.value -and $orgData.value.Count -gt 0) {
            $initialDomain = @($orgData.value[0].verifiedDomains | Where-Object { $_.isInitial -eq $true }) | Select-Object -First 1
            if ($initialDomain) {
              $exoOrganization = $initialDomain.name
            }
          }
        }
        catch {
        }
      }
    }
    catch {
    }

    if ($exoToken -and $exoOrganization) {
      Connect-ExchangeOnline -AccessToken $exoToken -Organization $exoOrganization -ShowBanner:$false | Out-Null
    }
    elseif ($exoToken) {
      Connect-ExchangeOnline -AccessToken $exoToken -ShowBanner:$false | Out-Null
    }
    else {
      Connect-ExchangeOnline -ShowBanner:$false -DisableWAM:$true | Out-Null
    }

    if ($exactIdsOnly) {
      foreach ($assignmentId in $AssignmentIds) {
        try {
          Remove-ManagementRoleAssignment -Identity $assignmentId -Confirm:$false -ErrorAction Stop
        }
        catch {
          Write-Warning "Could not remove Exchange role assignment '$assignmentId'. $($_.Exception.Message)"
        }
      }

      foreach ($mappingId in $MappingIds) {
        try {
          # Get-ServicePrincipal can return all entries for an unknown identity.
          $mapping = @(Get-ServicePrincipal -Identity $mappingId -ErrorAction Stop | Where-Object { $_.Guid -eq $mappingId })
          if ($mapping.Count -ne 1) { continue }
          $remainingAssignments = @(Get-ManagementRoleAssignment -RoleAssignee $mapping[0].ObjectId -ErrorAction Stop)
          if ($remainingAssignments.Count -gt 0) {
            Write-Warning "Preserving Exchange service principal mapping '$mappingId' because it still has role assignments."
            continue
          }
          Remove-ServicePrincipal -Identity $mappingId -Confirm:$false -ErrorAction Stop
        }
        catch {
          Write-Warning "Could not remove Exchange service principal mapping '$mappingId'. $($_.Exception.Message)"
        }
      }
      return
    }

    try {
      $assignments = Get-ManagementRoleAssignment -RoleAssignee $RoleAssigneeDisplayName -ErrorAction SilentlyContinue
      foreach ($assignment in @($assignments)) {
        if ($assignment.Role -ne 'View-Only Configuration') {
          continue
        }
        Remove-ManagementRoleAssignment -Identity $assignment.Identity -Confirm:$false -ErrorAction SilentlyContinue
      }
    }
    catch {
      Write-Warning ("Failed to remove Exchange management role assignments. Error: {0}" -f $_.Exception.Message)
    }

    try {
      Remove-ServicePrincipal -Identity $RoleAssigneeDisplayName -Confirm:$false -ErrorAction SilentlyContinue
    }
    catch {
    }
  }
  catch {
    Write-Warning ("Exchange RBAC cleanup encountered an error. Skipping. Error: {0}" -f $_.Exception.Message)
  }
}

function Invoke-MaesterStandardPreDownCleanup {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('AUTOMATION_MI_PRINCIPAL_ID', 'FUNCTION_APP_MI_PRINCIPAL_ID', 'CONTAINER_JOB_MI_PRINCIPAL_ID')]
    [string]$ManagedIdentityPrincipalEnvName
  )

  $envValues = Get-AzdEnvironmentValues
  if (-not $envValues -or $envValues.Count -eq 0) {
    Write-Warning 'Could not load azd environment values during predown cleanup. Skipping.'
    return
  }

  $resourceGroupName = Get-AzdEnvironmentValue -Values $envValues -Name 'AZURE_RESOURCE_GROUP'
  $subscriptionId = Get-AzdEnvironmentValue -Values $envValues -Name 'AZURE_SUBSCRIPTION_ID'
  $easyAuthAppObjectId = Get-AzdEnvironmentValue -Values $envValues -Name 'EASY_AUTH_ENTRA_APP_OBJECT_ID'
  $easyAuthAppClientId = Get-AzdEnvironmentValue -Values $envValues -Name 'EASY_AUTH_ENTRA_APP_CLIENT_ID'
  $miPrincipalId = Get-AzdEnvironmentValue -Values $envValues -Name $ManagedIdentityPrincipalEnvName
  $teamsRoleAssignmentIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'TEAMS_READER_ROLE_ASSIGNMENT_IDS'))
  $azureRoleAssignmentIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'AZURE_ROLE_ASSIGNMENT_IDS'))
  $exoAppRoleAssignmentIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'EXO_APPROLE_ASSIGNMENT_IDS'))
  $exoServicePrincipalDisplayName = Get-AzdEnvironmentValue -Values $envValues -Name 'EXO_SERVICE_PRINCIPAL_DISPLAY_NAME'

  Remove-TrackedDirectoryRoleAssignments -SubscriptionId $subscriptionId -AssignmentIds $teamsRoleAssignmentIds
  Remove-TrackedAzureRoleAssignments -SubscriptionId $subscriptionId -RoleAssignmentIds $azureRoleAssignmentIds
  Remove-TrackedAppRoleAssignments -SubscriptionId $subscriptionId -PrincipalObjectId $miPrincipalId -AssignmentIds $exoAppRoleAssignmentIds
  Remove-ExchangeRbacAssignments -SubscriptionId $subscriptionId -RoleAssigneeDisplayName $exoServicePrincipalDisplayName

  if (-not [string]::IsNullOrWhiteSpace($resourceGroupName)) {
    Remove-WebAppEasyAuthEntraApplications `
      -ResourceGroupName $resourceGroupName `
      -SubscriptionId $subscriptionId `
      -AdditionalApplicationObjectIds @($easyAuthAppObjectId) `
      -AdditionalClientIds @($easyAuthAppClientId)
  }

  Remove-ResourceGroupLocks -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName
}

function Invoke-AdoRest {
  param(
    [Parameter(Mandatory = $true)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $true)]
    [ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')]
    [string]$Method,

    [Parameter(Mandatory = $true)]
    [string]$Uri,

    [Parameter(Mandatory = $false)]
    $Body,

    [Parameter(Mandatory = $false)]
    [switch]$AllowNotFound
  )

  $adoToken = az account get-access-token --subscription $SubscriptionId --resource '499b84ac-1321-427f-aa17-267ca6975798' --query accessToken -o tsv 2>$null
  $adoHeaders = @{ Authorization = "Bearer $adoToken" }

  $invokeParams = @{
    Method  = $Method
    Uri     = $Uri
    Headers = $adoHeaders
  }

  if ($PSBoundParameters.ContainsKey('Body') -and $null -ne $Body) {
    $bodyStr = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 20 -Compress }
    $invokeParams['Body'] = $bodyStr
    $invokeParams['ContentType'] = 'application/json'
  }

  try {
    $result = Invoke-RestMethod @invokeParams -SkipHttpErrorCheck -StatusCodeVariable responseStatus
    if ($responseStatus -eq 404 -and $AllowNotFound) {
      return $null
    }
    if ($responseStatus -ge 400) {
      $message = $null
      if ($result -and $result.PSObject.Properties['message']) {
        $message = [string]$result.message
      }
      elseif ($result -and $result.PSObject.Properties['value'] -and $result.value.PSObject.Properties['Message']) {
        $message = [string]$result.value.Message
      }

      if ([string]::IsNullOrWhiteSpace($message)) {
        throw "Azure DevOps REST call failed: $Method $Uri. HTTP $responseStatus"
      }
      throw "Azure DevOps REST call failed: $Method $Uri. $message"
    }
    return $result
  }
  catch {
    if ($AllowNotFound -and $_.Exception.Message -match '404|Not Found') {
      return $null
    }
    throw
  }
}

function Remove-AdoServiceConnectionById {
  param(
    [Parameter(Mandatory = $true)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $true)]
    [string]$Organization,

    [Parameter(Mandatory = $true)]
    [string]$ProjectEncoded,

    [Parameter(Mandatory = $true)]
    [string]$ServiceConnectionId,

    [Parameter(Mandatory = $false)]
    [string]$ProjectId
  )

  $deleteUris = @()
  if (-not [string]::IsNullOrWhiteSpace($ProjectId)) {
    $deleteUris += "https://dev.azure.com/$Organization/$ProjectEncoded/_apis/serviceendpoint/endpoints/$($ServiceConnectionId)?projectIds=$ProjectId&api-version=7.1-preview.4"
  }
  $deleteUris += "https://dev.azure.com/$Organization/$ProjectEncoded/_apis/serviceendpoint/endpoints/$($ServiceConnectionId)?api-version=7.1-preview.4"

  $verificationUri = "https://dev.azure.com/$Organization/$ProjectEncoded/_apis/serviceendpoint/endpoints/$($ServiceConnectionId)?api-version=7.1-preview.4"
  $maxDeleteAttempts = 6
  $retryDelaySeconds = 5
  foreach ($deleteUri in @($deleteUris | Select-Object -Unique)) {
    for ($attempt = 1; $attempt -le $maxDeleteAttempts; $attempt++) {
      try {
        # Azure DevOps can keep an endpoint visible briefly while a deleted
        # pipeline releases it. Reissue DELETE so the cleanup converges after
        # that asynchronous transition instead of only polling stale state.
        Invoke-AdoRest -SubscriptionId $SubscriptionId -Method DELETE -Uri $deleteUri -AllowNotFound | Out-Null
        $verification = Invoke-AdoRest -SubscriptionId $SubscriptionId -Method GET -Uri $verificationUri -AllowNotFound
        if ($null -eq $verification) {
          return $true
        }
        Write-Verbose "Azure DevOps service connection '$ServiceConnectionId' is still present after delete attempt $attempt."
      }
      catch {
        Write-Verbose ("Service connection delete attempt {0} failed for URI '{1}'. Error: {2}" -f $attempt, $deleteUri, $_.Exception.Message)
      }

      if ($attempt -lt $maxDeleteAttempts) {
        Start-Sleep -Seconds $retryDelaySeconds
      }
    }
  }

  return $false
}

function Remove-TrackedBaseRoleAssignments {
  param(
    [Parameter(Mandatory = $false)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false)]
    [AllowEmptyCollection()]
    [string[]]$RoleAssignmentIds = @()
  )

  if (@($RoleAssignmentIds).Count -eq 0) {
    return
  }

  $SubscriptionId = Resolve-TargetSubscriptionId -SubscriptionId $SubscriptionId
  Write-Host 'Removing base Azure role assignments created for Azure DevOps workload identity...'
  foreach ($roleAssignmentId in @($RoleAssignmentIds)) {
    if ([string]::IsNullOrWhiteSpace($roleAssignmentId)) {
      continue
    }

    & az role assignment delete --ids $roleAssignmentId --subscription $SubscriptionId | Out-Null
    if ($LASTEXITCODE -ne 0) {
      Write-Warning "Failed to remove base role assignment id '$roleAssignmentId'."
    }
  }
}

function Invoke-MaesterAzureDevOpsPreDownCleanup {
  [CmdletBinding()]
  param([Parameter(Mandatory)][hashtable]$EnvironmentValues)

  $envValues = $EnvironmentValues

  $resourceGroupName = Get-AzdEnvironmentValue -Values $envValues -Name 'AZURE_RESOURCE_GROUP'
  $subscriptionId = Get-AzdEnvironmentValue -Values $envValues -Name 'AZURE_SUBSCRIPTION_ID'
  $adoOrganization = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_ORGANIZATION'
  $adoProject = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_PROJECT'
  $adoRepositoryName = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_REPOSITORY'
  $adoRepositoryId = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_REPOSITORY_ID'
  # Older environments and repositories reused from an existing project do not
  # prove ownership. Only delete a repository when setup recorded that this
  # environment created it.
  $adoRepositoryCreated = (Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_REPOSITORY_CREATED') -eq 'true'
  $adoPipelineName = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_PIPELINE_NAME'
  $adoPipelineId = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_PIPELINE_ID'
  $adoServiceConnectionName = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_SERVICE_CONNECTION_NAME'
  $adoServiceConnectionId = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_SERVICE_CONNECTION_ID'
  $workloadAppObjectId = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_WORKLOAD_APP_OBJECT_ID'
  $workloadServicePrincipalObjectId = Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_WORKLOAD_SERVICE_PRINCIPAL_OBJECT_ID'
  $easyAuthAppObjectId = Get-AzdEnvironmentValue -Values $envValues -Name 'EASY_AUTH_ENTRA_APP_OBJECT_ID'

  $baseRoleAssignmentIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_BASE_ROLE_ASSIGNMENT_IDS'))
  $teamsRoleAssignmentIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'TEAMS_READER_ROLE_ASSIGNMENT_IDS'))
  $azureRoleAssignmentIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'AZURE_ROLE_ASSIGNMENT_IDS'))
  $exoAppRoleAssignmentIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'EXO_APPROLE_ASSIGNMENT_IDS'))

  $appRoleReceipts = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'AZDO_CREATED_APP_ROLE_ASSIGNMENTS'))
  $easyAuthGrantIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'EASY_AUTH_CREATED_OAUTH2_GRANT_IDS') | Where-Object { $_ -match '^[A-Za-z0-9_-]+$' })
  $exoRbacIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'EXO_CREATED_RBAC_ASSIGNMENT_IDS') | Where-Object { [guid]::TryParse($_, [ref][guid]::Empty) -and [guid]$_ -ne [guid]::Empty })
  $exoMappingIds = @(ConvertFrom-JsonArrayOrEmpty -Json (Get-AzdEnvironmentValue -Values $envValues -Name 'EXO_CREATED_SP_MAPPING_IDS') | Where-Object { [guid]::TryParse($_, [ref][guid]::Empty) -and [guid]$_ -ne [guid]::Empty })

  if (-not [string]::IsNullOrWhiteSpace($subscriptionId)) {
    & az account get-access-token --subscription $subscriptionId --resource https://management.azure.com/ --output none 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Subscription '$subscriptionId' is not available in the current Azure CLI login." }
  }

  if (-not [string]::IsNullOrWhiteSpace($resourceGroupName) -and -not [string]::IsNullOrWhiteSpace($subscriptionId)) {
    Remove-ResourceGroupLocks -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName
  }

  Remove-TrackedDirectoryRoleAssignments -SubscriptionId $subscriptionId -AssignmentIds $teamsRoleAssignmentIds
  Remove-TrackedAzureRoleAssignments -SubscriptionId $subscriptionId -RoleAssignmentIds $azureRoleAssignmentIds
  Remove-TrackedBaseRoleAssignments -SubscriptionId $subscriptionId -RoleAssignmentIds $baseRoleAssignmentIds
  Remove-TrackedAppRoleAssignments -SubscriptionId $subscriptionId -PrincipalObjectId $workloadServicePrincipalObjectId -AssignmentIds $exoAppRoleAssignmentIds

  $appRoleAssignments = foreach ($receipt in $appRoleReceipts) {
    $principalId, $assignmentId = $receipt -split '/', 2
    $principalGuid = [guid]::Empty
    if ([guid]::TryParse($principalId, [ref]$principalGuid) -and $principalGuid -ne [guid]::Empty -and $assignmentId -match '^[A-Za-z0-9_-]+$') {
      [pscustomobject]@{ Principal = $principalGuid; Id = $assignmentId }
    }
  }
  foreach ($group in ($appRoleAssignments | Group-Object -Property Principal)) {
    Remove-TrackedAppRoleAssignments -SubscriptionId $subscriptionId -PrincipalObjectId $group.Name -AssignmentIds $group.Group.Id
  }
  Remove-ExchangeRbacAssignments -SubscriptionId $subscriptionId -AssignmentIds $exoRbacIds -MappingIds $exoMappingIds

  $adoProjectEncoded = $null
  $adoProjectId = $null
  $retryAdoServiceConnectionId = $null
  $retryAdoServiceConnectionName = $null

  if ($adoOrganization -and $adoProject) {
    $adoProjectEncoded = [System.Uri]::EscapeDataString($adoProject)

    if ($adoPipelineId) {
      try {
        Write-Host "Removing Azure DevOps pipeline '$adoPipelineName' ($adoPipelineId)..."
        Invoke-AdoRest -SubscriptionId $subscriptionId -Method DELETE -Uri "https://dev.azure.com/$adoOrganization/$adoProjectEncoded/_apis/build/definitions/$($adoPipelineId)?api-version=7.1" -AllowNotFound | Out-Null
      }
      catch {
        Write-Warning "Pipeline cleanup failed for '$adoPipelineId'. $($_.Exception.Message)"
      }
    }

    if ($adoServiceConnectionId) {
      if ([guid]::TryParse($adoProject, [ref][guid]::Empty)) {
        $adoProjectId = $adoProject
      }
      else {
        try {
          $projectResponse = Invoke-AdoRest -SubscriptionId $subscriptionId -Method GET -Uri "https://dev.azure.com/$adoOrganization/_apis/projects/$($adoProjectEncoded)?api-version=7.1-preview.4"
          if ($projectResponse -and $projectResponse.id) {
            $adoProjectId = [string]$projectResponse.id
          }
        }
        catch {
          Write-Warning "Failed to resolve Azure DevOps project id for '$adoProject'. $($_.Exception.Message)"
        }
      }

      Write-Host "Removing Azure DevOps service connection '$adoServiceConnectionName' ($adoServiceConnectionId)..."
      $removed = Remove-AdoServiceConnectionById -SubscriptionId $subscriptionId -Organization $adoOrganization -ProjectEncoded $adoProjectEncoded -ServiceConnectionId $adoServiceConnectionId -ProjectId $adoProjectId
      if (-not $removed) {
        Write-Warning "Failed to remove Azure DevOps service connection id '$adoServiceConnectionId'."
        $retryAdoServiceConnectionId = $adoServiceConnectionId
        $retryAdoServiceConnectionName = $adoServiceConnectionName
      }
    }

    if ($adoRepositoryCreated -and $adoRepositoryId) {
      try {
        Write-Host "Removing Azure DevOps repository '$adoRepositoryName' ($adoRepositoryId)..."
        Invoke-AdoRest -SubscriptionId $subscriptionId -Method DELETE -Uri "https://dev.azure.com/$adoOrganization/$adoProjectEncoded/_apis/git/repositories/$($adoRepositoryId)?api-version=7.1-preview.1" -AllowNotFound | Out-Null
      }
      catch {
        Write-Warning "Repository cleanup failed for '$adoRepositoryId'. $($_.Exception.Message)"
      }
    }
    elseif ($adoRepositoryName) {
      Write-Host "Preserving Azure DevOps repository '$adoRepositoryName' because it was not created by this environment."
    }
  }

  foreach ($grantId in $easyAuthGrantIds) {
    try {
      $graphToken = az account get-access-token --subscription $subscriptionId --resource https://graph.microsoft.com/ --query accessToken -o tsv 2>$null
      Invoke-RestMethod -Method DELETE -Uri "https://graph.microsoft.com/v1.0/oauth2PermissionGrants/$grantId" -Headers @{ Authorization = "Bearer $graphToken" } | Out-Null
    }
    catch {
      Write-Warning "Failed to remove Easy Auth consent grant '$grantId'."
    }
  }
  foreach ($appObjectId in @($workloadAppObjectId, $easyAuthAppObjectId) | Where-Object { $_ } | Select-Object -Unique) {
    Write-Host "Removing Entra application object '$appObjectId'..."
    try {
      $graphToken = az account get-access-token --subscription $subscriptionId --resource https://graph.microsoft.com/ --query accessToken -o tsv 2>$null
      Invoke-RestMethod -Method DELETE -Uri "https://graph.microsoft.com/v1.0/applications/$appObjectId" -Headers @{ Authorization = "Bearer $graphToken" } | Out-Null
    }
    catch {
      Write-Warning "Failed to remove Entra application object '$appObjectId'."
    }
  }

  if (-not [string]::IsNullOrWhiteSpace($retryAdoServiceConnectionId) -and
      -not [string]::IsNullOrWhiteSpace($adoOrganization) -and
      -not [string]::IsNullOrWhiteSpace($adoProjectEncoded)) {
    Write-Host "Retrying Azure DevOps service connection '$retryAdoServiceConnectionName' ($retryAdoServiceConnectionId) after workload identity cleanup..."
    Start-Sleep -Seconds 10
    $removed = Remove-AdoServiceConnectionById -SubscriptionId $subscriptionId -Organization $adoOrganization -ProjectEncoded $adoProjectEncoded -ServiceConnectionId $retryAdoServiceConnectionId -ProjectId $adoProjectId
    if (-not $removed) {
      Write-Warning "Retry failed for Azure DevOps service connection '$retryAdoServiceConnectionName' ($retryAdoServiceConnectionId)."
    }
  }

  Write-Host 'Azure DevOps predown cleanup completed.'
}

Export-ModuleMember -Function Invoke-MaesterStandardPreDownCleanup, Invoke-MaesterAzureDevOpsPreDownCleanup
