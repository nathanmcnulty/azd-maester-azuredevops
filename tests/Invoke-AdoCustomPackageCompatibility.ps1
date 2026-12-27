#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$work = [IO.Directory]::CreateTempSubdirectory('ado-custom-offline-').FullName
$global:AdoCustomTransportAttempts = 0
function Set-TransportTripwires {
  foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Connect-AzAccount','Connect-MgGraph','Invoke-MgGraphRequest','Send-MtMail','Send-MtTeamsMessage','Install-Module','az') {
    Set-Item "function:global:$command" -Value { $global:AdoCustomTransportAttempts++; throw 'OFFLINE_TRANSPORT_FORBIDDEN' }
  }
}
Set-TransportTripwires
try {
  Import-Module (Join-Path $repo 'scripts/Maester.CustomTests.psm1') -Force
  $source = Join-Path $work 'reviewed'
  $null = New-Item -ItemType Directory -Path $source
  @'
BeforeAll { . (Join-Path $PSScriptRoot 'Arithmetic.ps1') }
Describe 'Inert reviewed package' {
  It 'CUSTOM.FIXTURE.1: Arithmetic via a reviewed helper' { Get-FixtureNumber | Should -Be 42 }
}
'@ | Set-Content (Join-Path $source 'Arithmetic.Tests.ps1')
  'function Get-FixtureNumber { 6 * 7 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $tenant = [guid]'11111111-1111-4111-8111-111111111111'
  $subscription = [guid]'22222222-2222-4222-8222-222222222222'
  $approved = New-MaesterCustomPackage $source (Join-Path $work 'approved') FIXTURE https://example.org/synthetic ('a' * 40) $tenant $subscription
  $moduleRoot = Join-Path $work 'Modules'
  $lock = Get-Content -LiteralPath (Join-Path $repo 'runtime-packages.lock.json') -Raw | ConvertFrom-Json
  $lock.packages = @($lock.packages | Where-Object name -in @('Pester', 'Microsoft.Graph.Authentication', 'Maester'))
  if ($lock.packages.Count -ne 3) { throw 'The offline test needs all three runtime lock entries.' }
  $fixtureLock = Join-Path $work 'offline-module-subset.json'
  $lock | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $fixtureLock
  & (Join-Path $repo 'scripts/Install-LockedModules.ps1') -LockPath $fixtureLock `
      -DestinationRoot $moduleRoot -PackageDirectory $ModulePackageDirectory
  foreach ($module in 'Pester/6.3.0/Pester.psd1', 'Microsoft.Graph.Authentication/2.42.0/Microsoft.Graph.Authentication.psd1', 'Maester/3.0.0/Maester.psd1') {
    Import-Module (Join-Path $moduleRoot $module) -Force
  }
  $runtimeMaester = (Get-Command Invoke-Maester -ErrorAction Stop).Module
  if ($runtimeMaester.ModuleBase -cne (Join-Path $moduleRoot 'Maester/3.0.0') -or $runtimeMaester.Version -ne [version]'3.0.0') {
    throw 'The compatibility assessment did not select the locked Maester module.'
  }
  Set-TransportTripwires
  $package = Read-MaesterCustomPackage $approved.Path $approved.ManifestSha256
  Assert-MaesterCustomTarget $package $tenant $tenant $subscription
  $catalogCount = @(& $runtimeMaester { Get-MtTestCatalog }).Count
  if ($catalogCount -lt 800) { throw 'The shipped Maester catalog is missing.' }
  & $runtimeMaester {
    # This offline fixture executes three real native controls alongside the
    # approved Pester test. Production has no such catalog override.
    $script:__MtTestCatalog = @(Get-MtTestCatalog | Where-Object Id -CIn 'MT.1068','MT.1069','MT.1072')
    function script:Get-MgContext {
      @{TenantId='11111111-1111-4111-8111-111111111111';AuthType='AppOnly';Account='';Environment='Global';ClientId='22222222-2222-4222-8222-222222222222'}
    }
    function script:Get-AzContext { $null }
    function script:Connect-MgGraph { throw 'Unexpected Graph connection' }
    function script:Invoke-MgGraphRequest {
      param($Uri,$Method,$OutputType,$Headers,$Body)
      if ($Method -and $Method -ne 'GET') { throw "Unexpected method: $Method" }
      switch -Wildcard ($Uri) {
        '*/policies/authorizationPolicy*' { return @{defaultUserRolePermissions=@{allowedToCreateTenants=$false;allowedToCreateSecurityGroups=$false}} }
        '*/identity/conditionalAccess/policies*' { return @{value=@()} }
        '*/organization*' { return @{value=@(@{id='11111111-1111-4111-8111-111111111111';displayName='Offline';verifiedDomains=@()})} }
        '*/subscribedSkus*' { return @{value=@()} }
        '*/tenantRelationships/findTenantInformationByTenantId*' { return @{displayName='Offline'} }
        default { throw "Unexpected Graph route: $Uri" }
      }
    }
  }
  # Avoid unmatched-exclusion diagnostics from the synthetic catalog slice.
  @{ CatalogVersion='3.0.0'; Tests=@(& $runtimeMaester { Get-MtTestCatalog }) } |
    ConvertTo-Json -Depth 12 | Set-Content (Join-Path $work 'offline-catalog.json')
  $options = @{ OutputDirectory = Join-Path $work 'reports'; HostedParameters = @{ CatalogPath = Join-Path $work 'offline-catalog.json' } }
  $null = New-Item -ItemType Directory -Path $options.OutputDirectory
  $privateBefore = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-ado-custom-*' | Sort-Object Name | ForEach-Object Name)
  $assessment = Invoke-MaesterAzureDevOpsCustomAssessment $package @options
  if ($assessment.Evidence.DiscoveredCount -ne 1 -or $assessment.Evidence.ExecutedCount -ne 1 -or
      $assessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Passed' -or
      -not (Test-Path -LiteralPath $assessment.ReportPath -PathType Leaf)) { throw 'Actual Maester did not execute and report the inert package.' }
  $counts = Get-Content -LiteralPath (Join-Path $options.OutputDirectory 'assessment.json') -Raw | ConvertFrom-Json
  $completed = @($counts.Tests | Where-Object Result -CEQ 'Passed')
  if ($completed.Count -ne 4 -or @($completed | Where-Object Format -CEQ 'Native').Count -ne 3) {
    throw "Unexpected fixture coverage: $($counts.Tests | Group-Object Result | Select-Object Name,Count | ConvertTo-Json -Compress)"
  }

  $originalReport = (Get-FileHash -LiteralPath $assessment.ReportPath).Hash
  $staleFailure = $null
  try { $null = Invoke-MaesterAzureDevOpsCustomAssessment $package @options }
  catch { $staleFailure = $_.Exception.Message }
  if ($staleFailure -cne 'assessment.outputDirectoryInvalid' -or (Get-FileHash -LiteralPath $assessment.ReportPath).Hash -cne $originalReport) {
    throw 'A prior output directory was accepted or the previous report was modified.'
  }

  'function Get-FixtureNumber { 41 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $finding = New-MaesterCustomPackage $source (Join-Path $work 'finding') FIXTURE https://example.org/synthetic ('c' * 40) $tenant $subscription
  $options.OutputDirectory = Join-Path $work 'finding-reports'
  $null = New-Item -ItemType Directory $options.OutputDirectory
  $policyAssessment = Invoke-MaesterAzureDevOpsCustomAssessment (Read-MaesterCustomPackage $finding.Path $finding.ManifestSha256) @options
  if ($policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Failed' -or $policyAssessment.FailedCount -ne 1 -or
      -not (Test-Path -LiteralPath $policyAssessment.ReportPath -PathType Leaf)) {
    throw 'A normal policy assertion failure did not survive as a reported finding.'
  }

  'function Get-FixtureNumber { throw [IO.IOException]::new("offline synthetic execution error") }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $bad = New-MaesterCustomPackage $source (Join-Path $work 'failure') FIXTURE https://example.org/synthetic ('b' * 40) $tenant $subscription
  $options.OutputDirectory = Join-Path $work 'failed-reports'
  $null = New-Item -ItemType Directory $options.OutputDirectory
  $failure = $null
  try { $null = Invoke-MaesterAzureDevOpsCustomAssessment (Read-MaesterCustomPackage $bad.Path $bad.ManifestSha256) @options }
  catch { $failure = $_.Exception.Message }
  if ($failure -cnotin @('custom.assessmentExecutionFailed','assessment.executionErrors','assessment.invocationErrors','assessment.pesterEngineFailure')) {
    throw "Unexpected failure classification: $failure"
  }
  'function Get-FixtureNumber { Write-Error "offline synthetic nonterminating error" -ErrorAction Continue; 42 }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $nonterminating = New-MaesterCustomPackage $source (Join-Path $work 'nonterminating') FIXTURE https://example.org/synthetic ('d' * 40) $tenant $subscription
  $options.OutputDirectory = Join-Path $work 'nonterminating-reports'
  $null = New-Item -ItemType Directory $options.OutputDirectory
  $nonterminatingFailure = $null
  try {
    $null = Invoke-MaesterAzureDevOpsCustomAssessment (Read-MaesterCustomPackage $nonterminating.Path $nonterminating.ManifestSha256) @options
  }
  catch { $nonterminatingFailure = $_.Exception.Message }
  if ($nonterminatingFailure -cnotin @('custom.assessmentExecutionFailed','assessment.invocationErrors','assessment.executionErrors','assessment.pesterEngineFailure')) {
    throw "Nonterminating test error escaped rejection: $nonterminatingFailure"
  }
  'function Get-FixtureNumber { 42 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  @'
BeforeDiscovery { throw [IO.IOException]::new("offline synthetic discovery error") }
Describe 'Broken discovery' {
  It 'CUSTOM.FIXTURE.2: This case cannot be discovered' { 1 | Should -Be 1 }
}
'@ | Set-Content (Join-Path $source 'Discovery.Tests.ps1')
  $discovery = New-MaesterCustomPackage $source (Join-Path $work 'discovery') FIXTURE https://example.org/synthetic ('e' * 40) $tenant $subscription
  $options.OutputDirectory = Join-Path $work 'discovery-reports'
  $null = New-Item -ItemType Directory $options.OutputDirectory
  $discoveryFailure = $null
  try { $null = Invoke-MaesterAzureDevOpsCustomAssessment (Read-MaesterCustomPackage $discovery.Path $discovery.ManifestSha256) @options }
  catch { $discoveryFailure = $_.Exception.Message }
  if ($discoveryFailure -cne 'assessment.pesterEngineFailure') {
    throw "Discovery failure escaped the raw NUnit gate: $discoveryFailure"
  }
  $privateAfter = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-ado-custom-*' | Sort-Object Name | ForEach-Object Name)
  if (($privateBefore -join ',') -cne ($privateAfter -join ',') -or $global:AdoCustomTransportAttempts -ne 0) {
    throw 'Offline transport or private staging cleanup failed.'
  }
  [ordered]@{
    Maester = $runtimeMaester.Version.ToString()
    ShippedCatalogRows = $catalogCount
    Passed = $counts.PassedCount
    Custom = $assessment.Evidence
    PolicyFinding = $policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1']
    ExecutionFailure = $failure
    NonterminatingFailure = $nonterminatingFailure
    MixedDiscoveryFailure = $discoveryFailure
    StaleOutput = $staleFailure
    TransportAttempts = $global:AdoCustomTransportAttempts
    CleanedPrivateStaging = $true
  } | ConvertTo-Json -Depth 7
}
finally {
  [IO.Directory]::Delete($work, $true)
}
