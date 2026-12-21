#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ProjectRoot,
  [Parameter(Mandatory)][string]$EnvironmentName,
  [Parameter(Mandatory)][guid]$TenantId,
  [Parameter(Mandatory)][guid]$SubscriptionId,
  [Parameter(Mandatory)][guid]$OperationId,
  [string]$ExpectedTip,
  [string]$ApprovedPlanHash,
  [switch]$Apply
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$hooks = Join-Path $PSScriptRoot '../vendor/Azd.MaesterHooks'
Import-Module (Join-Path $hooks 'Maester-PreDownCleanup.psm1')
Import-Module (Join-Path $hooks 'Maester-OwnershipJournal.psm1')
Import-Module (Join-Path $hooks 'Maester-SetupHelpers.psm1')
Import-Module (Join-Path $PSScriptRoot 'Maester-AdoPublicationReversion.psm1')

$binding = Resolve-MaesterCleanupBinding -ProjectRoot $ProjectRoot -EnvironmentName $EnvironmentName `
  -SolutionName 'azure-devops' -TenantId $TenantId -SubscriptionId $SubscriptionId
$session = Open-MaesterOwnershipJournal -ProjectRoot $ProjectRoot -Binding $binding -RequireExisting
try {
  $receipt = @((Get-MaesterOwnershipJournal -Session $session).records | Where-Object operationId -CEQ $OperationId.ToString('D'))
  if ($receipt.Count -ne 1 -or $receipt[0].kind -cne 'AdoRepositoryPublication' -or $receipt[0].coveredByOperationId) {
    throw 'Select an exact uncovered repository publication operation.'
  }
  $target = $receipt[0].expected
  $organization = $binding['adoOrganizationUrl']
  if ($organization -cnotmatch '\Ahttps://dev\.azure\.com/([A-Za-z0-9][A-Za-z0-9-]{0,63})/?\z') {
    throw 'An exact dev.azure.com organization binding is required.'
  }
  $organization = $organization.TrimEnd('/')
  $organizationName = $Matches[1]
  $token = Get-AzCliAccessToken -Resource '499b84ac-1321-427f-aa17-267ca6975798' `
    -SubscriptionId $SubscriptionId -TenantId $TenantId
  if (-not $token) { throw 'The selected Azure CLI session did not supply an Azure DevOps token.' }
  $headers = @{ Authorization = "Bearer $token" }
  $projectId = [guid]$target.projectId
  $repositoryId = [guid]$target.repositoryId
  $readTarget = {
    try {
      $connection = Invoke-RestMethod -Uri "$organization/_apis/connectionData?api-version=7.1-preview.1" `
        -Headers $headers -TimeoutSec 30 -MaximumRedirection 0
      $repository = Invoke-RestMethod -Uri "$organization/$projectId/_apis/git/repositories/${repositoryId}?api-version=7.1" `
        -Headers $headers -TimeoutSec 30 -MaximumRedirection 0
    }
    catch { throw 'Could not confirm the exact organization and repository with Azure DevOps.' }
    if ([guid]$connection.instanceId -ne [guid]$binding['organizationId'] -or [guid]$repository.id -ne $repositoryId -or
        [guid]$repository.project.id -ne $projectId -or $projectId -ne [guid]$binding['adoProjectId']) {
      throw 'The provider returned a different organization, project or repository.'
    }
    $uri = [uri]$repository.remoteUrl
    $segments = @($uri.Segments | Select-Object -Skip 1 | ForEach-Object { [uri]::UnescapeDataString($_.TrimEnd('/')) })
    if ($uri.Scheme -cne 'https' -or $uri.Host -cne 'dev.azure.com' -or $uri.Port -ne 443 -or
        $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $segments.Count -ne 4 -or
        $segments[0] -ine $organizationName -or $segments[1] -notin @($projectId.ToString(), $repository.project.name) -or
        $segments[2] -cne '_git' -or $segments[3] -notin @($repositoryId.ToString(), $repository.name)) {
      throw 'The exact repository did not return an approved HTTPS Git URL.'
    }
    $uri.AbsoluteUri
  }
  $remote = & $readTarget
  $guard = {
    $null = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
    if ((& $readTarget) -cne $remote) { throw 'The repository Git URL changed after planning.' }
  }
  Invoke-MaesterAdoPublicationReversion -Session $session -OperationId $OperationId -Remote $remote -BearerToken $token `
    -AssertProviderTarget $guard -ExpectedTip $ExpectedTip -ApprovedPlanHash $ApprovedPlanHash -Apply:$Apply
}
finally { $session.Dispose() }
