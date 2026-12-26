#Requires -Version 7.6
BeforeAll {
  $root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
  Import-Module "$root/scripts/Maester.RollbackBaseline.psm1" -Force
  $source='6fd397199db3473f54d29a03f9e27a0e0fd77155'
  $engine=(New-Item -ItemType Directory (Join-Path $TestDrive 'engine')).FullName
  & (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -File "$PSScriptRoot/New-PesterEvidence.ps1" -Directory $engine
  if ($LASTEXITCODE) { throw 'Locked Pester evidence generation failed.' }
  $generated=Join-Path $TestDrive generated
  $reference=Join-Path $TestDrive 'reference.zip'
  $paths=@('scripts/Invoke-MaesterAzureDevOpsRun.ps1','scripts/Maester.AssessmentAuthorization.psm1',
    'scripts/Maester.CustomTests.psm1','scripts/Install-LockedModules.ps1','scripts/Maester.DriftInputs.psm1',
    'scripts/Maester.DriftRun.psm1','runtime-packages.lock.json')
  & git -C $root archive --format=zip -o $reference $source -- @paths pipelines/template-maester.yml
  if ($LASTEXITCODE) { throw 'Full reviewed source history required.' }
  [IO.Compression.ZipFile]::ExtractToDirectory($reference,$generated)
  $tenant='11111111-1111-4111-8111-111111111111'
  $client='22222222-2222-4222-8222-222222222222'
  $subscription='33333333-3333-4333-8333-333333333333'
  $storage="/subscriptions/$subscription/resourceGroups/rg-test/providers/Microsoft.Storage/storageAccounts/privatefixture"
  $mapping=@{SERVICE_CONNECTION='selected';DEFAULT_BRANCH='main';SCHEDULE_CRON='0 0 * * *';INCLUDE_EXCHANGE='false'
    INCLUDE_AZURE='false';INCLUDE_TEAMS='false';INCLUDE_WEB_APP='false';STORAGE_ACCOUNT_NAME='privatefixture'
    STORAGE_ACCOUNT_RESOURCE_ID=$storage;WEB_APP_NAME='';WEB_APP_RESOURCE_GROUP='';TENANT_ID=$tenant;SUBSCRIPTION_ID=$subscription
    CLIENT_ID=$client;MAIL_RECIPIENT='';FAIL_ON_TEST_FAILURES='false'}
  $yaml=Get-Content "$generated/pipelines/template-maester.yml" -Raw
  foreach ($key in $mapping.Keys) { $yaml=$yaml.Replace("__$($key)__",$mapping[$key]) }
  [IO.File]::WriteAllText("$generated/azure-pipelines.yml",$yaml)
  $paths+='azure-pipelines.yml'
  $files=@{}
  foreach ($path in $paths) { $files[$path]=(Get-FileHash "$generated/$path").Hash.ToLowerInvariant() }
  function Save-Generated {
    & git -C $generated -c core.autocrlf=false add -- @paths
    & git -C $generated -c user.name=fixture -c user.email=fixture@local commit -q -m fixture
    if ($LASTEXITCODE) { throw 'Fixture commit failed.' }
    @{commit=(& git -C $generated rev-parse HEAD);tree=(& git -C $generated rev-parse 'HEAD^{tree}')}
  }
  & git init -q -b main $generated
  $strictYaml=$yaml.Replace("FailOnTestFailures: 'false'","FailOnTestFailures: 'true'")
  [IO.File]::WriteAllText("$generated/azure-pipelines.yml",$strictYaml)
  $strictPolicy=Save-Generated
  $strictHash=(Get-FileHash "$generated/azure-pipelines.yml").Hash.ToLowerInvariant()
  [IO.File]::WriteAllText("$generated/azure-pipelines.yml",$yaml)
  $approved=Save-Generated
  # A later commit is deliberately present. Follow the approved object only.
  Add-Content "$generated/scripts/Invoke-MaesterAzureDevOpsRun.ps1" 'changed'
  $later=Save-Generated
  $laterHash=(Get-FileHash "$generated/scripts/Invoke-MaesterAzureDevOpsRun.ps1").Hash.ToLowerInvariant()
  function Get-Hash([byte[]]$Bytes) { [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes)) }
  function Compress-Sample([byte[]]$Bytes) {
    $memory=[IO.MemoryStream]::new()
    $gzip=[IO.Compression.GZipStream]::new($memory,[IO.Compression.CompressionMode]::Compress)
    $gzip.Write($Bytes,0,$Bytes.Length)
    $gzip.Dispose()
    return ,$memory.ToArray()
  }
  function Save-Sample {
    $output=[IO.MemoryStream]::new()
    $zip=[IO.Compression.ZipArchive]::new($output,'Create')
    foreach ($entry in $entries) {
      $stream=$zip.CreateEntry($entry.name).Open()
      try { $stream.Write($entry.bytes,0,$entry.bytes.Length) } finally { $stream.Dispose() }
    }
    $zip.Dispose()
    $blob=$output.ToArray()
    $capture.artifacts.value[0].zipSha256=Get-Hash $blob
    [IO.File]::WriteAllBytes("$folder/TestResults.zip",$blob)
    [IO.File]::WriteAllBytes("$folder/prior.html",$prior)
    [IO.File]::WriteAllBytes("$folder/archive.gz",$archive)
    $owner=[Text.Encoding]::UTF8.GetBytes(($plan | ConvertTo-Json -Compress -Depth 12))
    $capture.approvalSha256=Get-Hash $owner
    $record=[Text.Encoding]::UTF8.GetBytes(($capture | ConvertTo-Json -Compress -Depth 12))
    [IO.File]::WriteAllBytes("$folder/approval.json",$owner)
    [IO.File]::WriteAllBytes("$folder/capture.json",$record)
    $global:baselineTestPins=@{(Get-Hash $owner)=(Get-Hash $record)}
  }
}
Describe 'Approved offline 2.2 generated rollback baseline' {
  BeforeEach {
    $folder=(New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid().ToString()))).FullName
    $arguments=@{PacketDirectory=$folder;GeneratedRepository=$generated}
    $prior=[Text.Encoding]::UTF8.GetBytes('<html>private baseline</html>')
    $archive=Compress-Sample $prior
    $xml=[Text.Encoding]::UTF8.GetBytes('<test-results total="2" errors="0" failures="0"><test-suite><results><test-case name="first" result="Success"/><test-case name="second" result="Ignored"/></results></test-suite></test-results>')
    $plan=@{
      kind='ado22.baseline.v1';source=$source;tenantId=$tenant;clientId=$client;subscriptionId=$subscription;storageId=$storage
      storageName='privatefixture';connection='selected';endpointId=[guid]::NewGuid().ToString();organizationId=[guid]::NewGuid().ToString()
      projectId=[guid]::NewGuid().ToString();repositoryId=[guid]::NewGuid().ToString();ref='refs/heads/main'
      commit=$approved.commit;tree=$approved.tree;files=$files.Clone();yaml='azure-pipelines.yml'
      definitionId=23;revision=4;definitionName='Baseline';exchange=$false;teams=$false;azure=$false;schedule='0 0 * * *';failOnFindings=$false
      buildId=584;artifactId=24;testRunId=925;jobId=[guid]::NewGuid().ToString()
      archiveName='maester-report-20261018-061100.html.gz';archiveETag='"0xA1"';latestETag='"0xB2"'
      archiveSha256=Get-Hash $archive; reportSha256=Get-Hash $prior; xmlSha256=Get-Hash $xml
    }
    $entries=@(@{name='assessment.html';bytes=$prior},@{name='latest.html';bytes=$prior},@{name=$plan.archiveName;bytes=$archive},@{name='test-results.xml';bytes=$xml})
    $records=@(@{type='Job';name='Maester Run';id=$plan.jobId;attempt=1;state='completed';result='succeeded'})
    foreach ($name in 'Run Maester','Publish Maester Html Report','Publish Pester Test Results') {
      $records+=@{type='Task';name=$name;parentId=$plan.jobId;order=$records.Count;id=[guid]::NewGuid().ToString();attempt=1;state='completed';result='succeeded'}
    }
    $project=@{id=$plan.projectId;visibility='private'}
    $capture=@{
      kind='ado22.capture.v1';organizationId=$plan.organizationId;project=$project
      repository=@{id=$plan.repositoryId;project=$project;ref=$plan.ref;commitId=$approved.commit;treeId=$approved.tree}
      definition=@{id=23;revision=4;name='Baseline';project=$project;process=@{type=2;yamlFilename='/azure-pipelines.yml'}
        repository=@{id=$plan.repositoryId;type='TfsGit';defaultBranch=$plan.ref};variables=@{};variableGroups=@()}
      build=@{id=584;project=$project;definition=@{id=23;revision=4};repository=@{id=$plan.repositoryId;type='TfsGit'}
        sourceBranch=$plan.ref;sourceVersion=$plan.commit;status='completed';result='succeeded';maesterVersion='2.2.0'
        endpointId=$plan.endpointId;tenantId=$tenant;clientId=$client;subscriptionId=$subscription;custom=$false;drift=$false;overrides=$false}
      timeline=@{buildId=584;complete=$true;records=$records}
      artifacts=@{buildId=584;taskId=$records[2].id;complete=$true;count=1;value=@(@{id=24;name='TestResults';resource=@{type='PipelineArtifact'}})}
      ingestion=@{buildId=584;taskId=$records[3].id;complete=$true;count=1;value=@(@{id=925;build=@{id=584};state='Completed';totalTests=2
        passedTests=1;failedTests=0;otherTests=1;xmlSha256=$plan.xmlSha256})}
    }
    foreach ($slot in 'archive','latest') {
      $name=if ($slot -eq 'archive') { $plan.archiveName } else {'latest.html'}
      $hash=if ($slot -eq 'archive') { $plan.archiveSha256 } else { $plan.reportSha256 }
      $capture[$slot]=@{buildId=584;artifactId=24;accountId=$storage;status=200;private=$true;sha256=$hash
        uri="https://privatefixture.blob.core.windows.net/$slot/$name";etag=$plan["$($slot)ETag"];ifMatch=$plan["$($slot)ETag"]}
    }
    Mock Get-BaselinePins -ModuleName Maester.RollbackBaseline { $global:baselineTestPins }
  }
  AfterEach { Remove-Variable baselineTestPins -Scope Global -ErrorAction SilentlyContinue }
  It 'verifies a historical generated commit, successful publishers, ingestion and exact prior report without touching HEAD' {
    Save-Sample
    $hashes=(Get-ChildItem $folder -File | Get-FileHash).Hash
    $receipt=Test-Maester22RollbackBaseline @arguments
    $receipt.state | Should -BeExactly OfflineBaselineVerified
    $receipt.nativeRollback | Should -BeExactly Held
    $receipt.buildId | Should -Be 584
    $receipt.commit | Should -BeExactly $approved.commit
    $receipt.tree | Should -BeExactly $approved.tree
    $receipt.reportSha256 | Should -BeExactly $plan.reportSha256
    ($receipt|ConvertTo-Json) | Should -Not -Match "private|fixture|$tenant|$client|0xA1"
    (Get-ChildItem $folder -File | Get-FileHash).Hash | Should -Be $hashes
    (& git -C $generated rev-parse HEAD) | Should -BeExactly $later.commit
  }

  It 'verifies unchanged Pester 6.2 NUnitXml through the retained artifact for <_>' -ForEach @(
    'clean','permitted finding','strict finding','strict investigate','wrong publisher counts','wrong finding count','execution error') {
    $scenario=$_
    $kind = switch ($scenario) {
      'clean' { 'clean' }
      'execution error' { 'execution' }
      default { 'assertion' }
    }
    if ($scenario -like 'strict*' -or $scenario -eq 'clean') {
      $plan.commit=$capture.build.sourceVersion=$capture.repository.commitId=$strictPolicy.commit
      $plan.tree=$capture.repository.treeId=$strictPolicy.tree
      $plan.files['azure-pipelines.yml']=$strictHash
      $plan.failOnFindings=$true
    }
    $run=$capture.ingestion.value[0]
    $path=Join-Path $engine "$kind.xml"
    $entries[3].bytes=[IO.File]::ReadAllBytes($path)
    $plan.xmlSha256=$run.xmlSha256=(Get-FileHash $path).Hash.ToLowerInvariant()
    $document=[xml][IO.File]::ReadAllText($path)
    $document.DocumentElement.GetAttribute('name') | Should -BeExactly 'Pester'
    $run.otherTests=0
    $run.passedTests=2
    if ($kind -ne 'clean') {
      $failure=$document.SelectSingleNode('//test-case[@result="Failure"]')
      $row=@{caseName=$failure.GetAttribute('name');result='Failed';errorId=[IO.File]::ReadAllText("$engine/$kind.id")}
      $run.passedTests=$run.failedTests=1
      $run.assessment=@{taskId=$records[1].id;xmlSha256=$plan.xmlSha256;errorCount=0;pesterExitCode=1;failedCount=1;assertions=@($row)}
      if ($scenario -eq 'strict investigate') { $row.result='Investigate'; $run.assessment.failedCount=0 }
      if ($scenario -eq 'wrong finding count') { $run.assessment.failedCount=0 }
      if ($scenario -eq 'wrong publisher counts') { $run.passedTests=2; $run.failedTests=0 }
    }
    Save-Sample
    $expected = switch ($scenario) {
      'strict finding' { 'baseline.findingsPolicy' }
      'execution error' { 'baseline.identity' }
      'wrong publisher counts' { 'baseline.number' }
      'wrong finding count' { 'baseline.number' }
      default { 'verified' }
    }
    if ($expected -eq 'verified') {
      (Test-Maester22RollbackBaseline @arguments).state | Should -BeExactly OfflineBaselineVerified
    } else {
      { Test-Maester22RollbackBaseline @arguments } | Should -Throw "*$expected*"
    }
  }

  It 'reconciles runner classifications, policy and publishers for <_>' -ForEach @(
    'strict clean','strict finding','permitted finding','strict investigate','mixed findings',
    'missing evidence','unknown outcome','execution error','row error','NUnit error','not runnable',
    'unexecuted assertion','ambiguous name','wrong assertion','missing assertion','repeated assertion',
    'wrong runner','other XML','wrong assertion count','wrong finding count','publisher hides failure',
    'failed publisher','wrong publisher','policy mismatch') {
    $scenario=$_
    if ($scenario -like 'strict*' -or $scenario -in 'mixed findings','policy mismatch','missing evidence') {
      $plan.commit=$capture.build.sourceVersion=$capture.repository.commitId=$strictPolicy.commit
      $plan.tree=$capture.repository.treeId=$strictPolicy.tree
      $plan.files['azure-pipelines.yml']=$strictHash
      $plan.failOnFindings=$true
    }
    $run=$capture.ingestion.value[0]
    if ($scenario -ne 'strict clean') {
      $row=@{caseName='second';result='Failed';errorId='PesterAssertionFailed'}
      $assessment=@{taskId=$records[1].id;errorCount=0;pesterExitCode=1;failedCount=1;assertions=@($row)}
      $run.assessment=$assessment
      $run.failedTests=1
      $run.otherTests=0
      $text=[Text.Encoding]::UTF8.GetString($xml).Replace('Ignored','Failure').Replace('failures="0"','failures="1"')
      switch ($scenario) {
        'strict investigate' { $row.result='Investigate'; $assessment.failedCount=0 }
        'mixed findings' {
          $text=$text.Replace('Success','Failure').Replace('failures="1"','failures="2"')
          $run.passedTests=0
          $run.failedTests=$assessment.pesterExitCode=2
          $assessment.assertions+=@{caseName='first';result='Investigate';errorId='PesterAssertionFailed'}
        }
        'missing evidence' { $run.Remove('assessment') }
        'unknown outcome' { $row.result='Unknown' }
        'execution error' { $assessment.errorCount=1 }
        'row error' { $row.errorId='RuntimeException' }
        'NUnit error' { $text=$text.Replace('errors="0"','errors="1"') }
        'not runnable' { $text=$text.Replace('Success','NotRunnable'); $run.passedTests=0; $run.otherTests=1 }
        'unexecuted assertion' { $text=$text.Replace('result="Failure"','executed="False" result="Failure"') }
        'ambiguous name' { $text=$text.Replace('first','second') }
        'wrong assertion' { $row.caseName='Second' }
        'missing assertion' { $assessment.assertions=@() }
        'repeated assertion' {
          $text=$text.Replace('Success','Failure').Replace('failures="1"','failures="2"')
          $run.passedTests=0
          $run.failedTests=$assessment.pesterExitCode=$assessment.failedCount=2
          $assessment.assertions+=$row
        }
        'wrong runner' { $assessment.taskId=$records[3].id }
        'wrong assertion count' { $assessment.pesterExitCode=0 }
        'wrong finding count' { $assessment.failedCount=0 }
        'publisher hides failure' { $run.failedTests=0; $run.otherTests=1 }
        'failed publisher' { $records[3].result='failed' }
        'wrong publisher' { $capture.ingestion.taskId=$records[2].id }
        'policy mismatch' { $plan.failOnFindings=$false }
      }
      $entries[3].bytes=[Text.Encoding]::UTF8.GetBytes($text)
      $assessment.xmlSha256=$plan.xmlSha256=$run.xmlSha256=Get-Hash $entries[3].bytes
      if ($scenario -eq 'other XML') { $assessment.xmlSha256='b'*64 }
    }
    Save-Sample
    if ($scenario -in 'strict clean','permitted finding','strict investigate') {
      (Test-Maester22RollbackBaseline @arguments).state | Should -BeExactly OfflineBaselineVerified
    } elseif ($scenario -in 'strict finding','mixed findings') {
      { Test-Maester22RollbackBaseline @arguments } | Should -Throw '*baseline.findingsPolicy*'
    } elseif ($scenario -eq 'missing evidence') {
      { Test-Maester22RollbackBaseline @arguments } | Should -Throw '*baseline.assertionEvidence*'
    } else {
      { Test-Maester22RollbackBaseline @arguments } | Should -Throw '*baseline.*'
    }
  }

  It 'rejects <_> even when the synthetic record pair itself is trusted' -ForEach @(
    'wrong definition','stale revision','yaml lookalike','repo','ref','wrong tree','wrong path digest','incomplete files',
    'later incoherent runner','different YAML render','bad lock pin','latest build inference','other build','failed build','unfinished',
    'custom','overrides','identity','missing task','wrong job','publisher failure','duplicate publisher','retry','pipeline variables',
    'ambiguous artifacts','artifact build','wrong artifact','continuation','ingestion build','test totals','test digest','pending tests',
    'ambiguous ingestion','wrong key','other account','different archive build','public archive','missing ETag','weak ETag','receipt drift',
    'prior bytes','corrupt gzip','other latest','archive missing in artifact','second archive','duplicate file','nunit file drift',
    'other archive with same metadata','different compressed content','foreign latest artifact','changed owner bytes','changed capture bytes') {
    $scenario=$_
    switch ($scenario) {
      'wrong definition' { $capture.definition.id=82 }
      'stale revision' { $capture.build.definition.revision++ }
      'yaml lookalike' { $capture.definition.process.yamlFilename='/azure-Pipelines.yml' }
      'repo' { $capture.build.repository.id=$plan.projectId }
      'ref' { $capture.build.sourceBranch='refs/heads/Main' }
      'wrong tree' { $plan.tree=$capture.repository.treeId=$later.tree }
      'wrong path digest' { $plan.files['scripts/Install-LockedModules.ps1']='a'*64 }
      'incomplete files' { $plan.files.Remove('scripts/Maester.DriftRun.psm1') }
      'later incoherent runner' {
        $plan.commit=$capture.build.sourceVersion=$capture.repository.commitId=$later.commit
        $plan.tree=$capture.repository.treeId=$later.tree
        $plan.files['scripts/Invoke-MaesterAzureDevOpsRun.ps1']=$laterHash
      }
      'different YAML render' { $plan.azure=$true }
      'bad lock pin' { $plan.files['runtime-packages.lock.json']='a'*64 }
      'latest build inference' { $plan.Remove('buildId'); $plan.newest=$true }
      'other build' { $capture.build.id++ }
      'failed build' { $capture.build.result='partiallySucceeded' }
      'unfinished' { $capture.build.status='inProgress' }
      'custom' { $capture.build.custom=$true }
      'overrides' { $capture.build.overrides=$true }
      'identity' { $capture.build.clientId=$plan.tenantId }
      'missing task' { $capture.timeline.records=$records[0..2] }
      'wrong job' { $records[2].parentId=$plan.projectId }
      'publisher failure' { $records[2].result='failed' }
      'duplicate publisher' {
        $copy=$records[3].Clone();$copy.id=[guid]::NewGuid().ToString()
        $capture.timeline.records+=$copy
      }
      'retry' { $records[1].attempt=2 }
      'pipeline variables' { $capture.definition.variables.Override='unapproved' }
      'ambiguous artifacts' { $capture.artifacts.value+=$capture.artifacts.value[0] }
      'artifact build' { $capture.artifacts.buildId++ }
      'wrong artifact' { $capture.artifacts.value[0].id++ }
      'continuation' { $capture.ingestion.continuationToken='more' }
      'ingestion build' { $capture.ingestion.value[0].build.id++ }
      'test totals' { $capture.ingestion.value[0].passedTests++ }
      'test digest' { $capture.ingestion.value[0].xmlSha256='b'*64 }
      'pending tests' { $capture.ingestion.value[0].state='Running' }
      'ambiguous ingestion' { $capture.ingestion.value+=$capture.ingestion.value[0] }
      'wrong key' { $capture.archive.uri=$capture.archive.uri.Replace('061100','061101') }
      'other account' { $capture.archive.accountId+='/other' }
      'different archive build' { $capture.archive.buildId++ }
      'public archive' { $capture.archive.private=$false }
      'missing ETag' { $capture.latest.Remove('etag') }
      'weak ETag' { $capture.archive.etag=$capture.archive.ifMatch=$plan.archiveETag='W/"0xA1"' }
      'receipt drift' { $capture.latest.ifMatch='"0xCC"' }
      'prior bytes' { $prior=[byte[]]@(44) }
      'corrupt gzip' { $archive=[byte[]]@(44) }
      'other latest' { $capture.latest.artifactId++ }
      'archive missing in artifact' { $entries=$entries[0,1,3] }
      'second archive' { $entries+=@{name='maester-report-20261018-061101.html.gz';bytes=$archive} }
      'duplicate file' { $entries+=$entries[0] }
      'nunit file drift' { $entries[3].bytes=$prior }
      'other archive with same metadata' {
        $archive=Compress-Sample ([byte[]]@(1,2))
        $capture.archive.sha256=$plan.archiveSha256=Get-Hash $archive
      }
      'different compressed content' {
        $archive=Compress-Sample ([byte[]]@(1,2))
        $capture.archive.sha256=$plan.archiveSha256=Get-Hash $archive
        $entries[2].bytes=$archive
      }
      'foreign latest artifact' { $entries[1].bytes=[byte[]]@(42) }
    }
    Save-Sample
    if ($scenario -eq 'changed owner bytes') { Add-Content "$folder/approval.json" ' ' }
    if ($scenario -eq 'changed capture bytes') { Add-Content "$folder/capture.json" ' ' }
    { Test-Maester22RollbackBaseline @arguments } | Should -Throw '*baseline.*'
  }
}
