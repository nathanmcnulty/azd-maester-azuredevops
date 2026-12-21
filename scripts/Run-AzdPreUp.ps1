#Requires -Version 7.6
[CmdletBinding()]
param([string]$EnvironmentName = $env:AZURE_ENV_NAME)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

& (Join-Path $PSScriptRoot 'Run-AzdPreProvision.ps1') -EnvironmentName $EnvironmentName -Configure
