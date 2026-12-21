#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$AdoOrganization,

  [Parameter(Mandatory = $true)]
  [string]$AdoProject,

  [Parameter(Mandatory = $true)]
  [string]$PipelineName,

  [ValidateRange(1, [int]::MaxValue)]
  [int]$PipelineId,

  [ValidateRange(1, [int]::MaxValue)]
  [int]$PipelineRevision,

  [guid]$ProjectId,

  [guid]$RepositoryId,

  [string]$PipelineYamlPath,

  [Parameter(Mandatory = $false)]
  [string]$Branch = 'main',

  [Parameter(Mandatory = $false)]
  [int]$TimeoutMinutes = 30,

  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [hashtable]$ExpectedPipelineBinding,

  [string]$ExpectedSourceVersion,

  [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PipelineValidation.Core.psm1') -Force

function ConvertTo-PlainTextToken {
  param(
    [Parameter(Mandatory = $true)]
    $TokenValue
  )

  if ($TokenValue -is [string]) {
    return $TokenValue
  }

  if ($TokenValue -is [System.Security.SecureString]) {
    $ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($TokenValue)
    try {
      return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    }
    finally {
      [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    }
  }

  return [string]$TokenValue
}

function Get-AzureDevOpsCliAccessToken {
  param(
    [Parameter(Mandatory = $false)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false)]
    [string]$TenantId
  )

  return Get-AzCliAccessToken -Resource '499b84ac-1321-427f-aa17-267ca6975798' -SubscriptionId $SubscriptionId -TenantId $TenantId
}

function Get-AzureDevOpsAccessToken {
  param(
    [Parameter(Mandatory = $false)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false)]
    [string]$TenantId
  )

  $cliToken = Get-AzureDevOpsCliAccessToken -SubscriptionId $SubscriptionId -TenantId $TenantId
  if (-not [string]::IsNullOrWhiteSpace($cliToken)) {
    return $cliToken
  }

  try {
    $selectedAzContext = Get-AzContext -ErrorAction Stop
    if (-not $selectedAzContext -or -not $selectedAzContext.Subscription -or -not $selectedAzContext.Tenant -or
        $selectedAzContext.Subscription.Id -ne $SubscriptionId -or $selectedAzContext.Tenant.Id -ne $TenantId) {
      throw 'Azure PowerShell context does not match the validated pipeline target.'
    }
    $tokenParams = @{ ResourceUrl = '499b84ac-1321-427f-aa17-267ca6975798' }
    if (-not [string]::IsNullOrWhiteSpace($TenantId)) {
      $tokenParams['TenantId'] = $TenantId
    }
    $tokenResponse = Get-AzAccessToken @tokenParams
    $azToken = ConvertTo-PlainTextToken -TokenValue $tokenResponse.Token
    if (-not [string]::IsNullOrWhiteSpace($azToken)) {
      return $azToken.Trim()
    }
  }
  catch {
    Write-Verbose "Azure PowerShell Azure DevOps token acquisition failed: $($_.Exception.Message)"
  }

  throw 'Could not acquire an Azure DevOps token. Ensure the selected Azure CLI or Azure PowerShell account is authenticated for the target tenant.'
}

function Get-OptionalPropertyValue {
  param(
    [Parameter(Mandatory = $false)]
    $InputObject,

    [Parameter(Mandatory = $true)]
    [string]$PropertyName
  )

  if ($null -eq $InputObject) {
    return $null
  }
  if ($InputObject -is [System.Collections.IDictionary]) {
    return $InputObject[$PropertyName]
  }

  $property = $InputObject.PSObject.Properties | Where-Object { $_.Name -ieq $PropertyName } | Select-Object -First 1
  if ($property) {
    return $property.Value
  }

  return $null
}

Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -Force
Import-Module Az.Accounts -Force
Import-Module ADOPS -Force

if (-not $SubscriptionId) {
  $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID
}
if (-not $TenantId -and $env:AZURE_TENANT_ID) {
  $TenantId = $env:AZURE_TENANT_ID
}

if ([string]::IsNullOrWhiteSpace($SubscriptionId) -or [string]::IsNullOrWhiteSpace($TenantId)) {
  throw 'SubscriptionId and TenantId are required to validate the intended pipeline target.'
}
$selectedSubscription = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
$SubscriptionId = $selectedSubscription.id
$TenantId = $selectedSubscription.tenantId

$devOpsToken = Get-AzureDevOpsCliAccessToken -SubscriptionId $SubscriptionId -TenantId $TenantId

if ($SubscriptionId -and [string]::IsNullOrWhiteSpace($devOpsToken)) {
  $existingContext = Get-AzContext -ErrorAction SilentlyContinue
  $requiresLogin = $true
  if ($existingContext -and $existingContext.Subscription -and $existingContext.Subscription.Id -eq $SubscriptionId) {
    if (-not $TenantId -or ($existingContext.Tenant -and $existingContext.Tenant.Id -eq $TenantId)) {
      $requiresLogin = $false
    }
  }

  if ($requiresLogin) {
    $connectParameters = @{ Subscription = $SubscriptionId }
    if ($TenantId) {
      $connectParameters['Tenant'] = $TenantId
    }
    Connect-AzAccount @connectParameters | Out-Null
  }
}

$devOpsToken = Get-AzureDevOpsAccessToken -SubscriptionId $SubscriptionId -TenantId $TenantId
Connect-ADOPS -Organization $AdoOrganization -OAuthToken $devOpsToken -SkipVerification | Out-Null

$hasDefinitionTarget = $PSBoundParameters.ContainsKey('PipelineId') -or $PSBoundParameters.ContainsKey('PipelineRevision') -or
  $PSBoundParameters.ContainsKey('ProjectId') -or $PSBoundParameters.ContainsKey('RepositoryId') -or
  $PSBoundParameters.ContainsKey('PipelineYamlPath')
$refName = if ($Branch.StartsWith('refs/heads/', [StringComparison]::Ordinal)) { $Branch } else { "refs/heads/$Branch" }
$ordinal = [StringComparison]::Ordinal
if ($PSBoundParameters.ContainsKey('ExpectedPipelineBinding')) {
  if ($hasDefinitionTarget) { throw 'Use one exact pipeline binding form.' }
  $binding = $ExpectedPipelineBinding
  $boundProjectId = [guid]::Empty
  $boundRepositoryId = [guid]::Empty
  if (-not $binding -or [string]$binding.id -cnotmatch '^[1-9][0-9]*$' -or [string]$binding.revision -cnotmatch '^[1-9][0-9]*$' -or
      -not [string]::Equals([string]$binding.name, $PipelineName, $ordinal) -or
      -not [string]::Equals([string]$binding.branch, $refName, $ordinal) -or
      $ExpectedSourceVersion -cnotmatch '^[a-f0-9]{40}$' -or
      -not [int]::TryParse([string]$binding.id, [ref]$PipelineId) -or
      -not [int]::TryParse([string]$binding.revision, [ref]$PipelineRevision) -or
      -not [guid]::TryParseExact([string]$binding.projectId, 'D', [ref]$boundProjectId) -or
      -not [guid]::TryParseExact([string]$binding.repositoryId, 'D', [ref]$boundRepositoryId)) {
    throw 'Invalid approved pipeline validation binding.'
  }
  $ProjectId = $boundProjectId
  $RepositoryId = $boundRepositoryId
  $PipelineYamlPath = [string]$binding.yamlPath
  if ($PipelineYamlPath -and -not $PipelineYamlPath.StartsWith('/', $ordinal)) {
    $PipelineYamlPath = '/' + $PipelineYamlPath
  }
  $hasDefinitionTarget = $true
}

$runProject = [uri]::EscapeDataString($AdoProject)
if ($PSBoundParameters.ContainsKey('ExpectedSourceVersion') -and
    (-not $hasDefinitionTarget -or $ExpectedSourceVersion -cnotmatch '^[a-f0-9]{40}$')) {
  throw 'An exact pipeline binding and immutable source commit are required together.'
}
if ($hasDefinitionTarget) {
  if ($PipelineId -le 0 -or $PipelineRevision -le 0 -or -not $ProjectId -or -not $RepositoryId -or $ProjectId -eq [guid]::Empty -or $RepositoryId -eq [guid]::Empty -or
      [string]::IsNullOrWhiteSpace($PipelineYamlPath)) {
    throw 'PipelineId, PipelineRevision, ProjectId, RepositoryId, and PipelineYamlPath are all required for exact validation.'
  }
  $runProject = [string]$ProjectId
  $base = "https://dev.azure.com/$([uri]::EscapeDataString($AdoOrganization))/$runProject/_apis"
  $definition = Invoke-ADOPSRestMethod -Method GET -Uri "$base/build/definitions/$($PipelineId)?api-version=7.1"
  Assert-MaesterPipelineDefinition -Definition $definition -PipelineId $PipelineId -PipelineName $PipelineName -ProjectId $ProjectId -RepositoryId $RepositoryId -YamlPath $PipelineYamlPath -Branch $refName
  if ($definition.revision -ne $PipelineRevision) {
    throw "Pipeline $PipelineId revision changed before queueing."
  }
  $self = @{ refName = $refName }
  if ($ExpectedSourceVersion) {
    if (-not [string]::Equals([string]$definition.name, $PipelineName, $ordinal)) {
      throw 'Pipeline name changed after setup approval; validation was not queued.'
    }
    $self.version = $ExpectedSourceVersion
  }
  $runBody = @{ resources = @{ repositories = @{ self = $self } } } | ConvertTo-Json -Depth 6
  $run = Invoke-ADOPSRestMethod -Method POST -Uri "$base/pipelines/$PipelineId/runs?pipelineVersion=$PipelineRevision&api-version=7.1" -Body $runBody
  if ($ExpectedSourceVersion) {
    $returnedDefinition = Get-OptionalPropertyValue -InputObject $run -PropertyName 'pipeline'
    if ([string](Get-OptionalPropertyValue -InputObject $returnedDefinition -PropertyName 'id') -cne [string]$PipelineId -or
        [string](Get-OptionalPropertyValue -InputObject $returnedDefinition -PropertyName 'revision') -cne [string]$PipelineRevision) {
      throw 'Pipeline was queued but its response did not match the exact approved definition.'
    }
    $runRepositories = Get-OptionalPropertyValue -InputObject (Get-OptionalPropertyValue -InputObject $run -PropertyName 'resources') -PropertyName 'repositories'
    $runSource = Get-OptionalPropertyValue -InputObject $runRepositories -PropertyName 'self'
    if (-not [string]::Equals([string](Get-OptionalPropertyValue -InputObject $runSource -PropertyName 'refName'), $refName, $ordinal) -or
        -not [string]::Equals([string](Get-OptionalPropertyValue -InputObject $runSource -PropertyName 'version'), $ExpectedSourceVersion, $ordinal)) {
      throw 'Pipeline was queued but its response did not verify the exact requested repository ref and source commit.'
    }
  }
}
else {
  $pipeline = @(Get-ADOPSPipeline -Project $AdoProject -Name $PipelineName -Organization $AdoOrganization)
  if ($pipeline.Count -ne 1) { throw "Pipeline '$PipelineName' was not found uniquely in project '$AdoProject'." }
  $run = Start-ADOPSPipeline -Project $AdoProject -Name $PipelineName -Branch $Branch -Organization $AdoOrganization
  $pipelineId = [int](Get-OptionalPropertyValue -InputObject $pipeline[0] -PropertyName 'id')
}
$runId = [string](Get-OptionalPropertyValue -InputObject $run -PropertyName 'id')
if (-not $runId) {
  throw "Pipeline '$PipelineName' was started but run id could not be determined."
}

Write-Host "Started pipeline run id: $runId"

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$runState = [string](Get-OptionalPropertyValue -InputObject $run -PropertyName 'state')
if ([string]::IsNullOrWhiteSpace($runState)) {
  $runState = 'unknown'
}
$runResult = [string](Get-OptionalPropertyValue -InputObject $run -PropertyName 'result')
$runUrl = $null
$lastStatusMessage = $null
$notStartedSince = $null

$runDetailsUri = "https://dev.azure.com/$([uri]::EscapeDataString($AdoOrganization))/$runProject/_apis/pipelines/$pipelineId/runs/$($runId)?api-version=7.1-preview.1"
while ((Get-Date) -lt $deadline) {
  $runDetails = Invoke-ADOPSRestMethod -Method GET -Uri $runDetailsUri
  $detailsState = [string](Get-OptionalPropertyValue -InputObject $runDetails -PropertyName 'state')
  if (-not [string]::IsNullOrWhiteSpace($detailsState)) {
    $runState = $detailsState
  }

  $detailsResult = [string](Get-OptionalPropertyValue -InputObject $runDetails -PropertyName 'result')
  if (-not [string]::IsNullOrWhiteSpace($detailsResult)) {
    $runResult = $detailsResult
  }

  $links = Get-OptionalPropertyValue -InputObject $runDetails -PropertyName '_links'
  $webLink = Get-OptionalPropertyValue -InputObject $links -PropertyName 'web'
  $href = [string](Get-OptionalPropertyValue -InputObject $webLink -PropertyName 'href')
  if (-not [string]::IsNullOrWhiteSpace($href)) {
    $runUrl = $href
  }

  $statusMessage = if (-not [string]::IsNullOrWhiteSpace($runResult) -and $runResult -ne 'unknown') {
    "Pipeline run status: state=$runState result=$runResult"
  }
  else {
    "Pipeline run status: state=$runState"
  }

  if ($statusMessage -ne $lastStatusMessage) {
    Write-Host $statusMessage
    $lastStatusMessage = $statusMessage
  }

  if ($runState -eq 'notStarted') {
    if ($null -eq $notStartedSince) {
      $notStartedSince = Get-Date
    }
    $notStartedMinutes = [int]([Math]::Floor(((Get-Date) - $notStartedSince).TotalMinutes))
    if ($notStartedMinutes -ge 3) {
      $pipelinesUrl = "https://dev.azure.com/$AdoOrganization/$AdoProject/_build"
      Write-Warning ("Pipeline run has been queued for $notStartedMinutes minute(s) without starting. " +
        "This may indicate all parallel jobs are in use by other in-progress runs. " +
        "Check for stuck in-progress pipeline runs across your ADO organization and cancel them to free a parallel job slot.")
      Write-Warning "Pipelines list: $pipelinesUrl"
      if ($runUrl) {
        Write-Warning "Current run: $runUrl"
      }
      throw ("Pipeline run '$runId' was queued for $notStartedMinutes minute(s) without starting. " +
        "No parallel job slots are available. Cancel other in-progress pipeline runs and retry. " +
        "Pipelines: $pipelinesUrl")
    }
  }
  else {
    $notStartedSince = $null
  }

  if ($runState -eq 'completed') {
    break
  }

  Start-Sleep -Seconds 20
}

if ($runState -ne 'completed') {
  throw "Pipeline run '$runId' did not complete within $TimeoutMinutes minutes. Last state: $runState"
}

if ([string]::IsNullOrWhiteSpace($runResult)) {
  $runResult = 'unknown'
}

$validationPassed = $false
if ($runResult -eq 'succeeded') {
  $validationPassed = $true
}
elseif ($runResult -eq 'failed') {
  $isExpectedFailure = Test-ExpectedMaesterFinding -Organization $AdoOrganization -Project $AdoProject -RunId $runId
  if ($isExpectedFailure) {
    Write-Warning "Pipeline run '$runId' completed with result 'failed' because Maester reported test findings. Treating this as successful validation."
    $validationPassed = $true
  }
  else {
    if ($runUrl) {
      throw "Pipeline run '$runId' completed with result '$runResult'. Details: $runUrl"
    }
    throw "Pipeline run '$runId' completed with result '$runResult'."
  }
}
else {
  if ($runUrl) {
    throw "Pipeline run '$runId' completed with result '$runResult'. Details: $runUrl"
  }
  throw "Pipeline run '$runId' completed with result '$runResult'."
}

Write-Host "Pipeline validation completed successfully. Run id: $runId"
if ($runUrl) {
  Write-Host "Run URL: $runUrl"
}

$result = [pscustomobject]@{
  ValidationPassed = $validationPassed
  PipelineName     = $PipelineName
  PipelineId       = $pipelineId
  RunId            = $runId
  FinalState       = $runState
  FinalResult      = $runResult
  RunUrl           = $runUrl
  CompletedAt      = (Get-Date).ToString('o')
}

if ($PassThru) {
  return $result
}
