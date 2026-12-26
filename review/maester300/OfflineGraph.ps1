# Local service responses adapted from the ADO Pester witness fixture.
$module = Get-Module Maester
& $module {
  param($Mode)
  $script:ReviewMode = $Mode
  function script:Test-MtConnection {
    [CmdletBinding()]
    param([string[]]$Service)
    $Service -contains 'Graph'
  }

  function script:Get-MgContext {
    [pscustomobject]@{
      TenantId = '11111111-1111-4111-8111-111111111111'
      ClientId = '22222222-2222-4222-8222-222222222222'
      AuthType = 'AppOnly'
      Account = ''
      Environment = 'Global'
      Scopes = @('Policy.Read.All')
    }
  }

  function script:Invoke-MgGraphRequest {
    [CmdletBinding()]
    param([string]$Uri, [string]$OutputType)
    if ($Uri -cne '/v1.0/organization/11111111-1111-4111-8111-111111111111/branding/localizations/default/bannerLogo' -or
        $OutputType -cne 'HttpResponseMessage') {
      $global:OfflineTransportAttempts++
      throw 'Unexpected fixture Graph SDK read.'
    }
    [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::NotFound)
  }

  function script:Invoke-MtGraphRequest {
    [CmdletBinding()]
    param([string]$RelativeUri, [string]$ApiVersion, [string]$OutputType)
    switch -CaseSensitive ($RelativeUri) {
      'organization' { @{ id = '11111111-1111-4111-8111-111111111111'; displayName = 'Offline fixture' } }
      'subscribedSkus' { return }
      'policies/authorizationpolicy' {
        if ($script:ReviewMode -ceq 'Conditional') { return @{ permissionGrantPolicyIdsAssignedToDefaultUserRole = $null } }
        return @{ permissionGrantPolicyIdsAssignedToDefaultUserRole = @('ManagePermissionGrantsForSelf.microsoft-user-default-low') }
      }
      'policies/authorizationPolicy' { return @{ permissionGrantPolicyIdsAssignedToDefaultUserRole = @('ManagePermissionGrantsForSelf.microsoft-user-default-low') } }
      'policies/deviceRegistrationPolicy' {
        @{ azureADJoin = @{ allowedToJoin = @{ '@odata.type' = '#microsoft.graph.noDeviceRegistrationMembership' } } }
      }
      'directory/recommendations?$expand=impactedResources' {
        @{ value = @(foreach ($id in 'one','two') {
          @{ id = "fixture_$id"; displayName = "Fixture $id"; priority = 'medium'; status = 'completedBySystem'
             recommendationType = $id; actionSteps = @(); insights = 'fixture' }
        }) }
      }
      'security/identities/healthIssues' { @{ value = @() } }
      'policies/authorizationPolicy?$select=defaultUserRolePermissions' {
        @{ defaultUserRolePermissions = @{ allowedToCreateTenants = $false; allowedToCreateSecurityGroups = $false } }
      }
      default { $global:OfflineTransportAttempts++; throw "Unexpected fixture Graph read: $RelativeUri" }
    }
  }
} $Case
