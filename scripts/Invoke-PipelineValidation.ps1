[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$AdoOrganization,

  [Parameter(Mandatory = $true)]
  [string]$AdoProject,

  [Parameter(Mandatory = $true)]
  [string]$PipelineName,

  [Parameter(Mandatory = $false)]
  [int]$ExpectedPipelineId = 0,

  [Parameter(Mandatory = $false)]
  [string]$ExpectedRepositoryId = '',

  [Parameter(Mandatory = $false)]
  [string]$ExpectedYamlPath = '',

  [Parameter(Mandatory = $false)]
  [string]$ExpectedCommitSha = '',

  [Parameter(Mandatory = $false)]
  [Collections.IDictionary]$ExpectedSource = $null,

  [Parameter(Mandatory = $false)]
  [string]$ExpectedTenantId = '',

  [Parameter(Mandatory = $false)]
  [string]$ExpectedClientId = '',

  [Parameter(Mandatory = $false)]
  [string]$ExpectedSubscriptionId = '',

  [Parameter(Mandatory = $false)]
  [string[]]$ExpectedWorkloads = @('Graph'),

  [Parameter(Mandatory = $false)]
  [bool]$ExpectStorage = $true,

  [Parameter(Mandatory = $false)]
  [bool]$ExpectWebApp = $false,

  [Parameter(Mandatory = $false)]
  [bool]$ExpectMail = $false,

  [Parameter(Mandatory = $false)]
  [string]$StorageAccountName = '',

  [Parameter(Mandatory = $false)]
  [datetimeoffset]$NotBefore = ([datetimeoffset]::UtcNow.AddMinutes(-5)),

  [Parameter(Mandatory = $false)]
  [string]$Branch = 'main',

  [Parameter(Mandatory = $false)]
  [int]$TimeoutMinutes = 30,

  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PipelineValidation.Core.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Maester.AssessmentEvidence.psm1') -Force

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

  $tokenArgs = @(
    'account',
    'get-access-token',
    '--resource',
    '499b84ac-1321-427f-aa17-267ca6975798',
    '--query',
    'accessToken',
    '-o',
    'tsv'
  )
  if (-not [string]::IsNullOrWhiteSpace($SubscriptionId)) {
    $tokenArgs += @('--subscription', $SubscriptionId)
  }
  elseif (-not [string]::IsNullOrWhiteSpace($TenantId)) {
    $tokenArgs += @('--tenant', $TenantId)
  }

  $token = (& az @tokenArgs 2>$null)
  if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($token)) {
    return ([string]$token).Trim()
  }

  return $null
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

  $property = $InputObject.PSObject.Properties | Where-Object { $_.Name -ieq $PropertyName } | Select-Object -First 1
  if ($property) {
    return $property.Value
  }

  return $null
}

Import-Module Az.Accounts -Force
Import-Module ADOPS -Force

if (-not $SubscriptionId) {
  $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID
}
if (-not $TenantId -and $env:AZURE_TENANT_ID) {
  $TenantId = $env:AZURE_TENANT_ID
}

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

$pipeline = Get-ADOPSPipeline -Project $AdoProject -Name $PipelineName -Organization $AdoOrganization
if (-not $pipeline) {
  throw "Pipeline '$PipelineName' was not found in project '$AdoProject'."
}

$pipelineId = [string](Get-OptionalPropertyValue -InputObject $pipeline -PropertyName 'id')
if ([string]::IsNullOrWhiteSpace($pipelineId)) {
  throw "Pipeline '$PipelineName' did not return a pipeline id."
}
if ($ExpectedPipelineId -gt 0 -and $pipelineId -cne ([string]$ExpectedPipelineId)) {
  throw "Pipeline '$PipelineName' resolved to id '$pipelineId', expected '$ExpectedPipelineId'."
}

$projectEncoded = [System.Uri]::EscapeDataString($AdoProject)
$definitionUri = "https://dev.azure.com/$AdoOrganization/$projectEncoded/_apis/pipelines/$($pipelineId)?api-version=7.1"
$definition = Invoke-ADOPSRestMethod -Method GET -Uri $definitionUri
$null = Assert-PipelineDefinitionBinding `
  -Definition $definition `
  -ExpectedPipelineId $pipelineId `
  -ExpectedRepositoryId $ExpectedRepositoryId `
  -ExpectedYamlPath $ExpectedYamlPath

$runStartedAt = [datetimeoffset]::UtcNow
if ($runStartedAt -lt $NotBefore) {
  $NotBefore = $runStartedAt
}

if (-not [string]::IsNullOrWhiteSpace($ExpectedCommitSha)) {
  $runPayload = New-PipelineRunRequestBody -Branch $Branch -CommitSha $ExpectedCommitSha
  $run = Invoke-ADOPSRestMethod -Method POST -Uri "https://dev.azure.com/$AdoOrganization/$projectEncoded/_apis/pipelines/$pipelineId/runs?api-version=7.1" -Body $runPayload
}
else {
  $run = Start-ADOPSPipeline -Project $AdoProject -Name $PipelineName -Branch $Branch -Organization $AdoOrganization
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

$runDetailsUri = "https://dev.azure.com/$AdoOrganization/$projectEncoded/_apis/pipelines/$pipelineId/runs/$($runId)?api-version=7.1-preview.1"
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
      $pipelinesUrl = "https://dev.azure.com/$AdoOrganization/$projectEncoded/_build"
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

if ($runResult -notin @('succeeded', 'failed')) {
  if ($runUrl) {
    throw "Pipeline run '$runId' completed with result '$runResult'. Details: $runUrl"
  }
  throw "Pipeline run '$runId' completed with result '$runResult'."
}

# Verify build identity, repository, branch, and exact generated commit SHA.
$buildUri = "https://dev.azure.com/$AdoOrganization/$projectEncoded/_apis/build/builds/$runId"
$build = Invoke-ADOPSRestMethod -Method GET -Uri "$buildUri`?api-version=7.1"
$boundBuild = Assert-PipelineBuildBinding `
  -Build $build `
  -ExpectedRunId $runId `
  -ExpectedPipelineId $pipelineId `
  -ExpectedRepositoryId $ExpectedRepositoryId `
  -ExpectedCommitSha $ExpectedCommitSha `
  -ExpectedBranch $Branch

# Download and verify the staged TestResults artifact and Maester 3.0.0 receipt.
$artifactInfo = Invoke-ADOPSRestMethod -Method GET -Uri "$buildUri/artifacts?artifactName=TestResults&api-version=7.1"
$artifactResource = Get-OptionalPropertyValue -InputObject $artifactInfo -PropertyName 'resource'
$downloadUrl = [string](Get-OptionalPropertyValue -InputObject $artifactResource -PropertyName 'downloadUrl')
if ([string]::IsNullOrWhiteSpace($downloadUrl)) {
  throw "Build '$runId' did not publish a downloadable 'TestResults' artifact."
}

$tempArtifactDir = Join-Path ([IO.Path]::GetTempPath()) ("maester-ado-artifact-" + [guid]::NewGuid().ToString('N'))
$artifactZipPath = Join-Path $tempArtifactDir 'TestResults.zip'
$artifactExtractDir = Join-Path $tempArtifactDir 'extracted'
New-Item -ItemType Directory -Path $artifactExtractDir -Force | Out-Null

$receipt = $null
$testIngestion = $null
try {
  $downloadHeaders = @{ Authorization = "Bearer $devOpsToken" }
  Invoke-WebRequest -Method GET -Uri $downloadUrl -Headers $downloadHeaders -OutFile $artifactZipPath -ErrorAction Stop | Out-Null
  Expand-Archive -LiteralPath $artifactZipPath -DestinationPath $artifactExtractDir -Force

  $artifactRoot = Join-Path $artifactExtractDir 'TestResults'
  if (-not (Test-Path -LiteralPath $artifactRoot -PathType Container)) {
    $artifactRoot = $artifactExtractDir
  }

  $receiptPath = Join-Path $artifactRoot 'assessment-evidence.json'
  if (-not (Test-Path -LiteralPath $receiptPath -PathType Leaf)) {
    throw "Downloaded 'TestResults' artifact for build '$runId' is missing 'assessment-evidence.json'."
  }

  $receiptJson = Get-Content -LiteralPath $receiptPath -Raw -ErrorAction Stop
  $receipt = Assert-MaesterAdoValidationReceipt `
    -Json $receiptJson `
    -ExpectedBuildId $runId `
    -ExpectedPipelineId $pipelineId `
    -ExpectedRepositoryId $boundBuild.RepositoryId `
    -ExpectedCommitSha $boundBuild.SourceCommitSha `
    -ExpectedTenantId $ExpectedTenantId `
    -ExpectedClientId $ExpectedClientId `
    -ExpectedSubscriptionId $ExpectedSubscriptionId `
    -ExpectedSource $ExpectedSource `
    -ExpectedWorkloads $ExpectedWorkloads `
    -ExpectStorage $ExpectStorage `
    -ExpectWebApp $ExpectWebApp `
    -ExpectMail $ExpectMail `
    -NotBefore $NotBefore

  $null = Assert-StagedArtifactContents -ArtifactDirectory $artifactRoot -Receipt $receipt

  if ($runResult -eq 'failed') {
    $isExpectedFailure = Test-ExpectedMaesterFinding `
      -Organization $AdoOrganization `
      -Project $AdoProject `
      -RunId $runId `
      -ExpectedFailedCount ([int]$receipt.Assessment.Counts.FailedCount)
    if (-not $isExpectedFailure) {
      if ($runUrl) {
        throw "Pipeline run '$runId' completed with result '$runResult' and failed expected-finding classification. Details: $runUrl"
      }
      throw "Pipeline run '$runId' completed with result '$runResult' and failed expected-finding classification."
    }
    Write-Warning "Pipeline run '$runId' completed with result 'failed' because Maester reported $($receipt.Assessment.Counts.FailedCount) policy finding(s). Verified receipt and artifact; treating as successful validation."
  }

  # Verify Azure DevOps Test Management ingested the JUnit results for this exact build using documented buildUri.
  $buildUri = if (-not [string]::IsNullOrWhiteSpace($boundBuild.BuildUri)) { $boundBuild.BuildUri } else { "vstfs:///Build/Build/$runId" }
  $encodedBuildUri = [System.Uri]::EscapeDataString($buildUri)
  $testRunsResponse = Invoke-ADOPSRestMethod -Method GET -Uri "https://dev.azure.com/$AdoOrganization/$projectEncoded/_apis/test/runs?buildUri=$encodedBuildUri&includeRunDetails=true&api-version=7.1"
  $testRuns = @(Get-OptionalPropertyValue -InputObject $testRunsResponse -PropertyName 'value')
  $testResultsByRunId = @{}
  foreach ($tr in $testRuns) {
    if ($null -ne $tr -and (Test-BuildTestRunNeedsDetailedResults -TestRun $tr)) {
      $trId = [string](Get-OptionalPropertyValue -InputObject $tr -PropertyName 'id')
      if (-not [string]::IsNullOrWhiteSpace($trId)) {
        $collected = [Collections.Generic.List[object]]::new()
        $skip = 0
        $pageSize = 1000
        for ($page = 0; $page -lt 100; $page++) {
          $resPage = Invoke-ADOPSRestMethod -Method GET -Uri "https://dev.azure.com/$AdoOrganization/$projectEncoded/_apis/test/Runs/$trId/results?`$top=$pageSize&`$skip=$skip&api-version=7.1"
          $items = @(Get-OptionalPropertyValue -InputObject $resPage -PropertyName 'value')
          foreach ($item in $items) { $collected.Add($item) }
          if ($items.Count -lt $pageSize) { break }
          $skip += $pageSize
        }
        $testResultsByRunId[$trId] = @($collected.ToArray())
      }
    }
  }
  $expectedJunitTotal = [int]$receipt.Assessment.JunitTests
  $expectedJunitFailed = [int]$receipt.Assessment.JunitFailures
  $expectedJunitSkipped = [int]$receipt.Assessment.JunitSkipped
  $expectedJunitPassed = $expectedJunitTotal - $expectedJunitFailed - $expectedJunitSkipped - [int]$receipt.Assessment.JunitErrors
  $testIngestion = Assert-BuildTestRunIngestion `
    -TestRuns $testRuns `
    -ExpectedBuildId $runId `
    -ExpectedBuildUri $buildUri `
    -ExpectedTotalTests $expectedJunitTotal `
    -ExpectedPassedTests $expectedJunitPassed `
    -ExpectedFailedTests $expectedJunitFailed `
    -ExpectedSkippedTests $expectedJunitSkipped `
    -TestResultsByRunId $testResultsByRunId

  # Verify configured Azure Storage blob locations match the verified receipt digests.
  if ($ExpectStorage -and -not [string]::IsNullOrWhiteSpace($StorageAccountName)) {
    Import-Module Az.Storage -Force -ErrorAction Stop
    $storageContext = New-AzStorageContext -StorageAccountName $StorageAccountName -UseConnectedAccount
    $archiveBlobName = [string]$receipt.Publication.ArchiveBlob
    $downloadedArchivePath = Join-Path $tempArtifactDir 'blob-archive.html.gz'
    $downloadedLatestPath = Join-Path $tempArtifactDir 'blob-latest.html'

    Get-AzStorageBlobContent -Container 'archive' -Blob $archiveBlobName -Destination $downloadedArchivePath -Context $storageContext -Force -ErrorAction Stop | Out-Null
    $archiveBlobBytes = [IO.File]::ReadAllBytes($downloadedArchivePath)
    $archiveBlobSha = Get-BytesSha256Hex -Bytes $archiveBlobBytes
    if ($archiveBlobSha -cne [string]$receipt.Assessment.ArchiveGzipSha256) {
      throw "validation.storageArchiveMismatch: Storage blob 'archive/$archiveBlobName' SHA-256 '$archiveBlobSha' disagreed with receipt '$($receipt.Assessment.ArchiveGzipSha256)'."
    }
    $archiveDecompressedSha = Get-BytesSha256Hex -Bytes (Expand-GzipBytes -CompressedBytes $archiveBlobBytes)
    if ($archiveDecompressedSha -cne [string]$receipt.Assessment.ReportSha256) {
      throw "validation.storageArchiveContentMismatch: Decompressed storage blob 'archive/$archiveBlobName' SHA-256 '$archiveDecompressedSha' disagreed with receipt '$($receipt.Assessment.ReportSha256)'."
    }

    Get-AzStorageBlobContent -Container 'latest' -Blob 'latest.html' -Destination $downloadedLatestPath -Context $storageContext -Force -ErrorAction Stop | Out-Null
    $latestBlobSha = Get-BytesSha256Hex -Bytes ([IO.File]::ReadAllBytes($downloadedLatestPath))
    if ($latestBlobSha -cne [string]$receipt.Assessment.ReportSha256) {
      throw "validation.storageLatestMismatch: Storage blob 'latest/latest.html' SHA-256 '$latestBlobSha' disagreed with receipt '$($receipt.Assessment.ReportSha256)'."
    }
  }
}
finally {
  if (Test-Path -LiteralPath $tempArtifactDir) {
    Remove-Item -LiteralPath $tempArtifactDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

Write-Host "Pipeline validation completed successfully. Run id: $runId (commit $($boundBuild.SourceCommitSha), ingested $($testIngestion.IngestedTotalTests) JUnit test(s))"
if ($runUrl) {
  Write-Host "Run URL: $runUrl"
}

$result = [pscustomobject]@{
  ValidationPassed   = $true
  PipelineName       = $PipelineName
  PipelineId         = $pipelineId
  RepositoryId       = $boundBuild.RepositoryId
  SourceCommitSha    = $boundBuild.SourceCommitSha
  RunId              = $runId
  FinalState         = $runState
  FinalResult        = $runResult
  RunUrl             = $runUrl
  ReportSha256       = [string]$receipt.Assessment.ReportSha256
  ArchiveBlob        = [string]$receipt.Publication.ArchiveBlob
  IngestedJunitTests = $testIngestion.IngestedTotalTests
  CompletedAt        = (Get-Date).ToString('o')
}

if ($PassThru) {
  return $result
}
