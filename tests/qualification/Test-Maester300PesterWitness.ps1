#Requires -Version 7.6
param(
  [Parameter(Mandatory)][string]$PackageDirectory,
  [Parameter(Mandatory)][string]$Workspace
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$runtime = Get-Content -LiteralPath (Join-Path $repo 'runtime-packages.maester300.lock.json') -Raw | ConvertFrom-Json
$modules = Join-Path $Workspace 'modules'
$null = New-Item -ItemType Directory -Path $modules
foreach ($binding in @{ Maester = '3.0.0'; Pester = '6.2.0'; 'Microsoft.Graph.Authentication' = '2.41.0' }.GetEnumerator()) {
  $name = $binding.Key
  $version = $binding.Value
  $pin = @($runtime.packages | Where-Object { $_.name -ceq $name -and $_.version -ceq $version })
  $package = Join-Path $PackageDirectory "$name.$version.nupkg"
  if ($pin.Count -ne 1 -or (Get-FileHash -LiteralPath $package -Algorithm SHA256).Hash -ine $pin[0].sha256) {
    throw "Package does not match the reviewed runtime lock for $name $version."
  }
  [IO.Compression.ZipFile]::ExtractToDirectory($package, (Join-Path $modules $name $version))
}
$env:PSModulePath = $modules + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
Import-Module "$modules/Pester/6.2.0/Pester.psd1"
Import-Module "$modules/Maester/3.0.0/Maester.psd1"
Import-Module (Join-Path $repo 'scripts/Maester.Assessment300.psm1')
$global:OfflineTransportAttempts = 0
foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph','Connect-AzAccount','Send-MtMail','Install-MtPack','Restore-MtPack') {
  Set-Item "function:global:$command" { $global:OfflineTransportAttempts++; throw 'Offline fixture forbids transport.' }
}
& (Get-Module Maester) {
  foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph','Send-MtMail','Install-MtPack','Restore-MtPack') {
    Set-Item "function:script:$command" { $global:OfflineTransportAttempts++; throw 'Offline fixture forbids module transport.' }
  }
}

function Invoke-WitnessCase {
  param([string]$Name, [string]$OutputDirectory, [string]$PreviousWitness)
  $null = New-Item -ItemType Directory -Path $OutputDirectory
  $custom = Join-Path "$OutputDirectory-fixtures" "Custom"
  $null = New-Item -ItemType Directory -Path $custom -Force
  $witness = Join-Path $OutputDirectory 'pester-engine.xml'
  if ($Name -eq 'StalePriorXml') { Copy-Item -LiteralPath $PreviousWitness -Destination $witness }
  if ($Name -eq 'NoPester') {
    $null = New-MtTest -Id 'FIXTURE.1003' -Title 'Native only' -Path $custom -Force
    @'
function Test-NativeOnly {
  [MaesterTest(Id = 'FIXTURE.1003', Title = 'Native only', Service = 'None')]
  [CmdletBinding()]
  param()
  return $true
}
'@ | Set-Content -LiteralPath "$custom/Test.FIXTURE.1003.ps1"
  }
  else {
    @'
Describe 'Request-local Pester witness' {
  It 'FIXTURE.1001: Genuine policy finding' { $false | Should -BeTrue }
}
'@ | Set-Content -LiteralPath "$custom/Healthy.Tests.ps1"
    if ($Name -eq 'MixedDiscovery') {
      @'
throw [IO.IOException]::new('Offline discovery failed before this container could emit a row.')
Describe 'Discoverable suite' {
  It 'FIXTURE.1002: Missing discovery row' { $true | Should -BeTrue }
}
'@ | Set-Content -LiteralPath "$custom/Incomplete.Tests.ps1"
    }
  }

  $global:LASTEXITCODE = 0
  $parameters = @{
    Path = $custom; Config = @{ Metadata = @{ RunId = [guid]::NewGuid().ToString('D') } }
    SkipBuiltIn = $true; SkipPack = $true; NonInteractive = $true; NoLogo = $true
    SkipGraphConnect = $true; DisableTelemetry = $true; SkipVersionCheck = $true; OutputMode = 'Plain'
  }
  $verdict = 'accepted'
  try { $null = Invoke-Maester300WithEngineEvidence -Parameters $parameters -OutputDirectory $OutputDirectory }
  catch { $verdict = $_.Exception.Message }
  $pesterExit = $global:LASTEXITCODE
  $report = Join-Path $OutputDirectory 'assessment.json'
  $structured = if (Test-Path -LiteralPath $report) { Get-Content -LiteralPath $report -Raw | ConvertFrom-Json }
  if ($Name -ceq 'StalePriorXml') {
    if ($null -ne $structured -or $pesterExit -ne 0) { throw 'Stale control unexpectedly started Maester.' }
    return [pscustomobject]@{ name = $Name; verdict = $verdict; witnessExisting = $true; attempts = $global:OfflineTransportAttempts }
  }
  if ($null -eq $structured -or $structured.ErrorCount -ne 0 -or -not (Test-Path "$OutputDirectory/assessment.html")) {
    throw "Fixture $Name no longer demonstrates structured/HTML blindness ($verdict)."
  }

  [pscustomobject]@{
    name=$Name; verdict=$verdict; witnessExisting=(Test-Path -LiteralPath $witness)
    path=$witness; structuredTests=$structured.TotalCount; structuredFailed=$structured.FailedCount
    structuredErrors=$structured.ErrorCount; pesterExit=$pesterExit; attempts=$global:OfflineTransportAttempts
  }
}

$first = Invoke-WitnessCase -Name 'FirstPolicy' -OutputDirectory (Join-Path $Workspace '01')
$noEngine = Invoke-WitnessCase -Name 'NoPester' -OutputDirectory (Join-Path $Workspace '02')
$stale = Invoke-WitnessCase -Name 'StalePriorXml' -OutputDirectory (Join-Path $Workspace '03') -PreviousWitness $first.path
$discovery = Invoke-WitnessCase -Name 'MixedDiscovery' -OutputDirectory (Join-Path $Workspace '04')
$next = Invoke-WitnessCase -Name 'NextPolicy' -OutputDirectory (Join-Path $Workspace '05')
if ($first.verdict -cne 'accepted' -or $first.structuredFailed -ne 1 -or
    $noEngine.verdict -cne 'assessment.engineEvidenceInvalid' -or $noEngine.witnessExisting -or
    $stale.verdict -cne 'assessment.outputNotFresh' -or
    $discovery.verdict -cne 'assessment.pesterEngineFailure' -or $discovery.structuredFailed -ne 1 -or
    $next.verdict -cne 'accepted' -or $next.structuredFailed -ne 1 -or $first.path -ceq $next.path -or
    $global:OfflineTransportAttempts -ne 0) {
  throw 'Unexpected locked Maester/Pester witness result.'
}
@($first,$noEngine,$stale,$discovery,$next) | Select-Object name,verdict,witnessExisting,structuredTests,structuredFailed,structuredErrors,pesterExit,attempts | ConvertTo-Json -Depth 4

# Run the production engine helper and report gate together using genuine
# built-in controls and family expansion, one policy assertion, and local responses for Graph reads.
$module = Get-Module Maester
& $module {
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
      default { throw "Unexpected fixture Graph read: $RelativeUri" }
    }
  }
}

$fullOutput = (New-Item -ItemType Directory -Path (Join-Path $Workspace 'complete')).FullName
$runId = [guid]::NewGuid().ToString('D')
$profileRoot = Join-Path $Workspace '01-fixtures'
Set-Content -LiteralPath (Join-Path $profileRoot 'maester300-pester-ids.json') '["FIXTURE.1001"]'
$profile = Get-Maester300CustomProfile -ProjectRoot $profileRoot
$parameters = @{
  Path = $profile.TestsPath
  Config = @{ Metadata = @{ RunId = $runId } }
  SkipPack = $true
  SkipGraphConnect = $true
  NonInteractive = $true
  NoLogo = $true
  DisableTelemetry = $true
  SkipVersionCheck = $true
  OutputMode = 'Plain'
}
# Exercise the production defaults without naming IDs explicitly (which
# would opt Preview and LongRunning back in). Only the offline fixture
# restricts the catalog to these representative controls.
$catalog = Get-Maester300PinnedCatalog
$graphOnly = Get-Maester300ExcludedTestIdsForDisabledWorkloads -Catalog $catalog
$graphIds = @($catalog.Tests | Where-Object { 'Graph' -cin $_.Service -and $_.Id -cnotin $graphOnly }).Id
$dry = Invoke-Maester @parameters -ExcludeTestId $graphOnly -DryRun -PassThru -OutputFolder (Join-Path $Workspace 'graph-plan')
$graph = @($dry.Tests | Where-Object Id -CIn $graphIds)
$preview = @($graph | Where-Object ReasonCode -CEQ 'Preview')
$long = @($graph | Where-Object ReasonCode -CEQ 'LongRunning')
if ($graph.Count -ne 369 -or $preview.Count -ne 40 -or $long.Count -ne 16 -or
    @($graph | Where-Object { $_.Id -cin 'MT.1024','MT.1059' -and $_.ReasonCode -ceq 'DryRun' }).Count -ne 2 -or
    @($long | Where-Object Id -CIn 'MT.1033','MT.1034').Count -ne 2) {
  throw 'Graph-only default selection changed.'
}
[pscustomobject]@{
  name = 'GraphOnlyDryRun'
  beforeDefaults = $graph.Count
  preview = $preview.Count
  longRunningAfterPreview = $long.Count
  requiredBeforeExpansion = $graph.Count - $preview.Count - $long.Count
  licenseSkipsStillBlocking = @($graph | Where-Object ReasonCode -CEQ 'LicenseNotFound').Count
} | ConvertTo-Json
$fixtureIds = @('MT.1068','MT.1069','MT.1070','MT.1024','MT.1059','MT.1033','DISA.V-267303')
$fixtureCatalog = @($catalog.Tests | Where-Object Id -CIn $fixtureIds)
if ($fixtureCatalog.Count -ne $fixtureIds.Count) { throw 'Unexpected fixture catalog membership.' }
$parameters.ExcludeTestId = @($catalog.Tests.Id | Where-Object { $_ -cnotin $fixtureIds })
$plan = $null
$engineHash = $null
$result = Invoke-Maester300WithEngineEvidence -VerifiedNativePlan ([ref]$plan) -VerifiedEngineSha256 ([ref]$engineHash) -Parameters $parameters -OutputDirectory $fullOutput -ExpectedPesterIds $profile.ExpectedPesterIds
$junit = Join-Path $fullOutput 'assessment-junit.xml'
& $module {
  param($Result, $Path)
  Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
} $result $junit
$report = $null
$evidence = Get-MaesterAssessmentEvidence -NativePlan $plan -Catalog $fixtureCatalog -Output @($result) -RunId $runId -OutputDirectory $fullOutput -JunitPath $junit `
  -ExpectedTenantIds @('11111111-1111-4111-8111-111111111111') -VerifiedReportBytes ([ref]$report)
if ($engineHash -ine (Get-FileHash -LiteralPath (Join-Path $fullOutput 'pester-engine.xml')).Hash -or
    $plan.Controls['MT.1033'].Reason -cne 'LongRunning' -or $plan.Controls['DISA.V-267303'].Reason -cne 'Preview' -or
    ($plan.Families['MT.1024'].Ids -join ',') -cne 'MT.1024.one,MT.1024.two' -or -not $plan.Families['MT.1059'].Empty -or
    $evidence.Workloads.Graph.ExecutedCount -ne 5 -or $evidence.Counts.PassedCount -ne 5 -or $evidence.Counts.FailedCount -ne 1 -or $report.Length -eq 0 -or
    $global:OfflineTransportAttempts -ne 0) {
  throw "Unexpected offline report contract (transport attempts: $global:OfflineTransportAttempts)."
}
[pscustomobject]@{
  name = 'CompleteReport'
  verdict = $evidence.Outcome
  passed = $evidence.Counts.PassedCount
  failed = $evidence.Counts.FailedCount
  executedCore = $evidence.CoreCases
  native = $evidence.Workloads.Graph
  families = $plan.Families
  omitted = @($plan.Controls['MT.1033'].Reason, $plan.Controls['DISA.V-267303'].Reason)
  executedPester = $profile.ExpectedPesterIds
  reportSha256 = $evidence.ReportSha256
  attempts = $global:OfflineTransportAttempts
} | ConvertTo-Json -Depth 4

# Keep the captured plan fixed. Rebalance counts so each negative must fail
# specifically at membership verification, before report-byte reconciliation.
foreach ($case in 'MissingControl','MissingInstance','Substitution','WrongParent','WrongInstance','FalseEmpty','WrongEmptyReason') {
  $copy = $result.PSObject.Copy()
  $copy.Tests = @($result.Tests | ForEach-Object { $_.PSObject.Copy() })
  $child = $copy.Tests | Where-Object Id -CEQ 'MT.1024.two'
  $expected = 'assessment.familyMembershipMismatch'
  switch ($case) {
    'MissingControl' {
      $copy.Tests = @($copy.Tests | Where-Object Id -CNE 'MT.1070')
      $copy.TotalCount--; $copy.PassedCount--
      $expected = 'assessment.workloadNotExecuted:Graph'
    }
    'MissingInstance' {
      $copy.Tests = @($copy.Tests | Where-Object Id -CNE 'MT.1024.two')
      $copy.TotalCount--; $copy.PassedCount--
      $expected = 'assessment.workloadNotExecuted:Graph'
    }
    'Substitution' { $child.Id = 'MT.1024.unplanned'; $child.InstanceId = $child.Id }
    'WrongParent' { $child.ParentId = 'MT.1059' }
    'WrongInstance' { $child.InstanceId = 'MT.1024.one' }
    'FalseEmpty' {
      $copy.Tests = @($copy.Tests | Where-Object Id -CNE 'MT.1024.one')
      $child.Id = 'MT.1024'; $child.InstanceId = $null
      $child.Result = 'Skipped'; $child.ReasonCode = 'NoInstances'
      $copy.TotalCount--; $copy.PassedCount -= 2; $copy.SkippedCount++
    }
    'WrongEmptyReason' { ($copy.Tests | Where-Object Id -CEQ 'MT.1059').ReasonCode = 'TestSkipped' }
  }
  $reason = 'accepted'
  try {
    $null = Get-MaesterAssessmentEvidence -NativePlan $plan -Catalog $fixtureCatalog -Output @($copy) -RunId $runId -OutputDirectory $fullOutput -JunitPath $junit
  } catch { $reason = $_.Exception.Message }
  if ($reason -cne $expected) { throw "Unexpected $case verdict $reason" }
  Write-Output "$case rejected ($reason)"
}

$wrongOutput = (New-Item -ItemType Directory -Path (Join-Path $Workspace 'wrong-membership')).FullName
$reason = $null
try {
  $null = Invoke-Maester300WithEngineEvidence -Parameters $parameters -OutputDirectory $wrongOutput -ExpectedPesterIds 'FIXTURE.9999'
}
catch { $reason = $_.Exception.Message }
if ($reason -cne 'assessment.pesterMembershipMismatch' -or $global:OfflineTransportAttempts -ne 0) {
  throw 'Expected exact Pester membership rejection without transport.'
}
[pscustomobject]@{ name = 'WrongMembership'; verdict = $reason; attempts = $global:OfflineTransportAttempts } | ConvertTo-Json
