#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$PackageDirectory,
  [string]$RunnerPath = (Join-Path $PSScriptRoot '../scripts/Invoke-MaesterAzureDevOpsRun.ps1'),
  [switch]$Baseline,
  [switch]$ShadowingBaseline
)
$ErrorActionPreference = 'Stop'
$PSDefaultParameterValues["Invoke-Maester:SkipVersionCheck"] = $true
$work = [IO.Directory]::CreateTempSubdirectory('ado-locked-reads-').FullName
try {
  $pins = @{
    'Maester.2.2.0' = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C'
    'Pester.6.2.0' = 'E6AC7418D4F12500269AACA58AE56CF1CAAFBBF1AFA2CEC334E289D1CF50A239'
    'Microsoft.Graph.Authentication.2.41.0' = '42E8B7A8BBA6AFD1910510D8108C1871EE5D12C5A4818CC4C36CA406369A7AFD'
  }
  foreach ($package in 'Pester.6.2.0','Microsoft.Graph.Authentication.2.41.0','Maester.2.2.0') {
    $archive = Join-Path $PackageDirectory "$package.nupkg"
    if ((Get-FileHash $archive).Hash -cne $pins[$package]) { throw "Invalid package digest for $package" }
    $destination = Join-Path $work $package
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $destination)
    Import-Module (Join-Path $destination ($package -replace '\.\d+\.\d+\.\d+$','.psd1')) -Force
  }
  $maesterModule = Get-Module Maester
  $lockedTests = Join-Path $maesterModule.ModuleBase 'maester-tests'
  $ast = [Management.Automation.Language.Parser]::ParseFile($RunnerPath, [ref]$null, [ref]$null)
  Import-Module (Join-Path (Split-Path $RunnerPath -Parent) 'Maester.AssessmentAuthorization.psm1') -Force
  foreach ($name in 'Repair-MaesterRecommendationDiscovery','Repair-Maester22MdiDiscovery','Get-VerifiedMaesterFindingCount') {
    $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name }, $true)
    if ($definition) { . ([scriptblock]::Create($definition.Extent.Text)) }
    elseif (-not $Baseline) { throw "Production function $name missing" }
  }
  $invokeAst = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and
      $node.Extent.Text -like '$assessmentOutput = @(Invoke-Maester @maesterInvokeParameters *'
  }, $true)
  if (-not $invokeAst) { throw 'Production ordinary assessment invocation missing.' }
  $invoke = [scriptblock]::Create($invokeAst.Extent.Text)
  $splatAst = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and
      $node.Left.Extent.Text -ceq '$maesterInvokeParameters'
  }, $true)
  if (-not $splatAst -or $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.CommandAst] -and
      $node.GetCommandName() -ieq 'Send-MtMail'
  }, $true)) { throw 'The locked ADO runner must not dispatch mail.' }
  $buildSplat = [scriptblock]::Create($splatAst.Extent.Text)
  if (-not $Baseline) {
    Import-Module (Join-Path (Split-Path $RunnerPath -Parent) 'Maester.CustomTests.psm1') -Force
    $customRoot = New-Item -ItemType Directory (Join-Path $work 'custom')
    Set-Content (Join-Path $customRoot 'Sample.Tests.ps1') "Describe 'Sample' { It 'CUSTOM.FIXTURE.1: Offline sentinel' { 1 | Should -Be 1 } }"
    $approved = New-MaesterCustomPackage $customRoot (Join-Path $work 'approved') FIXTURE https://example.invalid/synthetic ('a' * 40) ([guid]'11111111-1111-4111-8111-111111111111') ([guid]'22222222-2222-4222-8222-222222222222')
    $customPackage = Read-MaesterCustomPackage $approved.Path $approved.ManifestSha256
  }
  # A configured recipient uses no mail path in the locked ADO runner.
  $MailRecipient = 'fixture@example.invalid'
  foreach ($cmd in 'Connect-MgGraph','Connect-AzAccount','Invoke-RestMethod','Invoke-WebRequest','Send-MtMail') {
    Set-Item "function:global:$cmd" { throw 'Unexpected external transport' }
  }
  function global:Get-MgContext {
    @{ Environment = 'Global'; AuthType = 'ManagedIdentity'; TenantId = '11111111-1111-4111-8111-111111111111' }
  }
  function global:Get-MgEnvironment { param($Name) @{ GraphEndpoint = 'https://graph.microsoft.com' } }
  function global:Invoke-MgGraphRequest {
    [CmdletBinding()]
    param([string]$Method, [uri]$Uri, $Headers, $OutputType, $Body, [switch]$SkipHttpErrorCheck, $StatusCodeVariable)
    if ($Uri.Authority -cne 'graph.microsoft.com' -or $Method -cne 'GET') { throw 'Unexpected fixture transport.' }

    $path = $Uri.AbsolutePath
    $case = $global:EntitlementReadCase
    $global:EntitlementReadRequests.Add(($path + $Uri.Query))
    $status = switch ($case) {
      'service-forbidden' { if ($path -ceq '/beta/servicePrincipals/fixture-sp') { 403 } }
      'group-unauthorized' { if ($path -ceq '/beta/groups/fixture-group') { 401 } }
      'catalog-unavailable' { if ($path.EndsWith('/accessPackageCatalogs')) { 503 } }
      'objects-not-found' { if ($path -cin '/beta/servicePrincipals/fixture-sp', '/beta/groups/fixture-group') { 404 } }
      'policies-second-page' { if ($path.EndsWith('/accessPackageAssignmentPolicies') -and $Uri.Query -ceq '?page=2') { 403 } }
      'resources-second-page' { if ($path.EndsWith('/accessPackageResourceRoleScopes') -and $Uri.Query -ceq '?page=2') { 404 } }
      'approvers-second-page' { if ($path.EndsWith('/accessPackageAssignmentPolicies') -and $Uri.Query -ceq '?page=2&test=approvers') { 404 } }
    }
    if ($status) {
      $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$status)
      throw [Microsoft.Graph.PowerShell.Authentication.Helpers.HttpResponseException]::new("Synthetic Graph status $status", $response)
    }

    if ($path -ceq '/beta/directory/recommendations') { return @{ value = @() } }
    if ($path -ceq '/beta/security/identities/healthIssues') {
      $json = switch ($case) {
        'mdi-open' {
          if (-not $Uri.Query) { '{"value":[],"@odata.nextLink":"https://graph.microsoft.com/beta/security/identities/healthIssues?page=2"}' }
          else { '{"value":[{"displayName":"Synthetic issue","status":"open","severity":"medium","domainNames":["example.invalid"],"sensorDNSNames":["sensor.example.invalid"],"recommendations":["Synthetic action"],"createdDateTime":"2026-01-01T00:00:00Z"}]}' }
        }
        'mdi-malformed' { '{"value":null}' }
        'mdi-alias-next' { '{"value":[],"@odata.NextLink":"https://graph.microsoft.com/beta/security/identities/healthIssues?page=2"}' }
        'mdi-keys-only' { '{"value":[],"Keys":[]}' }
        'mdi-keys-error' { '{"value":[],"Keys":[],"ERROR":{"code":"SyntheticFailure"}}' }
        'mdi-keys-continuation' { '{"value":[],"Keys":[],"@odata.NextLink":"https://graph.microsoft.com/beta/security/identities/healthIssues?page=2"}' }
        'mdi-alias-error' { '{"value":[],"ERROR":{"code":"SyntheticFailure"}}' }
        default { '{"value":[]}' }
      }
      if ($OutputType -eq 'Hashtable') { return (ConvertFrom-Json $json -AsHashtable) }
      if ($OutputType -cne 'HttpResponseMessage' -or -not $SkipHttpErrorCheck) { throw 'Expected raw MDI HTTP response' }
      $code = if ($case -ceq 'mdi-unauthorized') { 401 } elseif ($case -eq 'mdi-denied' -or ($case -eq 'mdi-denied-page' -and $Uri.Query)) { 403 } else { 200 }
      if ($case -eq 'mdi-denied-page' -and -not $Uri.Query) {
        $json = '{"value":[],"@odata.nextLink":"https://graph.microsoft.com/beta/security/identities/healthIssues?page=2"}'
      }
      $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$code)
      $response.Content = [Net.Http.StringContent]::new($json)
      return $response
    }
    $base = '/beta/identityGovernance/entitlementManagement'
    switch -CaseSensitive ($path) {
      '/v1.0/organization' { return [pscustomobject]@{ value = @(@{ displayName = 'Synthetic organization' }) } }
      '/v1.0/organization/11111111-1111-4111-8111-111111111111/branding/localizations/default/bannerLogo' { return }
      '/v1.0/subscribedSkus' {
        if ($case -ceq 'no-license') { return [pscustomobject]@{ value = @() } }
        return [pscustomobject]@{ value = @(@{ capabilityStatus = 'Enabled'; servicePlans = @(@{ servicePlanId = 'eec0eb4f-6444-4f95-aba0-50c24d67f998' }) }) }
      }
      "$base/accessPackageCatalogs" { return [pscustomobject]@{ value = @(@{ id = 'fixture-catalog'; displayName = 'Synthetic catalog' }) } }
      "$base/accessPackages" { return [pscustomobject]@{ value = @(@{ id = 'fixture-package'; displayName = 'Synthetic package'; catalogId = 'fixture-catalog' }) } }
      "$base/accessPackageCatalogs/fixture-catalog/accessPackageResources" {
        return [pscustomobject]@{ value = @(@{ id = 'fixture-resource'; originId = 'fixture-sp'; displayName = 'Synthetic resource'; resourceType = 'Application' }) }
      }
      "$base/accessPackages/fixture-package/assignmentPolicies" {
        return [pscustomobject]@{ value = @(@{ requestApprovalSettings = @{
          approvalStages = @(@{ primaryApprovers = @(@{ '@odata.type' = '#microsoft.graph.groupMembers'; groupId = 'fixture-group' }) })
        } }) }
      }
      "$base/accessPackageAssignmentPolicies" {
        $page = @{ value = @(@{ id = 'fixture-policy'; displayName = 'Synthetic policy'; requestorSettings = @{ acceptRequests = $false } }) }
        if ($case -ceq 'policies-second-page') { $page['@odata.nextLink'] = "https://graph.microsoft.com${path}?page=2" }
        if ($Uri.Query -match 'filter') {
          if ($case -ceq 'approvers-second-page') { $page['@odata.nextLink'] = "https://graph.microsoft.com${path}?page=2&test=approvers" }
          if ($case -cin 'ordinary', 'objects-not-found') {
            $page.value[0].requestApprovalSettings = @{
              isApprovalRequired = $true
              approvalStages = @(@{ primaryApprovers = @(@{ '@odata.type' = '#microsoft.graph.groupMembers'; groupId = 'fixture-group' }) })
            }
          }
        }
        return [pscustomobject]$page
      }
      "$base/accessPackages/fixture-package/accessPackageResourceRoleScopes" {
        $page = @{ value = @(@{ accessPackageResourceScope = @{ originId = 'other-sp' } }) }
        if ($case -ceq 'resources-second-page') { $page['@odata.nextLink'] = "https://graph.microsoft.com${path}?page=2" }
        return [pscustomobject]$page
      }
      '/beta/servicePrincipals/fixture-sp' { return [pscustomobject]@{ id = 'fixture-sp'; appRoles = @() } }
      '/beta/groups/fixture-group' { return [pscustomobject]@{ id = 'fixture-group' } }
      '/beta/groups/fixture-group/members' { return [pscustomobject]@{ value = @(@{ id = 'fixture-member' }) } }
      default { throw 'Unexpected synthetic Graph route.' }
    }
  }


  $names = if ($ShadowingBaseline) { 'mdi-keys-only','mdi-keys-error','mdi-keys-continuation' } elseif ($Baseline) { 'mdi-empty','resources-second-page','approvers-second-page' } else {
    'mdi-empty','mdi-open','mdi-denied','mdi-unauthorized','mdi-malformed','mdi-denied-page','mdi-alias-next','mdi-alias-error','mdi-keys-only','mdi-keys-error','mdi-keys-continuation','ordinary','no-license','objects-not-found',
    'service-forbidden','group-unauthorized','catalog-unavailable','policies-second-page','resources-second-page','approvers-second-page'
  }
  foreach ($case in $names) {
    $global:EntitlementReadCase = $case
    $global:EntitlementReadRequests = [Collections.Generic.List[string]]::new()
    $tempRoot = Join-Path $work $case
    $testsPath = Join-Path $tempRoot 'tests'
    $relative = @('Maester/Entra/Test-EntraRecommendations.Tests.ps1')
    if ($case.StartsWith('mdi-') -or -not $Baseline) { $relative += 'Maester/Defender/Test-MtMdiHealthIssues.Tests.ps1' }
    if (-not $case.StartsWith('mdi-')) {
      $relative += foreach ($name in 'ValidResourceRoles','DeletedGroups','InactivePolicies','OrphanedResources','ValidApprovers') {
        "Maester/Entra/Test-MtEntitlementManagement$name.Tests.ps1"
      }
    }
    foreach ($file in $relative) {
      $dest = Join-Path $testsPath $file
      $null = New-Item -ItemType Directory (Split-Path $dest) -Force
      Copy-Item (Join-Path $lockedTests $file) $dest
    }
    Set-Content (Join-Path $testsPath 'Sentinel.Tests.ps1') "Describe 'Offline sentinel' { It 'FIXTURE.1: succeeds' { 1 | Should -Be 1 } }"
    Repair-MaesterRecommendationDiscovery -TestsPath $testsPath
    if (-not $Baseline) { Repair-Maester22MdiDiscovery -TestsPath $testsPath }
    $resultsXmlPath = Join-Path $tempRoot 'results.xml'
    $pesterConfiguration = New-PesterConfiguration
    $pesterConfiguration.TestResult.Enabled = $true
    $pesterConfiguration.TestResult.OutputFormat = 'NUnitXml'
    $pesterConfiguration.TestResult.OutputPath = $resultsXmlPath
    $testsRoot = $testsPath
    $outputFolder = $tempRoot
    . $buildSplat
    if ($maesterInvokeParameters.Keys -match '^Mail') { throw 'The ordinary runner passed mail to Maester.' }
    $maesterInvokeParameters.SkipGraphConnect = $true
    $assessmentOutput = @()
    $assessmentInvocationErrors = @()
    $global:LASTEXITCODE = -1
    $decision = 'accepted'
    $diagnostics = @()
    try {
      $diagnostics = @(. $invoke 6>&1)
      $code = $global:LASTEXITCODE
      Assert-MaesterAssessmentRequests -TestsPath $testsPath -InvocationErrors $assessmentInvocationErrors
      $null = Get-VerifiedMaesterFindingCount -Output $assessmentOutput -PesterExitCode $code -ResultPath $resultsXmlPath
    } catch { $decision = $_.Exception.Message }
    $rows = @($assessmentOutput | Where-Object { $_.PSObject.Properties['Tests'] } | ForEach-Object { $_.Tests } | ForEach-Object { "$($_.Id)=$($_.Result)" })
    $continuation = [bool]($global:EntitlementReadRequests -match '\?page=2(?:&|$)')
    [pscustomobject]@{ Case=$case; Decision=$decision; Rows=$rows; Continuation=$continuation } | ConvertTo-Json -Compress
    $expected = switch -Wildcard ($case) {
      'mdi-empty' { if ($Baseline) { 'failed' } else { 'accepted' }; break }
      'mdi-open' { 'accepted'; break }
      'mdi-keys-only' { 'accepted'; break }
      'mdi-keys-*' { if ($ShadowingBaseline) { 'accepted' } else { 'failed' }; break }
      'mdi-*' { 'failed' }
      { $_ -in 'resources-second-page', 'approvers-second-page' } { if ($Baseline) { 'accepted' } else { 'assessment.entitlementReadIncomplete' } }
      { $_ -in 'service-forbidden', 'group-unauthorized', 'policies-second-page' } { 'failed' }
      'catalog-unavailable' { 'assessment.entitlementReadIncomplete' }
      default { 'accepted' }
    }
    if (($expected -eq 'failed' -and $decision -eq 'accepted') -or
        ($expected -ne 'failed' -and $decision -cne $expected)) { throw "Unexpected result for $case." }
    if (-not $Baseline -and $case -cin 'mdi-empty', 'objects-not-found', 'resources-second-page') {
      $customConfig = New-PesterConfiguration
      $customConfig.TestRegistry.Enabled = $false
      $customDecision = 'accepted'
      try {
        $custom = Invoke-MaesterAzureDevOpsCustomAssessment -Package $customPackage -BuiltInTestsPath $testsPath -InvokeParameters @{
          OutputFolder = Join-Path $tempRoot 'custom-report'; NonInteractive = $true
          SkipGraphConnect = $true; PesterConfiguration = $customConfig
        }
        if ($custom.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Passed') { throw 'Custom fixture did not execute.' }
      } catch { $customDecision = $_.Exception.Message }
      if ($customDecision -cne $expected) { throw "Unexpected custom outcome for ${case}: $customDecision" }
      Write-Output "custom $case $customDecision"
    }
    if ($case -ceq 'mdi-empty' -and -not $Baseline -and 'MT.1059=Skipped' -cnotin $rows) { throw 'Missing confirmed empty result' }
    if ($case -clike 'mdi-keys-*' -and
        (@($global:EntitlementReadRequests -clike '/beta/security/identities/healthIssues*').Count -ne 1 -or
         ($expected -eq 'accepted' -and 'MT.1059=Skipped' -cnotin $rows))) { throw "Unexpected MDI request or row for $case." }
    if ($case -cin 'mdi-keys-error', 'mdi-keys-continuation' -and -not $ShadowingBaseline -and
        'custom.mdiDiagnostic reason=invalidCollection' -cnotin @($diagnostics | ForEach-Object ToString)) {
      throw "Missing invalid collection diagnostic for $case."
    }
    if ($case -ceq 'mdi-open' -and -not ($rows -cmatch '^MT\.1059\..+=Failed$')) { throw 'Missing populated policy finding' }
    if ($case -ceq 'objects-not-found' -and ('MT.1106=Failed' -cnotin $rows -or 'MT.1107=Failed' -cnotin $rows -or 'MT.1109=Failed' -cnotin $rows)) { throw 'Legitimate 404 findings lost' }
    if ($case -ceq 'no-license' -and ($global:EntitlementReadRequests -match '/entitlementManagement/')) {
      throw 'The no-license case unexpectedly made an entitlement read.'
    }
    if ($case -match 'second-page|mdi-open|mdi-denied-page' -and -not $continuation) { throw "Missing continuation for $case." }
  }
}
finally { Remove-Item -LiteralPath $work -Recurse -Force }
