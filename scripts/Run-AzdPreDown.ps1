[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'AdoOwnershipGuard.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreDownCleanup.psm1') -Force

$cleanupValues = Protect-UnownedAdoResourcesBeforePreDown
Invoke-MaesterAzureDevOpsPreDownCleanup -EnvironmentValues $cleanupValues
