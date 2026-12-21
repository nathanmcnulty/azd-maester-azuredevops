#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [string]$EnvironmentName = $env:AZURE_ENV_NAME,

  [switch]$Configure
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreProvision.psm1') -Force

function Get-AzdEnvironmentValues {
  param([string]$ProjectRoot, [string]$EnvironmentName, [string]$SubscriptionId, [string]$TenantId, [switch]$UseCurrent)

  $arguments = @('env', 'get-values', '--output', 'json')
  if (-not $UseCurrent) { $arguments += @('-e', $EnvironmentName) }
  Push-Location -LiteralPath $ProjectRoot
  try {
    $json = (& azd @arguments 2>$null)
    $exitCode = $LASTEXITCODE
  } finally {
    Pop-Location
  }
  if ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace(($json -join ''))) {
    throw 'Could not read azd environment values for Azure DevOps preflight.'
  }

  $values = ($json -join "`n") | ConvertFrom-Json -AsHashtable
  if ($values -isnot [System.Collections.IDictionary] -or $values['AZURE_ENV_NAME'] -isnot [string] -or
      -not [string]::Equals($values['AZURE_ENV_NAME'], $EnvironmentName, [StringComparison]::Ordinal)) {
    throw 'The Azure DevOps preflight response does not identify the selected azd environment.'
  }
  if ($values['AZURE_SUBSCRIPTION_ID'] -isnot [string] -or
      -not [string]::Equals($values['AZURE_SUBSCRIPTION_ID'], $SubscriptionId, [StringComparison]::OrdinalIgnoreCase) -or
      ($TenantId -and ($values['AZURE_TENANT_ID'] -isnot [string] -or
       -not [string]::Equals($values['AZURE_TENANT_ID'], $TenantId, [StringComparison]::OrdinalIgnoreCase)))) {
    throw 'The Azure DevOps preflight response does not match the selected Azure subscription and tenant.'
  }
  return $values
}

function Get-AzureDevOpsAccessToken {
  param(
    [Parameter(Mandatory = $true)]
    [string]$SubscriptionId
  )

  $token = & az account get-access-token `
    --subscription $SubscriptionId `
    --resource '499b84ac-1321-427f-aa17-267ca6975798' `
    --query accessToken `
    -o tsv 2>$null

  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
    throw 'Could not acquire an Azure DevOps token for preflight. Ensure azd/az authentication is active for the selected subscription.'
  }

  return ([string]$token).Trim()
}

function Invoke-AzureDevOpsPreflight {
  param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectRoot,

    [Parameter(Mandatory = $true)]
    [string]$EnvironmentName,

    [Parameter(Mandatory = $true)]
    [string]$SubscriptionId,

    [string]$TenantId
  )

  $envValues = Get-AzdEnvironmentValues -ProjectRoot $ProjectRoot -EnvironmentName $EnvironmentName -SubscriptionId $SubscriptionId -TenantId $TenantId
  $organization = [string]$envValues['AZDO_ORGANIZATION']
  $projectName = [string]$envValues['AZDO_PROJECT']
  $repositoryName = [string]$envValues['AZDO_REPOSITORY']

  if ([string]::IsNullOrWhiteSpace($organization) -or [string]::IsNullOrWhiteSpace($projectName)) {
    throw 'AZDO_ORGANIZATION and AZDO_PROJECT are required for Azure DevOps preflight.'
  }

  $token = Get-AzureDevOpsAccessToken -SubscriptionId $SubscriptionId
  $headers = @{ Authorization = "Bearer $token" }
  $projectEncoded = [System.Uri]::EscapeDataString($projectName)
  $projectUri = "https://dev.azure.com/$organization/_apis/projects/$($projectEncoded)?api-version=7.1"
  $projectStatus = 0
  $project = Invoke-RestMethod -Method GET -Uri $projectUri -Headers $headers -SkipHttpErrorCheck -StatusCodeVariable projectStatus
  if ($projectStatus -ge 400 -or -not $project.id) {
    throw "Azure DevOps project '$projectName' was not accessible in organization '$organization'. HTTP $projectStatus"
  }

  $repositoriesUri = "https://dev.azure.com/$organization/$($projectEncoded)/_apis/git/repositories?api-version=7.1-preview.1"
  $repositoriesStatus = 0
  $repositories = Invoke-RestMethod -Method GET -Uri $repositoriesUri -Headers $headers -SkipHttpErrorCheck -StatusCodeVariable repositoriesStatus
  if ($repositoriesStatus -ge 400) {
    throw "Azure DevOps repositories could not be read for project '$projectName'. HTTP $repositoriesStatus"
  }

  $existingRepository = @($repositories.value | Where-Object { $_.name -ieq $repositoryName }) | Select-Object -First 1
  if ($existingRepository) {
    Write-Host "Azure DevOps preflight passed: project '$projectName' and repository '$repositoryName' are accessible."
    return
  }

  $createRepositoryValue = [string]$envValues['AZDO_CREATE_REPO_IF_MISSING']
  if ($createRepositoryValue -and $createRepositoryValue.Trim().ToLowerInvariant() -eq 'false') {
    throw "Azure DevOps repository '$repositoryName' was not found and AZDO_CREATE_REPO_IF_MISSING=false."
  }

  $gitNamespaceId = '2e9eb7ed-3c0a-47d4-87c1-0ffdd275fd87'
  $createRepositoryBit = 256
  $securityToken = "repoV2/$($project.id)"
  $permissionUri = "https://dev.azure.com/$organization/_apis/permissions/$gitNamespaceId/$($createRepositoryBit)?tokens=$([System.Uri]::EscapeDataString($securityToken))&alwaysAllowAdministrators=false&api-version=7.1"
  $permissionStatus = 0
  $permissionResponse = Invoke-RestMethod -Method GET -Uri $permissionUri -Headers $headers -SkipHttpErrorCheck -StatusCodeVariable permissionStatus
  if ($permissionStatus -ge 400) {
    throw "Azure DevOps Git CreateRepository permission could not be checked for project '$projectName'. HTTP $permissionStatus"
  }

  $canCreateRepository = [bool](@($permissionResponse.value)[0])
  if (-not $canCreateRepository) {
    throw "Azure DevOps preflight failed: the current identity cannot create Git repositories in project '$projectName'. Grant active Code access (Basic or a Visual Studio subscription) and the project-level 'Create repository' permission before running azd up."
  }

  Write-Host "Azure DevOps preflight passed: repository '$repositoryName' can be created in project '$projectName'."
}

if ($EnvironmentName -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$') {
  throw 'An explicit safe azd environment name is required before Azure DevOps preprovision.'
}
if ($env:AZURE_ENV_NAME -and -not [string]::Equals($env:AZURE_ENV_NAME, $EnvironmentName, [StringComparison]::Ordinal)) {
  throw 'The process AZURE_ENV_NAME differs from the selected azd environment.'
}

$projectRoot = Split-Path $PSScriptRoot -Parent
$prerequisites = @{
  SolutionName = 'azure-devops'
  SubscriptionId = $SubscriptionId
  TenantId = $TenantId
  Location = $env:AZURE_LOCATION
  RequireGit = $true
  RequireAdopsModule = $true
}
$preProvision = Get-Command Invoke-MaesterPreProvision -Module Maester-PreProvision -ErrorAction Stop
if ($preProvision.Parameters.ContainsKey('BeforeOwnership')) {
  Invoke-MaesterPreProvision @prerequisites -ProjectRoot $projectRoot -EnvironmentName $EnvironmentName -Configure:$Configure -BeforeOwnership {
    param($Target)
    Invoke-AzureDevOpsPreflight -ProjectRoot $Target.ProjectRoot -EnvironmentName $Target.EnvironmentName -SubscriptionId $Target.SubscriptionId -TenantId $Target.TenantId
  }
  return
}
if ($Configure) { throw 'Named preup configuration requires the ownership-aware Maester hook component.' }

# The 3.1.1 wizard writes the current azd environment, then ownership runs
# separately. Verify the wizard's destination before allowing it to write.
$effectiveSubscriptionId = if ($SubscriptionId) { $SubscriptionId } else { $env:AZURE_SUBSCRIPTION_ID }
$null = Get-AzdEnvironmentValues -ProjectRoot $projectRoot -EnvironmentName $EnvironmentName -SubscriptionId $effectiveSubscriptionId -TenantId $TenantId -UseCurrent
$previousEnvironmentName = [Environment]::GetEnvironmentVariable('AZURE_ENV_NAME')
Push-Location -LiteralPath $projectRoot
try {
  $env:AZURE_ENV_NAME = $EnvironmentName
  Invoke-MaesterPreProvision @prerequisites
} finally {
  [Environment]::SetEnvironmentVariable('AZURE_ENV_NAME', $previousEnvironmentName)
  Pop-Location
}
Invoke-AzureDevOpsPreflight -ProjectRoot $projectRoot -EnvironmentName $EnvironmentName -SubscriptionId $effectiveSubscriptionId -TenantId $TenantId

# Capture infrastructure separately from optional Graph/setup. Only this hook's
# exact HTTP 201 response can establish fresh dedicated resource-group ownership.
Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-InfrastructureOwnership.psm1') -Force
Initialize-MaesterInfrastructureOwnership -ProjectRoot $projectRoot `
  -EnvironmentName $EnvironmentName -SolutionName 'azure-devops' `
  -TenantId $TenantId -SubscriptionId $SubscriptionId | Out-Null
