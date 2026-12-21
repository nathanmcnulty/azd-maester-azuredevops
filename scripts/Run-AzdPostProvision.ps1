#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [Parameter(Mandatory = $false)]
  [string]$EnvironmentName,

  [Parameter(Mandatory = $false)]
  [string]$ResourceGroupName,

  [Parameter(Mandatory = $false)]
  [string]$SecurityGroupObjectId,

  [Parameter(Mandatory = $false)]
  [string]$SecurityGroupDisplayName,

  [Parameter(Mandatory = $false)]
  [ValidateSet('Minimal', 'Extended')]
  [string]$PermissionProfile = 'Extended'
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

$projectRoot = Split-Path $PSScriptRoot -Parent
if (-not $EnvironmentName) { $EnvironmentName = $env:AZURE_ENV_NAME }
if ($EnvironmentName -and $EnvironmentName -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$') {
  throw 'An explicit safe azd environment name is required for postprovision.'
}
if ($env:AZURE_ENV_NAME -and -not [string]::Equals($env:AZURE_ENV_NAME, $EnvironmentName, [StringComparison]::Ordinal)) {
  throw 'The process AZURE_ENV_NAME differs from the selected azd environment.'
}
$environmentArgs = @('env', 'get-values', '--output', 'json')
if ($EnvironmentName) { $environmentArgs += @('-e', $EnvironmentName) }
Push-Location -LiteralPath $projectRoot
try {
  $rawValues = & azd @environmentArgs
  if ($LASTEXITCODE -ne 0) { throw 'Could not read the selected azd environment for postprovision.' }
  $envLines = ($rawValues -join "`n") | ConvertFrom-Json -AsHashtable
} finally {
  Pop-Location
}
if ($envLines -isnot [System.Collections.IDictionary] -or $envLines['AZURE_ENV_NAME'] -isnot [string] -or
    $envLines['AZURE_ENV_NAME'] -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$' -or
    ($EnvironmentName -and -not [string]::Equals($EnvironmentName, $envLines['AZURE_ENV_NAME'], [StringComparison]::Ordinal))) {
  throw 'Postprovision could not verify the selected azd environment identity.'
}
$EnvironmentName = $envLines['AZURE_ENV_NAME']

if (-not $SubscriptionId) { $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID }
if (-not $TenantId) { $TenantId = $env:AZURE_TENANT_ID }
if (-not $ResourceGroupName) { $ResourceGroupName = $env:AZURE_RESOURCE_GROUP }
foreach ($field in @(
  @{ Name = 'AZURE_SUBSCRIPTION_ID'; Selected = $SubscriptionId }
  @{ Name = 'AZURE_TENANT_ID'; Selected = $TenantId }
  @{ Name = 'AZURE_RESOURCE_GROUP'; Selected = $ResourceGroupName }
)) {
  $value = $envLines[$field.Name]
  if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value) -or
      ($field.Selected -and -not [string]::Equals($field.Selected, $value, [StringComparison]::OrdinalIgnoreCase))) {
    throw "Postprovision could not verify the selected azd target field $($field.Name)."
  }
}
$SubscriptionId = $envLines['AZURE_SUBSCRIPTION_ID']
$TenantId = $envLines['AZURE_TENANT_ID']
$ResourceGroupName = $envLines['AZURE_RESOURCE_GROUP']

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
if (-not $PSBoundParameters.ContainsKey('PermissionProfile') -and $env:PERMISSION_PROFILE) {
  $PermissionProfile = $env:PERMISSION_PROFILE
}

Write-Host 'Running postprovision setup...'

$setupParams = @{
  SubscriptionId    = $SubscriptionId
  EnvironmentName   = $EnvironmentName
  ResourceGroupName = $ResourceGroupName
  PermissionProfile = $PermissionProfile
}
if ($TenantId) {
  $setupParams['TenantId'] = $TenantId
}
if ($SecurityGroupObjectId) {
  $setupParams['SecurityGroupObjectId'] = $SecurityGroupObjectId
}
if ($SecurityGroupDisplayName) {
  $setupParams['SecurityGroupDisplayName'] = $SecurityGroupDisplayName
}

& "$PSScriptRoot\Setup-PostDeploy.ps1" @setupParams

Write-Host 'azd postprovision completed successfully.'
