#Requires -Version 7.4
Set-StrictMode -Version Latest

function Get-RecordProperty {
  param($Record, [string]$Name)
  if ($null -eq $Record) { return $null }
  $property = $Record.PSObject.Properties | Where-Object Name -EQ $Name | Select-Object -First 1
  if ($property) { return $property.Value }
  return $null
}

function Get-BytesSha256Hex {
  param([Parameter(Mandatory)][byte[]]$Bytes)
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function Expand-GzipBytes {
  param([Parameter(Mandatory)][byte[]]$CompressedBytes)

  $inputStream = [System.IO.MemoryStream]::new($CompressedBytes, $false)
  $gzipStream = [System.IO.Compression.GzipStream]::new($inputStream, [System.IO.Compression.CompressionMode]::Decompress)
  $outputStream = [System.IO.MemoryStream]::new()
  try {
    $gzipStream.CopyTo($outputStream)
    return ,$outputStream.ToArray()
  }
  finally {
    $outputStream.Dispose()
    $gzipStream.Dispose()
    $inputStream.Dispose()
  }
}

function Assert-PipelineBuildBinding {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Build,
    [Parameter(Mandatory)][string]$ExpectedRunId,
    [Parameter(Mandatory)][string]$ExpectedPipelineId,
    [string]$ExpectedRepositoryId = '',
    [string]$ExpectedCommitSha = '',
    [string]$ExpectedBranch = ''
  )

  $actualRunId = [string](Get-RecordProperty $Build 'id')
  $definition = Get-RecordProperty $Build 'definition'
  $actualDefId = [string](Get-RecordProperty $definition 'id')
  $repo = Get-RecordProperty $Build 'repository'
  $actualRepoId = [string](Get-RecordProperty $repo 'id')
  $actualCommit = [string](Get-RecordProperty $Build 'sourceVersion')
  $actualBranch = [string](Get-RecordProperty $Build 'sourceBranch')

  if ($actualRunId -cne $ExpectedRunId) {
    throw "validation.buildIdMismatch: Expected build '$ExpectedRunId', got '$actualRunId'."
  }
  if ($actualDefId -cne $ExpectedPipelineId) {
    throw "validation.pipelineIdMismatch: Expected pipeline definition '$ExpectedPipelineId', got '$actualDefId'."
  }
  if (-not [string]::IsNullOrWhiteSpace($ExpectedRepositoryId) -and $actualRepoId -ine $ExpectedRepositoryId) {
    throw "validation.repositoryMismatch: Expected repository '$ExpectedRepositoryId', got '$actualRepoId'."
  }
  if (-not [string]::IsNullOrWhiteSpace($ExpectedCommitSha)) {
    if ($actualCommit -notmatch '^[0-9a-fA-F]{40}$' -or $actualCommit -ine $ExpectedCommitSha) {
      throw "validation.commitMismatch: Expected commit '$ExpectedCommitSha', got '$actualCommit'."
    }
  }
  if (-not [string]::IsNullOrWhiteSpace($ExpectedBranch)) {
    $expectedRef = if ($ExpectedBranch.StartsWith('refs/')) { $ExpectedBranch } else { "refs/heads/$ExpectedBranch" }
    if ($actualBranch -cne $expectedRef) {
      throw "validation.branchMismatch: Expected source branch '$expectedRef', got '$actualBranch'."
    }
  }

  return [pscustomobject]@{
    BuildId         = $actualRunId
    PipelineId      = $actualDefId
    RepositoryId    = $actualRepoId
    SourceCommitSha = $actualCommit.ToLowerInvariant()
    SourceBranch    = $actualBranch
  }
}

function Assert-PipelineDefinitionBinding {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Definition,
    [Parameter(Mandatory)][string]$ExpectedPipelineId,
    [string]$ExpectedRepositoryId = '',
    [string]$ExpectedYamlPath = ''
  )

  $actualId = [string](Get-RecordProperty $Definition 'id')
  if ($actualId -cne $ExpectedPipelineId) {
    throw "validation.definitionIdMismatch: Expected pipeline '$ExpectedPipelineId', got '$actualId'."
  }

  $config = Get-RecordProperty $Definition 'configuration'
  $configType = [string](Get-RecordProperty $config 'type')
  $actualPath = [string](Get-RecordProperty $config 'path')
  $repoObj = Get-RecordProperty $config 'repository'
  $repoType = [string](Get-RecordProperty $repoObj 'type')
  $actualRepoId = [string](Get-RecordProperty $repoObj 'id')

  if ($configType -ine 'yaml' -or $repoType -ine 'azureReposGit') {
    throw "validation.definitionTypeMismatch: Expected yaml/azureReposGit pipeline, got '$configType/$repoType'."
  }
  if (-not [string]::IsNullOrWhiteSpace($ExpectedRepositoryId) -and $actualRepoId -ine $ExpectedRepositoryId) {
    throw "validation.definitionRepositoryMismatch: Expected repository '$ExpectedRepositoryId', got '$actualRepoId'."
  }
  if (-not [string]::IsNullOrWhiteSpace($ExpectedYamlPath)) {
    $normExpected = '/' + $ExpectedYamlPath.Trim().TrimStart('/')
    $normActual = '/' + $actualPath.Trim().TrimStart('/')
    if ($normActual -cne $normExpected) {
      throw "validation.definitionYamlPathMismatch: Expected YAML path '$normExpected', got '$normActual'."
    }
  }

  return $true
}

function Assert-BuildTestRunIngestion {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$TestRuns,
    [Parameter(Mandatory)][int]$ExpectedTotalTests,
    [Parameter(Mandatory)][int]$ExpectedFailedTests
  )

  $completedRuns = @($TestRuns | Where-Object {
      $null -ne $_ -and [string](Get-RecordProperty $_ 'state') -ieq 'Completed'
    })
  if ($completedRuns.Count -lt 1) {
    throw 'validation.junitNotIngested: No completed Azure DevOps test run was attached to the build.'
  }

  $totalIngested = 0
  $totalFailed = 0
  foreach ($run in $completedRuns) {
    $runTotal = Get-RecordProperty $run 'totalTests'
    $runFailed = Get-RecordProperty $run 'unanalyzedTests'
    if ($null -ne $runTotal) { $totalIngested += [int]$runTotal }
    if ($null -ne $runFailed) { $totalFailed += [int]$runFailed }
  }

  if ($totalIngested -ne $ExpectedTotalTests) {
    throw "validation.junitCountMismatch: Azure DevOps ingested $totalIngested test(s), expected $ExpectedTotalTests from the verified receipt."
  }
  if ($ExpectedFailedTests -gt 0 -and $totalFailed -lt $ExpectedFailedTests) {
    throw "validation.junitFailureCountMismatch: Azure DevOps ingested $totalFailed failed test(s), expected at least $ExpectedFailedTests."
  }

  return [pscustomobject]@{
    CompletedTestRunCount = $completedRuns.Count
    IngestedTotalTests    = $totalIngested
    IngestedFailedTests   = $totalFailed
  }
}

function Assert-StagedArtifactContents {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$ArtifactDirectory,
    [Parameter(Mandatory)][Collections.IDictionary]$Receipt
  )

  $archiveBlobName = [string]$Receipt.Publication.ArchiveBlob
  $expectedFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($name in @('assessment-evidence.json', 'assessment.html', 'latest.html', 'assessment.json', 'test-results.xml', $archiveBlobName)) {
    if (-not [string]::IsNullOrWhiteSpace($name)) {
      $null = $expectedFiles.Add($name)
    }
  }

  $actualFiles = @(Get-ChildItem -LiteralPath $ArtifactDirectory -Recurse -File)
  if ($actualFiles.Count -ne $expectedFiles.Count) {
    $found = ($actualFiles | ForEach-Object { $_.Name }) -join ', '
    throw "validation.artifactFileSetMismatch: Expected $($expectedFiles.Count) staged artifact files, found $($actualFiles.Count) ($found)."
  }

  $fileMap = @{}
  foreach ($file in $actualFiles) {
    $rel = [IO.Path]::GetRelativePath($ArtifactDirectory, $file.FullName).Replace('\', '/')
    if (-not $expectedFiles.Contains($rel)) {
      throw "validation.unexpectedArtifactFile: Artifact contained unaccepted file '$rel'."
    }
    $fileMap[$rel] = $file.FullName
  }

  $reportSha = [string]$Receipt.Assessment.ReportSha256
  $jsonSha = [string]$Receipt.Assessment.JsonSha256
  $junitSha = [string]$Receipt.Assessment.JunitSha256
  $gzipSha = [string]$Receipt.Assessment.ArchiveGzipSha256

  foreach ($htmlName in @('assessment.html', 'latest.html')) {
    $actualHtmlSha = Get-BytesSha256Hex -Bytes ([IO.File]::ReadAllBytes($fileMap[$htmlName]))
    if ($actualHtmlSha -cne $reportSha) {
      throw "validation.artifactHashMismatch: '$htmlName' SHA-256 '$actualHtmlSha' disagreed with receipt '$reportSha'."
    }
  }
  $actualJsonSha = Get-BytesSha256Hex -Bytes ([IO.File]::ReadAllBytes($fileMap['assessment.json']))
  if ($actualJsonSha -cne $jsonSha) {
    throw "validation.artifactHashMismatch: 'assessment.json' SHA-256 '$actualJsonSha' disagreed with receipt '$jsonSha'."
  }
  $actualJunitSha = Get-BytesSha256Hex -Bytes ([IO.File]::ReadAllBytes($fileMap['test-results.xml']))
  if ($actualJunitSha -cne $junitSha) {
    throw "validation.artifactHashMismatch: 'test-results.xml' SHA-256 '$actualJunitSha' disagreed with receipt '$junitSha'."
  }
  $gzipBytes = [IO.File]::ReadAllBytes($fileMap[$archiveBlobName])
  $actualGzipSha = Get-BytesSha256Hex -Bytes $gzipBytes
  if ($actualGzipSha -cne $gzipSha) {
    throw "validation.artifactHashMismatch: '$archiveBlobName' SHA-256 '$actualGzipSha' disagreed with receipt '$gzipSha'."
  }
  $decompressedSha = Get-BytesSha256Hex -Bytes (Expand-GzipBytes -CompressedBytes $gzipBytes)
  if ($decompressedSha -cne $reportSha) {
    throw "validation.artifactGzipContentMismatch: Decompressed '$archiveBlobName' SHA-256 '$decompressedSha' disagreed with receipt '$reportSha'."
  }

  return $true
}

function Test-ExpectedMaesterFinding {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Organization,
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$RunId,
    [AllowNull()][Nullable[int]]$ExpectedFailedCount = $null
  )

  # A failed build is acceptable only when the Maester runner is its sole
  # failed task and both result publishers succeed. Never infer this from a
  # marker in an unrelated build log.
  $buildUri = "https://dev.azure.com/$Organization/$Project/_apis/build/builds/$RunId"
  $timeline = Invoke-ADOPSRestMethod -Method GET -Uri "$buildUri/timeline?api-version=7.1"
  $records = @(Get-RecordProperty $timeline 'records')
  if ($records.Count -eq 0 -or $null -eq $records[0]) { return $false }

  $requiredNames = @('Run Maester', 'Publish Maester Html Report', 'Publish Pester Test Results')
  $tasks = @($records | Where-Object { (Get-RecordProperty $_ 'type') -eq 'Task' })
  $jobs = @($records | Where-Object { (Get-RecordProperty $_ 'type') -eq 'Job' })
  if ($jobs.Count -ne 1 -or (Get-RecordProperty $jobs[0] 'name') -notin @('MaesterRun', 'Maester Run')) { return $false }
  foreach ($name in $requiredNames) {
    if (@($tasks | Where-Object { (Get-RecordProperty $_ 'name') -eq $name }).Count -ne 1) { return $false }
  }

  foreach ($record in $records) {
    $result = [string](Get-RecordProperty $record 'result')
    $state = [string](Get-RecordProperty $record 'state')
    if ($state -ne 'completed' -or $result -in @('canceled', 'abandoned', 'skipped', 'succeededWithIssues')) { return $false }
    if ($result -eq 'failed' -and (Get-RecordProperty $record 'type') -eq 'Task' -and
      (Get-RecordProperty $record 'name') -ne 'Run Maester') { return $false }
    if ($result -notin @('succeeded', 'failed')) { return $false }
  }

  $runner = @($tasks | Where-Object { (Get-RecordProperty $_ 'name') -eq 'Run Maester' })[0]
  $htmlPublisher = @($tasks | Where-Object { (Get-RecordProperty $_ 'name') -eq 'Publish Maester Html Report' })[0]
  $testPublisher = @($tasks | Where-Object { (Get-RecordProperty $_ 'name') -eq 'Publish Pester Test Results' })[0]
  if ((Get-RecordProperty $htmlPublisher 'result') -ne 'succeeded') { return $false }
  if ((Get-RecordProperty $testPublisher 'result') -ne 'succeeded') { return $false }
  if ((Get-RecordProperty $runner 'result') -ne 'failed') { return $false }

  $artifacts = Invoke-ADOPSRestMethod -Method GET -Uri "$buildUri/artifacts?api-version=7.1"
  if (@((Get-RecordProperty $artifacts 'value') | Where-Object { (Get-RecordProperty $_ 'name') -eq 'TestResults' }).Count -ne 1) { return $false }

  $log = Get-RecordProperty $runner 'log'
  $logUrl = [string](Get-RecordProperty $log 'url')
  if ([string]::IsNullOrWhiteSpace($logUrl)) { return $false }
  $runnerLog = [string](Invoke-ADOPSRestMethod -Method GET -Uri $logUrl)
  if ($runnerLog -notmatch 'AZD_MAESTER_RESULT=FINDINGS;FAILED=([1-9][0-9]*)') {
    return $false
  }
  if ($null -ne $ExpectedFailedCount -and ([int]$Matches[1]) -ne $ExpectedFailedCount) {
    return $false
  }
  return $true
}

Export-ModuleMember -Function Get-BytesSha256Hex, Expand-GzipBytes, Assert-PipelineBuildBinding, Assert-PipelineDefinitionBinding, Assert-BuildTestRunIngestion, Assert-StagedArtifactContents, Test-ExpectedMaesterFinding
