#Requires -Version 7.6
# Operator-side inspection of privately retained evidence. Never staged.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:scope = Import-Module "$PSScriptRoot/Maester.Scope300.psm1" -Scope Local -PassThru
Import-Module "$PSScriptRoot/PipelineValidation.Core.psm1" -Scope Local
$script:source = '6fd397199db3473f54d29a03f9e27a0e0fd77155'
$script:limit = 64MB

# Exact pairs of independently approved owner and capture digests only.
# No trusted native baseline or independent collector has been qualified.
function Get-BaselinePins { @{} }

function Get-BaselineHash([byte[]]$Bytes) {
  [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Assert-BaselineEqual($Value,$Expected) {
  if ($Expected -is [long] -or $Expected -is [int]) {
    if ($Value -isnot [long] -or $Value -ne $Expected) { throw 'baseline.number' }
  } elseif ($Value -isnot [string] -or $Expected -isnot [string] -or
      ![string]::Equals($Value,$Expected,[StringComparison]::Ordinal)) { throw 'baseline.identity' }
}

function Read-BaselineFile($Directory,$Name) {
  $item = Get-Item -LiteralPath (Join-Path $Directory $Name) -Force
  if ($item -isnot [IO.FileInfo] -or $item.Length -lt 1 -or $item.Length -gt $script:limit -or
      ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'baseline.file' }
  return ,([IO.File]::ReadAllBytes($item.FullName))
}

function Read-BaselineStream($Stream,[int]$MaxBytes) {
  $output = [IO.MemoryStream]::new()
  try {
    $buffer = [byte[]]::new(32768)
    while (($n = $Stream.Read($buffer,0,$buffer.Length)) -gt 0) {
      if ($output.Length + $n -gt $MaxBytes) { throw 'baseline.size' }
      $output.Write($buffer,0,$n)
    }
    if (!$output.Length) { throw 'baseline.empty' }
    return ,$output.ToArray()
  } finally { $output.Dispose(); $Stream.Dispose() }
}

function Read-BaselineGit($Repository,[string[]]$Arguments,[switch]$Bytes) {
  # Read only local objects. No checkout, smudge filters, replace objects,
  # worktree bytes, credential helpers or lazy fetch of missing objects.
  $program = (Get-Command git -CommandType Application | Select-Object -First 1).Source
  $info = [Diagnostics.ProcessStartInfo]::new($program)
  $info.WorkingDirectory = (Get-Item -LiteralPath $Repository).FullName
  $info.RedirectStandardOutput = $info.RedirectStandardError = $true
  foreach ($key in @($info.Environment.Keys)) {
    if ($key -like 'GIT_*') { $null = $info.Environment.Remove($key) }
  }
  $info.Environment['GIT_CONFIG_NOSYSTEM']='1'
  $info.Environment['GIT_CONFIG_GLOBAL']=if ($IsWindows) { 'NUL' } else { '/dev/null' }
  $info.Environment['GIT_NO_LAZY_FETCH']='1'
  $info.Environment['GIT_TERMINAL_PROMPT']='0'
  $info.Environment['GIT_ALLOW_PROTOCOL']=''
  foreach ($arg in @('--no-replace-objects','--no-optional-locks','--literal-pathspecs','-c','protocol.allow=never') + $Arguments) {
    $info.ArgumentList.Add($arg)
  }
  $process = [Diagnostics.Process]::Start($info)
  try {
    $errorDrain = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
    $raw = Read-BaselineStream $process.StandardOutput.BaseStream 4MB
    if (!$process.WaitForExit(15000) -or $process.ExitCode -ne 0) { throw 'baseline.git' }
    [void]$errorDrain.GetAwaiter().GetResult()
    if ($Bytes) { return ,$raw }
    [Text.UTF8Encoding]::new($false,$true).GetString($raw).TrimEnd([char]10,[char]13)
  } finally {
    if (!$process.HasExited) { $process.Kill($true) }
    $process.Dispose()
  }
}

function Get-BaselineRender($Plan) {
  $sourceRoot = Split-Path $PSScriptRoot -Parent
  $bytes = Read-BaselineGit $sourceRoot @('cat-file','blob',"$($script:source):pipelines/template-maester.yml") -Bytes
  $yaml = [Text.UTF8Encoding]::new($false,$true).GetString($bytes)
  if (!$Plan.schedule) { $yaml = [regex]::Replace($yaml,'(?ms)^schedules:\r?\n.*?(?=^pool:)','') }
  $values = @{
    SERVICE_CONNECTION=$Plan.connection; DEFAULT_BRANCH=$Plan.ref.Substring(11); SCHEDULE_CRON=$Plan.schedule
    INCLUDE_EXCHANGE=$Plan.exchange; INCLUDE_TEAMS=$Plan.teams; INCLUDE_AZURE=$Plan.azure; INCLUDE_WEB_APP=$false
    STORAGE_ACCOUNT_NAME=$Plan.storageName; STORAGE_ACCOUNT_RESOURCE_ID=$Plan.storageId; WEB_APP_NAME=''; WEB_APP_RESOURCE_GROUP=''
    TENANT_ID=$Plan.tenantId; SUBSCRIPTION_ID=$Plan.subscriptionId; CLIENT_ID=$Plan.clientId
    MAIL_RECIPIENT=''; FAIL_ON_TEST_FAILURES=$Plan.failOnFindings
  }
  foreach ($key in $values.Keys) {
    $value = $values[$key]
    if ($value -is [bool]) { $value=$value.ToString().ToLowerInvariant() }
    $yaml = $yaml.Replace("__$($key)__",$value)
  }
  return ,([Text.Encoding]::UTF8.GetBytes($yaml))
}

function Assert-BaselineSource($Plan,$Repository) {
  $paths = @($Plan.yaml,'scripts/Invoke-MaesterAzureDevOpsRun.ps1','scripts/Maester.AssessmentAuthorization.psm1',
    'scripts/Maester.CustomTests.psm1','scripts/Install-LockedModules.ps1','scripts/Maester.DriftInputs.psm1',
    'scripts/Maester.DriftRun.psm1','runtime-packages.lock.json')
  & $script:scope { param($files,$required) Assert-ScopeFields $files $required } $Plan.files $paths
  $commit = $Plan.commit
  Assert-BaselineEqual (Read-BaselineGit $Repository @('cat-file','-t',$commit)) 'commit'
  Assert-BaselineEqual (Read-BaselineGit $Repository @('rev-parse','--verify',"$commit^{tree}")) $Plan.tree
  $sourceRoot = Split-Path $PSScriptRoot -Parent
  foreach ($path in $paths) {
    $entry = Read-BaselineGit $Repository @('ls-tree',$commit,'--',$path)
    if ($entry -cnotmatch '\A100644 blob ([a-f0-9]{40})\t(.+)\z') { throw 'baseline.path' }
    Assert-BaselineEqual $Matches[2] $path
    $content = Read-BaselineGit $Repository @('cat-file','blob',$Matches[1]) -Bytes
    $hash = Get-BaselineHash $content
    Assert-BaselineEqual $Plan.files[$path] $hash
    $expected = if ($path -ceq $Plan.yaml) { Get-BaselineRender $Plan }
      else { Read-BaselineGit $sourceRoot @('cat-file','blob',"$($script:source):$path") -Bytes }
    Assert-BaselineEqual $hash (Get-BaselineHash $expected)
    if ($path -ceq 'runtime-packages.lock.json') {
      $pins = [Text.Encoding]::UTF8.GetString($content) | ConvertFrom-Json
      $maester = @($pins.packages | Where-Object name -CEQ Maester)
      if ($maester.Count -ne 1 -or $maester[0].version -cne '2.2.0' -or
          $maester[0].sha256 -ine '8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c') { throw 'baseline.lock' }
    }
  }
}

function Assert-BaselinePlan($Plan) {
  & $script:scope { param($p)
    Assert-ScopeFields $p @('kind','source','organizationId','projectId','repositoryId','ref','commit','tree','files','yaml',
      'definitionId','revision','definitionName','connection','endpointId','tenantId','clientId','subscriptionId','storageId',
      'storageName','exchange','teams','azure','schedule','failOnFindings','buildId','jobId','artifactId','testRunId',
      'reportSha256','archiveSha256','xmlSha256','archiveName','archiveETag','latestETag')
  } $Plan
  Assert-BaselineEqual $Plan.kind 'ado22.baseline.v1'
  Assert-BaselineEqual $Plan.source $script:source
  foreach ($key in 'organizationId','projectId','repositoryId','tenantId','clientId','subscriptionId','endpointId','jobId') {
    $id = [guid]::Empty
    if ($Plan[$key] -isnot [string] -or ![guid]::TryParseExact($Plan[$key],'D',[ref]$id) -or $id -eq [guid]::Empty) { throw 'baseline.guid' }
    Assert-BaselineEqual $Plan[$key] $id.ToString()
  }
  foreach ($key in 'definitionId','revision','buildId','artifactId','testRunId') {
    if ($Plan[$key] -isnot [long] -or $Plan[$key] -le 0 -or $Plan[$key] -gt [int]::MaxValue) { throw 'baseline.id' }
  }
  foreach ($key in 'azure','exchange','teams','failOnFindings') { if ($Plan[$key] -isnot [bool]) { throw 'baseline.flag' } }
  $patterns=@{
    ref='\Arefs/heads/[a-zA-Z0-9][A-Za-z0-9_./-]*\z'; commit='\A[0-9a-f]{40}\z'; tree='\A[0-9a-f]{40}\z'
    yaml='\A[A-Za-z0-9][A-Za-z0-9_./-]*\.ya?ml\z'; connection='\A[A-Za-z0-9][A-Za-z0-9 ._-]*\z'
    definitionName='\A[A-Za-z0-9][A-Za-z0-9 ._-]*\z'; storageName='\A[a-z0-9]{3,24}\z'
    schedule='\A[0-9 ,*/-]{0,100}\z'; archiveName='\Amaester-report-[0-9]{8}-[0-9]{6}\.html\.gz\z'
    archiveETag='\A"0x[0-9A-Fa-f]+"\z'; latestETag='\A"0x[0-9A-Fa-f]+"\z'
  }
  foreach ($key in $patterns.Keys) {
    if ($Plan[$key] -isnot [string] -or $Plan[$key] -cnotmatch $patterns[$key]) { throw 'baseline.format' }
  }
  if ($Plan.ref -match '\.\.|//|/\.|\.(?:lock)?(?:/|$)|/$' -or $Plan.yaml -match '\.\.|//|/\.' -or
      $Plan.storageId -isnot [string] -or $Plan.storageId -cnotmatch "\A/subscriptions/$($Plan.subscriptionId)/resourceGroups/[A-Za-z0-9_.()-]+(?<!\.)/providers/Microsoft\.Storage/storageAccounts/$($Plan.storageName)\z") {
    throw 'baseline.binding'
  }
}

# Normalized evidence from the independent collector. Refuse incomplete
# inventories, implicit array projection, extra results or paging markers.
function Assert-CaptureFields($Record,[string]$Fields) {
  if ($null -eq $Record -or $Record.GetType() -ne [System.Management.Automation.PSCustomObject]) { throw 'baseline.shape' }
  $keys = $Fields.Split(' ')
  if (@($Record.PSObject.Properties).Count -ne $keys.Count) { throw 'baseline.fields' }
  foreach ($key in $keys) {
    if ([array]::IndexOf([object[]]$Record.PSObject.Properties.Name,$key) -lt 0) { throw 'baseline.fields' }
  }
}

function Assert-CaptureShape($c) {
  Assert-CaptureFields $c.project 'id visibility'
  Assert-CaptureFields $c.repository 'id project ref commitId treeId'
  Assert-CaptureFields $c.definition 'id revision name project process repository variables variableGroups'
  Assert-CaptureFields $c.definition.process 'type yamlFilename'
  Assert-CaptureFields $c.definition.repository 'id type defaultBranch'
  Assert-CaptureFields $c.build 'id project definition repository sourceBranch sourceVersion status result maesterVersion endpointId tenantId clientId subscriptionId custom drift overrides'
  foreach ($value in $c.repository.project,$c.definition.project,$c.build.project) {
    Assert-CaptureFields $value 'id visibility'
    Assert-BaselineEqual $value.visibility 'private'
  }
  Assert-CaptureFields $c.build.definition 'id revision'
  Assert-CaptureFields $c.build.repository 'id type'
  Assert-CaptureFields $c.timeline 'buildId complete records'
  Assert-CaptureFields $c.artifacts 'buildId taskId complete count value'
  Assert-CaptureFields $c.ingestion 'buildId taskId complete count value'
  foreach ($blob in $c.latest,$c.archive) {
    Assert-CaptureFields $blob 'buildId artifactId accountId status private sha256 uri etag ifMatch'
  }
}

function Assert-BaselineBuild($p,$c) {
  Assert-CaptureShape $c
  Assert-BaselineEqual $c.kind 'ado22.capture.v1'
  Assert-BaselineEqual $c.organizationId $p.organizationId
  Assert-BaselineEqual $c.project.id $p.projectId
  Assert-BaselineEqual $c.project.visibility 'private'
  Assert-BaselineEqual $c.repository.id $p.repositoryId
  Assert-BaselineEqual $c.repository.project.id $p.projectId
  Assert-BaselineEqual $c.repository.ref $p.ref
  Assert-BaselineEqual $c.repository.commitId $p.commit
  Assert-BaselineEqual $c.repository.treeId $p.tree
  $d = $c.definition
  Assert-MaesterPipelineDefinition $d $p.definitionId $p.definitionName $p.projectId $p.repositoryId "/$($p.yaml)" $p.ref
  Assert-BaselineEqual $d.id $p.definitionId
  Assert-BaselineEqual $d.revision $p.revision
  Assert-BaselineEqual $d.name $p.definitionName
  Assert-BaselineEqual $d.process.type 2
  Assert-BaselineEqual $d.project.id $p.projectId
  Assert-BaselineEqual $d.repository.id $p.repositoryId
  if ($null -eq $d.variables -or $d.variables.GetType() -ne [System.Management.Automation.PSCustomObject] -or
      @($d.variables.PSObject.Properties).Count -ne 0 -or $d.variableGroups -isnot [array] -or $d.variableGroups.Count) { throw 'baseline.definitionOverrides' }
  $build = $c.build
  Assert-BaselineEqual $build.id $p.buildId
  Assert-BaselineEqual $build.project.id $p.projectId
  Assert-BaselineEqual $build.definition.id $p.definitionId
  Assert-BaselineEqual $build.definition.revision $p.revision
  Assert-BaselineEqual $build.repository.id $p.repositoryId
  Assert-BaselineEqual $build.repository.type 'TfsGit'
  Assert-BaselineEqual $build.sourceBranch $p.ref
  Assert-BaselineEqual $build.sourceVersion $p.commit
  Assert-BaselineEqual $build.status 'completed'
  Assert-BaselineEqual $build.result 'succeeded'
  Assert-BaselineEqual $build.maesterVersion '2.2.0'
  Assert-BaselineEqual $build.endpointId $p.endpointId
  foreach ($name in 'tenantId','clientId','subscriptionId') { Assert-BaselineEqual $build.$name $p[$name] }
  foreach ($name in 'custom','drift','overrides') {
    if ($build.$name -isnot [bool] -or $build.$name) { throw 'baseline.profile' }
  }

  # Require the exact successful job and all three publication tasks on the
  # same attempt. Both publishers can run even after a failed assessment.
  Assert-BaselineEqual $c.timeline.buildId $p.buildId
  $records = $c.timeline.records
  if ($records -isnot [array] -or !$records.Count -or $c.timeline.complete -isnot [bool] -or !$c.timeline.complete) { throw 'baseline.timeline' }
  $ids = [Collections.Generic.HashSet[guid]]::new()
  foreach ($r in $records) {
    if ($r.type -ceq 'Job') { Assert-CaptureFields $r 'type name id attempt state result' }
    elseif ($r.type -ceq 'Task') {
      Assert-CaptureFields $r 'type name id parentId order attempt state result'
      Assert-BaselineEqual $r.parentId $p.jobId
    } else { throw 'baseline.timelineType' }
    if ($r.id -isnot [string] -or [guid]$r.id -eq [guid]::Empty -or !$ids.Add([guid]$r.id)) { throw 'baseline.taskId' }
    Assert-BaselineEqual $r.state 'completed'
    Assert-BaselineEqual $r.result 'succeeded'
    Assert-BaselineEqual $r.attempt 1
  }
  $jobs = @($records | Where-Object type -IEQ Job)
  if ($jobs.Count -ne 1 -or $jobs[0].name -cnotin 'MaesterRun','Maester Run') { throw 'baseline.job' }
  Assert-BaselineEqual $jobs[0].id $p.jobId
  $order = 0
  foreach ($name in 'Run Maester','Publish Maester Html Report','Publish Pester Test Results') {
    $tasks = @($records | Where-Object { $_.type -ieq 'Task' -and $_.name -ieq $name })
    if ($tasks.Count -ne 1 -or $tasks[0].order -isnot [long] -or $tasks[0].order -le $order) { throw 'baseline.publisher' }
    $task = $tasks[0]
    Assert-BaselineEqual $task.name $name
    Assert-BaselineEqual $task.parentId $p.jobId
    $order = $task.order
    if ($name -ceq 'Publish Maester Html Report') { Assert-BaselineEqual $c.artifacts.taskId $task.id }
    if ($name -ceq 'Publish Pester Test Results') { Assert-BaselineEqual $c.ingestion.taskId $task.id }
  }
  foreach ($list in $c.artifacts,$c.ingestion) {
    Assert-BaselineEqual $list.buildId $p.buildId
    Assert-BaselineEqual $list.count 1
    if ($list.value -isnot [array] -or $list.value.Count -ne 1 -or $list.complete -isnot [bool] -or !$list.complete) { throw 'baseline.inventory' }
  }
  $artifact = $c.artifacts.value[0]
  Assert-CaptureFields $artifact 'id name resource zipSha256'
  Assert-CaptureFields $artifact.resource 'type'
  Assert-BaselineEqual $artifact.id $p.artifactId
  Assert-BaselineEqual $artifact.name 'TestResults'
  Assert-BaselineEqual $artifact.resource.type 'PipelineArtifact'
  $run = $c.ingestion.value[0]
  $fields = 'id build state totalTests passedTests failedTests otherTests xmlSha256'
  if ($null -ne $run.PSObject.Properties['assessment']) {
    $fields += ' assessment'
    $assessment = $run.assessment
    Assert-CaptureFields $assessment 'taskId xmlSha256 errorCount pesterExitCode failedCount assertions'
    $runner = $records | Where-Object { $_.type -ceq 'Task' -and $_.name -ceq 'Run Maester' }
    Assert-BaselineEqual $assessment.taskId $runner.id
    Assert-BaselineEqual $assessment.xmlSha256 $p.xmlSha256
    Assert-BaselineEqual $assessment.errorCount 0
  }
  Assert-CaptureFields $run $fields
  Assert-CaptureFields $run.build 'id'
  Assert-BaselineEqual $run.id $p.testRunId
  Assert-BaselineEqual $run.build.id $p.buildId
  Assert-BaselineEqual $run.state 'Completed'
  Assert-BaselineEqual $run.xmlSha256 $p.xmlSha256
}

# The pinned runner counts assertions for Pester reconciliation, but only
# Maester Failed rows trigger FailOnTestFailures. NUnit cannot distinguish
# those rows from Investigate assertions. Never infer a classification.
function Assert-BaselineAssertions($Run,$Cases,[bool]$FailOnFindings) {
  $failed = @($Cases | Where-Object { $_.GetAttribute('result') -ceq 'Failure' })
  if ($null -eq $Run.PSObject.Properties['assessment']) {
    if ($failed.Count) { throw 'baseline.assertionEvidence' }
    return
  }
  $assessment = $Run.assessment
  Assert-BaselineEqual $assessment.pesterExitCode $failed.Count
  $assertions = $assessment.assertions
  if ($assertions -isnot [array] -or $assertions.Count -ne $failed.Count) { throw 'baseline.assertionEvidence' }
  $names = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
  foreach ($case in $Cases) {
    $name = $case.GetAttribute('name')
    if (!$names.ContainsKey($name)) { $names[$name] = 0 }
    $names[$name]++
  }
  $pending = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($case in $failed) {
    $name = $case.GetAttribute('name')
    if ([string]::IsNullOrWhiteSpace($name) -or $names[$name] -ne 1 -or !$pending.Add($name)) { throw 'baseline.ambiguousCase' }
  }
  $findings = 0
  foreach ($row in $assertions) {
    Assert-CaptureFields $row 'caseName result errorId'
    if ($row.caseName -isnot [string] -or !$pending.Remove($row.caseName)) { throw 'baseline.assertionCase' }
    Assert-BaselineEqual $row.errorId 'PesterAssertionFailed'
    if ($row.result -isnot [string] -or $row.result -cnotin 'Failed','Investigate') { throw 'baseline.assertionResult' }
    if ($row.result -ceq 'Failed') { $findings++ }
  }
  Assert-BaselineEqual $assessment.failedCount $findings
  if ($FailOnFindings -and $findings) { throw 'baseline.findingsPolicy' }
}

function Assert-BaselineNUnit([byte[]]$Bytes,$Run,[Parameter(Mandatory)][bool]$FailOnFindings) {
  $settings = [Xml.XmlReaderSettings]::new()
  $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
  $settings.XmlResolver = $null
  $reader = [Xml.XmlReader]::Create([IO.MemoryStream]::new($Bytes),$settings)
  try {
    $doc = [Xml.XmlDocument]::new()
    $doc.XmlResolver = $null
    $doc.Load($reader)
  } finally { $reader.Dispose() }
  $root = $doc.DocumentElement
  $tests = @($doc.SelectNodes('/test-results//test-case'))
  # NUnitXml has name="Pester". The XML adapter exposes that attribute as
  # .Name, so read the element identity from the underlying XML node.
  if ($root.PSBase.NamespaceURI -or $root.PSBase.LocalName -cne 'test-results' -or !$tests.Count -or $root.GetAttribute('errors') -cne '0' -or
      $root.GetAttribute('total') -cne [string]$tests.Count) { throw 'baseline.nunit' }
  $passed = 0; $failed = 0
  foreach ($case in $tests) {
    $result = $case.GetAttribute('result')
    if ($result -ceq 'Success') { $passed++ }
    elseif ($result -ceq 'Failure') {
      if (($case.HasAttribute('executed') -and $case.GetAttribute('executed') -ine 'true') -or
          ($case.HasAttribute('success') -and $case.GetAttribute('success') -ine 'false')) { throw 'baseline.nunitOutcome' }
      $failed++
    }
    elseif ($result -cnotin 'Ignored','Inconclusive','Skipped') { throw 'baseline.nunitOutcome' }
  }
  if ($passed + $failed -eq 0 -or $root.GetAttribute('failures') -cne [string]$failed) { throw 'baseline.nunitTotals' }
  Assert-BaselineEqual $Run.totalTests $tests.Count
  Assert-BaselineEqual $Run.passedTests $passed
  Assert-BaselineEqual $Run.failedTests $failed
  Assert-BaselineEqual $Run.otherTests ($tests.Count - $passed - $failed)
  Assert-BaselineAssertions $Run $tests $FailOnFindings
}

function Assert-BaselineReports($p,$c,$Directory) {
  $zipBytes = Read-BaselineFile $Directory 'TestResults.zip'
  Assert-BaselineEqual $c.artifacts.value[0].zipSha256 (Get-BaselineHash $zipBytes)
  $zip = [IO.Compression.ZipArchive]::new([IO.MemoryStream]::new($zipBytes))
  $found = @{}
  $wanted = @('assessment.html','latest.html','test-results.xml',$p.archiveName)
  try {
    foreach ($entry in $zip.Entries) {
      $name = $entry.FullName
      if ($name -match '[/\\]|[\x00-\x1f]' -or $found.ContainsKey($name) -or
          ($name -like '*.gz' -and $name -cne $p.archiveName)) { throw 'baseline.ambiguousArtifact' }
      $found[$name] = $true
      if ($name -notin $wanted) { continue }
      if ($name -cnotin $wanted) { throw 'baseline.artifactCase' }
      $bytes = Read-BaselineStream $entry.Open() $script:limit
      $digest = Get-BaselineHash $bytes
      if ($name -ceq 'test-results.xml') {
        Assert-BaselineEqual $p.xmlSha256 $digest
        Assert-BaselineNUnit $bytes $c.ingestion.value[0] $p.failOnFindings
      } elseif ($name -ceq $p.archiveName) {
        Assert-BaselineEqual $p.archiveSha256 $digest
      } else { Assert-BaselineEqual $p.reportSha256 $digest }
    }
    foreach ($name in $wanted) { if (!$found.ContainsKey($name)) { throw 'baseline.missingFile' } }
  } finally { $zip.Dispose() }

  # The 2.2 gzip key contains no build ID. Require the identical compressed
  # bytes from that build's artifact and an independent exact-version capture.
  foreach ($slot in 'archive','latest') {
    $blob = $c.$slot
    Assert-BaselineEqual $blob.buildId $p.buildId
    Assert-BaselineEqual $blob.artifactId $p.artifactId
    Assert-BaselineEqual $blob.accountId $p.storageId
    Assert-BaselineEqual $blob.status 200
    Assert-BaselineEqual $blob.etag $p["$($slot)ETag"]
    Assert-BaselineEqual $blob.ifMatch $blob.etag
    $key = if ($slot -ceq 'archive') { $p.archiveName } else { 'latest.html' }
    Assert-BaselineEqual $blob.uri "https://$($p.storageName).blob.core.windows.net/$slot/$key"
    $hash = if ($slot -ceq 'archive') { $p.archiveSha256 } else { $p.reportSha256 }
    Assert-BaselineEqual $blob.sha256 $hash
    if ($blob.private -isnot [bool] -or !$blob.private) { throw 'baseline.privacy' }
  }
  $prior = Read-BaselineFile $Directory 'prior.html'
  $archive = Read-BaselineFile $Directory 'archive.gz'
  Assert-BaselineEqual (Get-BaselineHash $prior) $p.reportSha256
  Assert-BaselineEqual (Get-BaselineHash $archive) $p.archiveSha256
  $gzip = [IO.Compression.GZipStream]::new([IO.MemoryStream]::new($archive),[IO.Compression.CompressionMode]::Decompress)
  $expanded = Read-BaselineStream $gzip $prior.Length
  if (![Linq.Enumerable]::SequenceEqual[byte]($prior,$expanded)) { throw 'baseline.decompressedReport' }
}

function Test-Maester22RollbackBaseline {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$PacketDirectory,[Parameter(Mandatory)][string]$GeneratedRepository)
  try {
    $pins = Get-BaselinePins
    if (!$pins.Count) { throw 'baseline.noApprovedCapture' }
    $owner = Read-BaselineFile $PacketDirectory 'approval.json'
    $approvalHash = Get-BaselineHash $owner
    $capture = Read-BaselineFile $PacketDirectory 'capture.json'
    $captureHash = Get-BaselineHash $capture
    Assert-BaselineEqual $pins[$approvalHash] $captureHash
    $plan = & $script:scope { param($raw) Read-ScopeJson $raw } $owner
    Assert-BaselinePlan $plan
    $raw = & $script:scope { param($raw) Read-ScopeJson $raw } $capture
    & $script:scope { param($record)
      Assert-ScopeFields $record @('kind','approvalSha256','organizationId','project','repository','definition','build','timeline','artifacts','ingestion','archive','latest')
    } $raw
    $observed = [Text.Encoding]::UTF8.GetString($capture) | ConvertFrom-Json -DateKind String
    Assert-BaselineEqual $observed.approvalSha256 $approvalHash
    Assert-BaselineBuild $plan $observed
    Assert-BaselineSource $plan $GeneratedRepository
    Assert-BaselineReports $plan $observed $PacketDirectory
    [pscustomobject]@{
      state='OfflineBaselineVerified'; nativeRollback='Held'; approvalSha256=$approvalHash; captureSha256=$captureHash
      buildId=$plan.buildId; artifactId=$plan.artifactId; testRunId=$plan.testRunId
      commit=$plan.commit; tree=$plan.tree; reportSha256=$plan.reportSha256; archiveSha256=$plan.archiveSha256
    }
  } catch {
    $reason = $_.Exception.Message
    if ($reason -cnotmatch '\Abaseline\.[a-zA-Z]+\z') { $reason = 'baseline.unverified' }
    throw $reason
  }
}
Export-ModuleMember -Function Test-Maester22RollbackBaseline
