#Requires -Version 7.6
[CmdletBinding(DefaultParameterSetName='Revert')]
param(
  [Parameter(Mandatory)][string]$ProjectRoot,
  [Parameter(Mandatory)][string]$EnvironmentName,
  [Parameter(Mandatory)][guid]$TenantId,
  [Parameter(Mandatory)][guid]$SubscriptionId,
  [Parameter(Mandatory)][guid]$OperationId,
  [Parameter(ParameterSetName='Observe',Mandatory)][switch]$ReconcilePublication,
  [Parameter(ParameterSetName='Revert')][string]$ExpectedTip,
  [Parameter(ParameterSetName='Revert')][string]$ApprovedPlanHash,
  [Parameter(ParameterSetName='Revert')][switch]$Apply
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
  $observe = $PSCmdlet.ParameterSetName -eq 'Observe'
  if ($observe -and (!$ReconcilePublication -or $receipt.Count -ne 1 -or $receipt[0].state -cne 'pending')) {
    throw 'Select an exact pending publication for read-only observation.'
  }
  if ($receipt.Count -ne 1 -or $receipt[0].kind -cne 'AdoRepositoryPublication' -or (!$observe -and $receipt[0].coveredByOperationId)) {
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
      throw [IO.InvalidDataException]::new('The provider returned a different organization, project or repository.')
    }
    $providerUrl = [string]$repository.remoteUrl
    $urlPattern = '\Ahttps://(?:(?<username>[A-Za-z0-9][A-Za-z0-9-]{0,63})@)?dev\.azure\.com/(?<organization>[A-Za-z0-9][A-Za-z0-9-]{0,63})/(?<project>[^/?#@\\]+?)/_git/(?<repository>[^/?#@\\]+)\z'
    if ($providerUrl -cnotmatch $urlPattern -or ($Matches['username'] -and $Matches['username'] -ine $organizationName) -or
        $Matches['organization'] -ine $organizationName) {
      throw [IO.InvalidDataException]::new('The exact repository did not return an approved HTTPS Git URL.')
    }
    $projectSegment = [uri]::UnescapeDataString($Matches['project'])
    $repositorySegment = [uri]::UnescapeDataString($Matches['repository'])
    if ($projectSegment -match '[/\\\x00-\x1f\x7f]|\A\.{1,2}\z' -or $repositorySegment -match '[/\\\x00-\x1f\x7f]|\A\.{1,2}\z' -or
        $projectSegment -notin @($projectId.ToString(), $repository.project.name) -or
        $repositorySegment -notin @($repositoryId.ToString(), $repository.name)) {
      throw [IO.InvalidDataException]::new('The exact repository did not return an approved HTTPS Git URL.')
    }
    # Azure Repos issues username-only URLs using the organization name.
    # Use the immutable identifiers in the transport URL even when the
    # provider advertises mutable friendly names in its clone URL.
    "https://dev.azure.com/$organizationName/$projectId/_git/$repositoryId"
  }
  # Observation performs the full provider check immediately before Git and again
  # before certifying the evidence. Keep transport failures inside its report.
  $remote = if ($observe) { "$organization/$projectId/_git/$repositoryId" } else { & $readTarget }
  $guard = {
    $null = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
    if ((& $readTarget) -cne $remote) { throw 'The repository Git URL changed after planning.' }
  }
  if ($observe) {
    return Get-MaesterAdoPublicationObservation -Session $session -OperationId $OperationId -Remote $remote -BearerToken $token -AssertProviderTarget $guard
  }
  Invoke-MaesterAdoPublicationReversion -Session $session -OperationId $OperationId -Remote $remote -BearerToken $token `
    -AssertProviderTarget $guard -ExpectedTip $ExpectedTip -ApprovedPlanHash $ApprovedPlanHash -Apply:$Apply
}
finally { $session.Dispose() }
