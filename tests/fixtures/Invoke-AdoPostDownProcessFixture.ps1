#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ProjectRoot,
  [Parameter(Mandatory)][ValidateSet('./scripts/Run-AzdPostDown.ps1 -InteractiveConsent')][string]$RegisteredCommand,
  [string]$ApprovedPlanHash,
  [switch]$PlanOnly
)

$ErrorActionPreference = 'Stop'
$PSStyle.OutputRendering = 'PlainText'
function global:az { throw 'Unexpected Azure CLI transport in offline postdown.' }
function global:azd { throw 'Unexpected azd transport in offline postdown.' }
function global:Invoke-WebRequest { throw 'Unexpected HTTP transport in offline postdown.' }
function global:Invoke-RestMethod { throw 'Unexpected REST transport in offline postdown.' }
function global:Connect-MgGraph { throw 'Unexpected Graph authentication in offline postdown.' }

$statePath = Join-Path $ProjectRoot 'offline-postdown-state.xml'
$global:AdoDownFixture = Import-Clixml -LiteralPath $statePath
foreach ($key in 'Deletes','Reads') {
  $global:AdoDownFixture[$key] = [Collections.Generic.List[string]]::new([string[]]$global:AdoDownFixture[$key])
}
$doubles = Import-Clixml -LiteralPath (Join-Path $ProjectRoot 'offline-postdown-doubles.xml')
$vendor = Join-Path $ProjectRoot 'scripts/vendor/Azd.MaesterHooks'
$infra = Import-Module (Join-Path $vendor 'Maester-InfrastructureOwnership.psm1') -PassThru
$cleanup = Import-Module (Join-Path $vendor 'Maester-PreDownCleanup.psm1') -PassThru
$subscription = { param($SubscriptionId, $TenantId) @{ id = $SubscriptionId; tenantId = $TenantId; state = 'Enabled' } }
& $infra {
  param($Doubles, $Subscription)
  Set-Item Function:script:Get-AzCliSubscriptionContext $Subscription
  Set-Item Function:script:Get-MaesterInfrastructureEnvironment { $global:AdoDownFixture.Environment }
  Set-Item Function:script:Invoke-MaesterInfrastructureArm ([scriptblock]::Create($Doubles['Invoke-MaesterInfrastructureArm']))
} $doubles $subscription
& $cleanup {
  param($Doubles, $Subscription)
  Set-Item Function:script:Get-AzCliSubscriptionContext $Subscription
  foreach ($name in 'Invoke-MaesterCleanupArmRequest','Initialize-MaesterCleanupGraph','Invoke-MaesterCleanupGraphRequest','Invoke-MaesterCleanupAdoRequest') {
    Set-Item "Function:script:$name" ([scriptblock]::Create($Doubles[$name]))
  }
} $doubles $subscription

$f = $global:AdoDownFixture
$options = @{
  EnvironmentName = $f.Binding.environmentName
  TenantId = $f.Binding.tenantId
  SubscriptionId = $f.Binding.subscriptionId
  ResourceGroupName = 'rg-down-test'
  AllowInteractiveGraphLogin = $true
  PlanOnly = $PlanOnly
  ApprovedPlanHash = $ApprovedPlanHash
}
Set-Location -LiteralPath $ProjectRoot
try {
  # Let the actual hook's terminating error escape to pwsh -File.
  $result = & ([scriptblock]::Create("$RegisteredCommand @options"))
  if ($PlanOnly) { "OFFLINE_PLAN_HASH=$($result.PlanHash)" }
  else { "OFFLINE_COMPLETED=$($result.Completed)" }
} finally {
  $f | Export-Clixml -Depth 20 -LiteralPath $statePath
}
