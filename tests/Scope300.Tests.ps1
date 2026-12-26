#Requires -Version 7.6
BeforeAll {
  $root = Split-Path $PSScriptRoot -Parent
  Import-Module "$root/scripts/Maester.Scope300.psm1" -Force
  Import-Module "$root/scripts/Maester.Assessment300.psm1" -Force
  $verifier = "$root/scripts/Test-Maester300Dispatch.ps1"
  $runner = "$root/scripts/Invoke-MaesterAzureDevOpsRun.ps1"
  function Get-FixtureHash([byte[]]$Bytes) { [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes)) }
  function Get-TextHash($Text) { Get-FixtureHash ([Text.Encoding]::UTF8.GetBytes($Text)) }
  function New-TestSigner {
    $key = [Security.Cryptography.RSA]::Create(2048)
    try {
      $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=offline',$key,'SHA256',[Security.Cryptography.RSASignaturePadding]::Pkcs1)
      $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-5),[DateTimeOffset]::UtcNow.AddHours(1))
    } finally { $key.Dispose() }
  }
  $endpointOwner = New-TestSigner
  $owner = New-TestSigner
  $observer = New-TestSigner
  function New-Statement($Certificate,$Text) {
    $content = [Security.Cryptography.Pkcs.ContentInfo]::new([Text.Encoding]::UTF8.GetBytes($Text))
    $cms = [Security.Cryptography.Pkcs.SignedCms]::new($content)
    $cms.ComputeSignature([Security.Cryptography.Pkcs.CmsSigner]::new($Certificate))
    [Convert]::ToBase64String($cms.Encode())
  }
  function New-Inputs {
    $text = $p | ConvertTo-Json -Depth 10 -Compress
    $e.approvalSha256 = Get-TextHash $text
    @{ Approval=New-Statement $owner $text; Effective=New-Statement $observer ($e | ConvertTo-Json -Depth 8 -Compress) }
  }
  function Get-JobScope {
    $e.phase='runtime'; $e.attempt='1'; $e.buildId='56'; $e.tokenSha256=Get-TextHash $token
    $inputs = New-Inputs
    Read-Maester300Scope -Phase runtime @inputs
  }
  function New-FixtureToken {
    $body = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($claims | ConvertTo-Json -Compress))).TrimEnd('=').Replace('+','-').Replace('/','_')
    "fixture.$body.synthetic"
  }
  function Save-FixtureEnvironment($Values) {
    foreach ($key in $Values.Keys) {
      if (!$saved.ContainsKey($key)) { $saved[$key] = [Environment]::GetEnvironmentVariable($key) }
      [Environment]::SetEnvironmentVariable($key,$Values[$key])
    }
  }
  function Test-Dispatch {
    $inputs = New-Inputs
    $endpointProof.approvalSha256=$e.approvalSha256
    $statement=New-Statement $endpointOwner ($endpointProof | ConvertTo-Json -Compress)
    & $verifier @inputs -EndpointStatement $statement -Proposal $proposal -QueueRequest $request -AdoReadToken (ConvertTo-SecureString 'synthetic' -AsPlainText -Force) -MaesterPackagePath 'fixture'
  }
}
AfterAll { $endpointOwner.Dispose(); $owner.Dispose(); $observer.Dispose() }

Describe 'Manual 3.0 scope and read-only preflight' {
  BeforeEach {
    $saved=@{}
    $tenant='11111111-1111-4111-8111-111111111111'
    $subscription='22222222-2222-4222-8222-222222222222'
    $client='33333333-3333-4333-8333-333333333333'
    $principal='44444444-4444-4444-8444-444444444444'
    $storage="/subscriptions/$subscription/resourceGroups/rg-test/providers/Microsoft.Storage/storageAccounts/isolated"
    $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $p=@{
      kind='ado300.approval.v1'; issued=$now-10; expires=$now+900
      organization='fixture'; organizationId='55555555-5555-4555-8555-555555555555'; projectId='66666666-6666-4666-8666-666666666666'
      endpointId='88888888-8888-4888-8888-888888888888'; definitionId=42; definitionName='Maester'; revision=7; repositoryId='77777777-7777-4777-8777-777777777777'
      ref='refs/heads/main'; commit='a'*40; yaml='azure-pipelines.yml'; files=@{}
      parameters=@{maesterVersion='3.0.0';enableCustomTests=$false;approvedCheckout='none';approvedManifest='none'}
      tenantId=$tenant; clientId=$client; principalId=$principal; subscriptionId=$subscription
      connection='connection'; storageName='isolated'; storageId=$storage; schedule=''
      exchange=$false; teams=$false; azure=$false; failOnFindings=$false
      workloads=@('Graph'); graphRoles=@('Policy.Read.All','Directory.Read.All')
      authorizationSha256='b'*64; exclusionsSha256=Get-TextHash 'MT.1060'
    }
    $e=@{
      kind='ado300.effective.v1'; issued=$now-5; expires=$now+400; phase='dispatch'
      tenantId=$tenant; clientId=$client; principalId=$principal; graphRoles=@('Directory.Read.All','Policy.Read.All')
      workloads=@('Graph'); authorizationSha256=$p.authorizationSha256; buildId=$null; attempt=$null; tokenSha256=$null
    }
    $queueBody=@{resources=@{repositories=@{self=@{refName=$p.ref;version=$p.commit}}};templateParameters=$p.parameters.Clone()}
    $request=@{method='POST';uri="https://dev.azure.com/fixture/$($p.projectId)/_apis/pipelines/42/runs?pipelineVersion=7&api-version=7.1"
      body=[Text.Encoding]::UTF8.GetBytes(($queueBody|ConvertTo-Json -Depth 8 -Compress))}
    $endpointProof=@{kind='ado300.endpoint.v1';issued=$now-5;expires=$now+600;endpointId=$p.endpointId;projectName='selected'
      issuer="https://vstoken.dev.azure.com/$($p.organizationId)";subject='sc://fixture/selected/connection';audience='api://AzureADTokenExchange'
      authorizedDefinitionId=42; resourceGroupScope="/subscriptions/$subscription/resourceGroups/rg-test"
      requestSha256=Get-FixtureHash ([byte[]]([Text.Encoding]::UTF8.GetBytes("POST`n$($request.uri)`n")+$request.body))}
    $proposal=@{endpointId=$p.endpointId}
    foreach ($key in 'organization','projectId','definitionId','revision','repositoryId','ref','commit','yaml','exchange','teams','azure','storageId','connection','tenantId','clientId','failOnFindings') {
      $proposal[$key]=$p[$key]
    }
    $proposal.parameters=$p.parameters.Clone()
    $texts=@{'Custom/Policy.Tests.ps1'='private fixture'; 'maester300-pester-ids.json'='["FIXTURE.1"]'}
    foreach ($name in 'Invoke-MaesterAzureDevOpsRun.ps1','Maester.AssessmentAuthorization.psm1','Maester.CustomTests.psm1',
        'Install-LockedModules.ps1','Maester.DriftInputs.psm1','Maester.DriftRun.psm1','Maester.Assessment300.psm1','Maester.Scope300.psm1') {
      $texts["scripts/$name"]=Get-Content "$root/scripts/$name" -Raw
    }
    foreach ($name in 'runtime-packages.lock.json','runtime-packages.maester300.lock.json') { $texts[$name]=Get-Content "$root/$name" -Raw }
    $template=Get-Content "$root/pipelines/template-maester.yml" -Raw
    $template=[regex]::Replace($template,'(?ms)^schedules:\r?\n.*?(?=^pool:)','')
    $values=@{SERVICE_CONNECTION='connection'; INCLUDE_EXCHANGE='false'; INCLUDE_TEAMS='false'; INCLUDE_AZURE='false'; INCLUDE_WEB_APP='false'
      TENANT_ID=$tenant; SUBSCRIPTION_ID=$subscription; CLIENT_ID=$client; STORAGE_ACCOUNT_NAME='isolated'; STORAGE_ACCOUNT_RESOURCE_ID=$storage
      FAIL_ON_TEST_FAILURES='false'; WEB_APP_NAME=''; WEB_APP_RESOURCE_GROUP=''; MAIL_RECIPIENT=''}
    foreach ($key in $values.Keys) { $template=$template.Replace("__$($key)__",$values[$key]) }
    $texts[$p.yaml]=$template
    foreach ($path in $texts.Keys) { $p.files[$path]=Get-TextHash $texts[$path] }
    $context=[pscustomobject]@{TenantId=$tenant;ClientId=$client;Environment='Global';Account=$null;AuthType='UserProvidedAccessToken'
      TokenCredentialType='UserProvidedAccessToken'; Scopes=@('Directory.Read.All','Policy.Read.All')}
    $az=@{Account=@{Id=$client};Tenant=@{Id=$tenant};Subscription=@{Id=$subscription}}
    $claims=@{tid=$tenant;appid=$client;oid=$principal;aud='https://graph.microsoft.com';idtyp='app';roles=$p.graphRoles;exp=$now+600;nbf=$now-20}
    $token=New-FixtureToken
    Save-FixtureEnvironment @{
      MAESTER300_ARCHIVE_ID=$storage; MAESTER300_ARCHIVE_NAME='isolated'; MAESTER300_ARCHIVE_TENANT=$tenant
      MAESTER300_ARCHIVE_SUBSCRIPTION=$subscription; BUILD_REASON='Manual'; TF_BUILD='True'
    }
    $global:scopeFixture=@{ endpoint=$endpointProof; permissions=0; endpoints=0; pins=@{endpoint=@(Get-FixtureHash $endpointOwner.RawData);approval=@(Get-FixtureHash $owner.RawData);effective=@(Get-FixtureHash $observer.RawData)}
      p=$p; texts=$texts; mode=''; definitions=0; reads=0; files=0; archive=0 }
    $f=$global:scopeFixture
    Mock Get-ScopeSignerPins -ModuleName Maester.Scope300 { $global:scopeFixture.pins }
    Mock Get-Maester300ScopeCatalog { [pscustomobject]@{Tests=@([pscustomobject]@{Id='MT.1068';Service=@('Graph')})} }
    Mock Assert-Maester300PrivateArchive {
      $f=$global:scopeFixture; $f.archive++
      if ($Target.ResourceId -cne $f.p.storageId -or $f.mode -eq 'public archive') { throw 'assessment.archiveContainerMismatch' }
    }
    Mock Invoke-WebRequest {
      $f=$global:scopeFixture; $plan=$f.p; $f.reads++
      if ($Method -ne 'Get' -or $MaximumRedirection -ne 0 -or $MaximumRetryCount -ne 0 -or $Uri.Host -cne 'dev.azure.com' -or
          !$Uri.AbsolutePath.StartsWith('/fixture/')) { throw 'Unexpected transport' }
      $headers=@{}
      $project=@{id=$plan.projectId;visibility='private';name='selected';state='wellFormed'}
      $repo=@{id=$plan.repositoryId;project=$project;defaultBranch=$plan.ref;type='TfsGit'}
      $obj=switch -Wildcard ($Uri.AbsolutePath) {
        '*/serviceendpoint/endpoints*' {
          $f.endpoints++
          $byName=$Uri.AbsolutePath.EndsWith('/endpoints')
          if ($byName -and $Uri.Query -cne '?endpointNames=connection&api-version=7.1') {throw 'wrong lookup'}
          if (!$byName -and !$Uri.AbsolutePath.EndsWith("/endpoints/$($plan.endpointId)")) {throw 'wrong endpoint'}
          $wif=@{tenantid=$plan.tenantId;serviceprincipalid=$plan.clientId;scope=$f.endpoint.resourceGroupScope
            workloadIdentityFederationIssuer=$f.endpoint.issuer;workloadIdentityFederationSubject=$f.endpoint.subject}
          $ep=@{id=$plan.endpointId;name='connection';type='AzureRM';isShared=$false;isReady=$true;url='https://management.azure.com/'
            authorization=@{scheme='WorkloadIdentityFederation';parameters=$wif}
            data=@{subscriptionId=$plan.subscriptionId;environment='AzureCloud';scopeLevel='Subscription';isDraft=$false}
            serviceEndpointProjectReferences=@(@{name='connection';projectReference=$project})}
          switch ($f.mode) {
            'missing endpoint' { throw 'transport unavailable' }
            'named id' { if ($byName) {$ep.id=$plan.repositoryId} }
            'endpoint id' { if (!$byName) {$ep.id=$plan.repositoryId} }
            'moved endpoint' { if ($f.endpoints -eq 4) {$ep.id=$plan.projectId} }
            'missing client' { $wif.Remove('serviceprincipalid') }
            'foreign client' { $wif.serviceprincipalid=$plan.tenantId }
            'foreign tenant' { $wif.tenantid=$plan.clientId }
            'scheme' { $ep.authorization.scheme='ServicePrincipal' }
            'foreign scope' { $wif.scope+='/other' }
            'foreign subject' { $wif.workloadIdentityFederationSubject+='X' }
            'foreign issuer' { $wif.workloadIdentityFederationIssuer+='X' }
            'shared' { $ep.isShared=$true }
            'draft' { $ep.data.isDraft=$true }
            'other subscription' { $ep.data.subscriptionId=$plan.tenantId }
            'unready' { $ep.isReady='true' }
            'missing project' { $ep.serviceEndpointProjectReferences=@() }
          }
          if ($byName) {
            if ($f.mode -eq 'ambiguous name') { @{count=2;value=@($ep,$ep)} } else { @{count=1;value=@($ep)} }
          } else { $ep }
        }
        '*/pipelinePermissions/*' {
          $f.permissions++
          $type=$Uri.Segments[-2].TrimEnd('/')
          $id=if ($type -ceq 'repository') {"$($plan.projectId).$($plan.repositoryId)"} else {$plan.endpointId}
          $perms=@{resource=@{type=$type;id=$id};allPipelines=@{authorized=$false};pipelines=@(@{id=42;authorized=$true})}
          if ($type -ceq 'endpoint') {
            switch ($f.mode) {
              'wrong resource' {$perms.resource.id=$plan.projectId}
              'denied' {$perms.pipelines[0].authorized=$false}
              'missing inventory' {$perms.Remove('pipelines')}
              'broad' {$perms.allPipelines.authorized=$true}
              'duplicate' {$perms.pipelines+=@{id=42;authorized=$true}}
              'unexpected authorization' {$perms.pipelines+=@{id=43;authorized=$true}}
              'other pipeline' {$perms.pipelines[0].id=43}
              'partial permissions' {$perms.continuationToken=$null}
              'changed permission' {if ($f.permissions -gt 2){$perms.pipelines=@()}}
            }
          } elseif ($f.mode -eq 'repository broad') { $perms.allPipelines.authorized=$true }
          elseif ($f.mode -eq 'repository denied') { $perms.pipelines=@() }
          $perms
        }
        '*/connectionData' { @{instanceId=$plan.organizationId} }
        '*/projects/*' { if ($f.mode -eq 'public project') {$project.visibility='public'}; $project }
        '*/definitions/42' {
          $f.definitions++
          $d=@{id=42;name='Maester';revision=7;variables=@{};variableGroups=@();queueStatus='enabled';project=$project;repository=$repo;process=@{type=2;yamlFilename='/azure-pipelines.yml'}}
          switch ($f.mode) {
            'definition' { $d.id=43 }
            'definition overrides' { $d.variables=@{IncludeAzure=@{value='true';allowOverride=$true}}; $d.variableGroups=@(@{id=99}) }
            'variable' { $d.variables=@{IncludeAzure=@{value='true'}} }
            'group' { $d.variableGroups=@(@{id=99}) }
            'later variable' { if ($f.definitions -eq 2) { $d.variables=@{ClientId=@{isSecret=$true}} } }
            'later group' { if ($f.definitions -eq 2) { $d.variableGroups=@(@{id=99}) } }
            'missing variables' { $d.Remove('variables') }
            'missing groups' { $d.Remove('variableGroups') }
            'null variables' { $d.variables=$null }
            'invalid groups' { $d.variableGroups=@{} }
            'invalid variables' { $d.variables=@() }
            'revision' { $d.revision=8 }
            'moved' { if ($f.definitions -eq 2){ $d.revision=8 } }
            'repository' { $repo.id=$plan.projectId }
            'yaml path' { $d.process.yamlFilename='/Azure-pipelines.yml' }
          }
          $d
        }
        '*/refs' {
          $entry=@{name=$plan.ref;objectId=$plan.commit}
          if ($f.mode -eq 'commit') { $entry.objectId='b'*40 }
          if ($f.mode -eq 'ref') { $entry.name='refs/heads/Main' }
          if ($f.mode -eq 'partial') { $headers['x-ms-continuationtoken']='more' }
          @{count=1;value=@($entry)}
        }
        '*/items' {
          if ($Uri.Query -cnotlike "*versionDescriptor.versionType=commit&versionDescriptor.version=$($plan.commit)&*") {throw 'Unbound'}
          if ($Uri.Query -match 'scopePath') {
            $items=@(@{path='/Custom/Policy.Tests.ps1';commitId=$plan.commit;gitObjectType='blob'})
            if ($f.mode -eq 'extra custom') { $items+=@{path='/Custom/Extra.ps1';commitId=$plan.commit;gitObjectType='blob'} }
            @{count=$items.Count;value=$items}
          } else {
            $path=[uri]::UnescapeDataString($Uri.Query.Split('&')[0].Substring(6)).TrimStart('/')
            $f.files++
            $text=$f.texts[$path]
            if ($path -ceq $f.mode) { $text+='changed' }
            return @{StatusCode=200;Headers=@{};Content=[Text.Encoding]::UTF8.GetBytes($text)}
          }
        }
        "*/repositories/$($plan.repositoryId)" { $repo }
        default { throw 'Unknown route' }
      }
      @{StatusCode=200;Headers=$headers;Content=($obj|ConvertTo-Json -Depth 10 -Compress)}
    }
  }
  AfterEach {
    foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key,$saved[$key]) }
    Remove-Variable scopeFixture -Scope Global
  }

  It 'verifies the exact manual proposal twice around commit-bound reads and emits only a receipt' {
    $result=Test-Dispatch
    $result.phase | Should -BeExactly dispatch
    $result.requestSha256 | Should -BeExactly $endpointProof.requestSha256
    $result.endpointApprovalSha256 | Should -Match '^[0-9a-f]{64}$'
    $f.permissions | Should -Be 4
    $f.endpoints | Should -Be 4
    $result.roleCount | Should -Be 2
    $result.fileCount | Should -Be 13
    $f.definitions | Should -Be 2
    $f.archive | Should -Be 1
    $f.files | Should -Be 13
    ($result | ConvertTo-Json) | Should -Not -Match "private|synthetic|isolated|Directory.Read.All|$client|$tenant"
    Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Method -ne 'Get' }
  }

  It 'requires explicit empty definition inventories on both reads for <_>' -ForEach @(
      'definition overrides','variable','group','later variable','later group','missing variables','missing groups',
      'null variables','invalid groups','invalid variables') {
    $f.mode=$_
    { Test-Dispatch } | Should -Throw '*dispatch.definitionOverrides*'
    if ($f.mode -like 'later *') { $f.definitions | Should -Be 2; $f.files | Should -Be 13 }
    else { $f.definitions | Should -Be 1; $f.files | Should -Be 0 }
    Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Method -ne 'Get' }
  }

  It 'rejects signed profile bytes in both dispatch and the runtime parser for <_>' -ForEach @(
      '[/* synthetic comment */"FIXTURE.1",]','["FIXTURE.1",]','[/* comment */"FIXTURE.1"]','["FIXTURE.1"]//note',
      '{"Unexpected":"fixture"}','[]','[42]','["FIXTURE.1","FIXTURE.1"]','["not-an-id"]','["FIXTURE.1",null]') {
    $bad=$_
    $texts['maester300-pester-ids.json']=$bad
    $p.files['maester300-pester-ids.json']=Get-TextHash $bad
    { Test-Dispatch } | Should -Throw '*expectedPesterIdsInvalid*'
    $directory=Join-Path $TestDrive 'profile'
    $null=New-Item -ItemType Directory "$directory/Custom" -Force
    [IO.File]::WriteAllText("$directory/Custom/Policy.Tests.ps1",'Describe fixture {}')
    [IO.File]::WriteAllText("$directory/maester300-pester-ids.json",$bad)
    { Get-Maester300CustomProfile -ProjectRoot $directory } | Should -Throw '*expectedPesterIdsInvalid*'
  }

  It 'requires the approved WIF endpoint and complete selected pipeline authorization for <_>' -ForEach @(
      'missing endpoint','named id','endpoint id','moved endpoint','ambiguous name','missing client','foreign client','foreign tenant',
      'scheme','foreign scope','foreign subject','foreign issuer','shared','draft','other subscription','unready','missing project',
      'wrong resource','denied','missing inventory','broad','duplicate','unexpected authorization','other pipeline',
      'partial permissions','changed permission','repository denied','repository broad') {
    $f.mode=$_
    { Test-Dispatch } | Should -Throw
    $f.endpoints | Should -BeGreaterThan 0
    Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Method -ne 'Get' }
  }

  It 'requires a distinct current owner statement for <_>' -ForEach @(
      'no endpoint owner','same signer','stale','other endpoint','other definition','missing audience','wrong issuer','wrong scope') {
    switch ($_) {
      'no endpoint owner' { $f.pins.endpoint=@() }
      'same signer' { $f.pins.approval+=$f.pins.endpoint[0] }
      'stale' { $endpointProof.expires=$now-1 }
      'other endpoint' { $endpointProof.endpointId=$p.projectId }
      'other definition' { $endpointProof.authorizedDefinitionId=99 }
      'missing audience' { $endpointProof.Remove('audience') }
      'wrong issuer' { $endpointProof.issuer='https://other.invalid' }
      'wrong scope' { $endpointProof.resourceGroupScope+='/other' }
    }
    { Test-Dispatch } | Should -Throw
    $f.reads | Should -Be 0
  }

  It 'binds an opaque Entra subject to the approved tenant, organization and endpoint' {
    $endpointProof.issuer="https://login.microsoftonline.com/$tenant/v2.0"
    $endpointProof.subject="opaque/sc/$($p.organizationId)/$($p.endpointId)"
    (Test-Dispatch).phase | Should -BeExactly dispatch
    $endpointProof.subject+='/other'
    { Test-Dispatch } | Should -Throw '*endpointSubject*'
  }

  It 'rejects a changed or overbroad proposed queue request before transport for <_>' -ForEach @(
      'method','url','revision','commit','case','variables','stage override','resource override','yaml override','parameter override',
      'other version','custom','duplicate key','body bytes','headers','unknown parameter','extra repository','nonboolean','missing body') {
    $scenario=$_
    switch ($scenario) {
      'method' { $request.method='GET' }
      'url' { $request.uri=$request.uri.Replace('/42/','/43/') }
      'revision' { $request.uri=$request.uri.Replace('Version=7','Version=8') }
      'commit' { $queueBody.resources.repositories.self.version='c'*40 }
      'case' { $queueBody.resources.repositories.self.refName='refs/heads/Main' }
      'variables' { $queueBody.variables=@{ClientId=@{value='override'}} }
      'stage override' { $queueBody.stagesToSkip=@('MaesterRun') }
      'resource override' { $queueBody.resources.repositories.self.token='override' }
      'yaml override' { $queueBody.yamlOverride='trigger: none' }
      'parameter override' { $queueBody.templateParameters.approvedManifest='other' }
      'other version' { $queueBody.templateParameters.maesterVersion='2.2.0' }
      'custom' { $queueBody.templateParameters.enableCustomTests=$true }
      'headers' { $request.headers=@{} }
      'unknown parameter' { $queueBody.templateParameters.extra=$false }
      'extra repository' { $queueBody.resources.repositories.other=@{} }
      'nonboolean' { $queueBody.templateParameters.enableCustomTests='false' }
    }
    $json=$queueBody | ConvertTo-Json -Depth 10 -Compress
    if ($scenario -eq 'duplicate key') { $json=$json.Replace('"resources":','"resources":{},"resources":') }
    $request.body=[Text.Encoding]::UTF8.GetBytes($json)
    # Even a signed digest must not legitimize an unauthorized body or target.
    $endpointProof.requestSha256=Get-FixtureHash ([byte[]]([Text.Encoding]::UTF8.GetBytes("$($request.method)`n$($request.uri)`n")+$request.body))
    if ($scenario -eq 'body bytes') { $request.body=[Text.Encoding]::UTF8.GetBytes("$json ") }
    if ($scenario -eq 'missing body') { $request.Remove('body') }
    { Test-Dispatch } | Should -Throw
    $f.reads | Should -Be 0
  }

  It 'checks signed scope, provider token roles and connected identities' {
    $scope=Get-JobScope
    { Assert-Maester300Access $scope $context $az $token } | Should -Not -Throw
    $claims.azp=$claims.appid; $claims.Remove('appid')
    $token=New-FixtureToken
    { Assert-Maester300Access (Get-JobScope) $context $az $token } | Should -Not -Throw
  }

  It 'blocks dispatch on <_>' -ForEach @('definition','revision','repository','ref','commit','partial','moved','yaml path',
      'public project','public archive','scripts/Maester.Scope300.psm1','azure-pipelines.yml','Custom/Policy.Tests.ps1','extra custom',
      'version','automatic','other workload','queue override','storage','extra staged','omitted lock','changed template','changed exclusions') {
    $f.mode=$_
    $scenario = $_
    switch ($scenario) {
      'version' {$proposal.parameters.maesterVersion='2.2.0'}
      'automatic' {$proposal.parameters.enableCustomTests=$true}
      'other workload' {$proposal.azure=$true}
      'queue override' {$proposal.variables=@{ClientId=$principal}}
      'storage' {$env:MAESTER300_ARCHIVE_ID=$storage.Replace('rg-test','rg-other')}
      'extra staged' {$p.files['extra.ps1']='a'*64}
      'omitted lock' {$p.files.Remove('runtime-packages.maester300.lock.json')}
      'changed template' {
        $texts[$p.yaml]=$texts[$p.yaml].Replace("IncludeAzure: 'false'","IncludeAzure: 'true'")
        $p.files[$p.yaml]=Get-TextHash $texts[$p.yaml]
      }
      'changed exclusions' {$p.exclusionsSha256='d'*64}
    }
    { Test-Dispatch } | Should -Throw
    Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Method -ne 'Get' }
  }

  It 'rejects untrusted approvals before transport for <_>' -ForEach @('missing owner','missing observer','self signed','tampered',
      'old observation','expired approval','wrong phase','other subject','extra capability','mail','settings','unapproved write',
      'missing grant','extra grant','duplicate','other principal','missing proof','wrong services','unpaired Exchange','malformed flag') {
    $scenario = $_
    switch ($scenario) {
      'missing owner' { $f.pins.approval=@() }
      'missing observer' { $f.pins.effective=@() }
      'self signed' { $f.pins.effective=$f.pins.approval }
      'old observation' { $e.issued=$now-2000 }
      'expired approval' { $p.expires=$now-1 }
      'wrong phase' { $e.phase='runtime' }
      'other subject' { $e.clientId=$principal }
      'extra capability' { $p.mail=$true }
      'mail' { $p.graphRoles+='Mail.Send'; $e.graphRoles=$p.graphRoles }
      'settings' { $p.graphRoles+='ReportSettings.ReadWrite.All'; $e.graphRoles=$p.graphRoles }
      'unapproved write' { $p.graphRoles+='Application.ReadWrite.All'; $e.graphRoles=$p.graphRoles }
      'missing grant' { $e.graphRoles=@('Policy.Read.All') }
      'extra grant' { $e.graphRoles+='Mail.Send' }
      'duplicate' { $e.graphRoles=@('Policy.Read.All','Policy.Read.All') }
      'other principal' { $e.principalId=$tenant }
      'missing proof' { $e.Remove('authorizationSha256') }
      'wrong services' { $e.workloads+='Azure' }
      'unpaired Exchange' { $p.exchange=$true; $p.workloads+='ExchangeOnline'; $e.workloads=$p.workloads }
      'malformed flag' { $p.azure='false' }
    }
    $inputs=New-Inputs
    if ($scenario -eq 'tampered') {
      $bytes=[Convert]::FromBase64String($inputs.Approval)
      $bytes[-1]=$bytes[-1] -bxor 1
      $inputs.Approval=[Convert]::ToBase64String($bytes)
    }
    { Read-Maester300Scope -Phase dispatch @inputs } | Should -Throw
    $f.reads | Should -Be 0
  }

  It 'blocks runtime access on <_>' -ForEach @('context tenant','context client','delegated','context extra','context missing',
      'token tenant','token client','token principal','token audience','token delegated','token missing','token extra','token duplicate',
      'opaque','other token','other Azure account','expired token','wrong case','wrong workload','expired proof') {
    $scenario = $_
    switch ($scenario) {
      'context tenant' { $context.TenantId=$client }
      'context client' { $context.ClientId=$principal }
      'delegated' { $context.AuthType='Delegated' }
      'context extra' { $context.Scopes+='Mail.Send' }
      'context missing' { $context.Scopes=@('Policy.Read.All') }
      'token tenant' { $claims.tid=$client }
      'token client' { $claims.azp=$principal }
      'token principal' { $claims.oid=$client }
      'token audience' { $claims.aud='other' }
      'token delegated' { $claims.scp='Policy.Read.All' }
      'token missing' { $claims.roles=@('Policy.Read.All') }
      'token extra' { $claims.roles+='Mail.Send' }
      'token duplicate' { $claims.roles=@('Policy.Read.All','Policy.Read.All') }
      'other Azure account' { $az.Account.Id=$principal }
      'expired token' { $claims.exp=$now-1 }
      'wrong case' { $claims.roles=@('policy.Read.All','Directory.Read.All') }
    }
    $token=New-FixtureToken
    if ($scenario -eq 'opaque') { $token='opaque' }
    $scope=Get-JobScope
    if ($scenario -eq 'other token') { $token+='Z' }
    if ($scenario -eq 'expired proof') { $scope.Observed.expires=$now-1 }
    if ($scenario -eq 'wrong workload') {
      { Assert-Maester300Selection $scope @('Graph','Azure') @('MT.1060') } | Should -Throw
    } else {
      { Assert-Maester300Access $scope $context $az $token } | Should -Throw
    }
  }

  It 'executes the actual pre-engine runner block with <_>' -ForEach @('approved','changed role','wrong attempt','checkout drift','unavailable team','bad exclusion',
      'mail enabled','other build','other revision','workload change','malformed boolean','additional custom','other client') {
    $work = Join-Path $TestDrive 'job'
    $null=New-Item -ItemType Directory -Path "$work/scripts","$work/Custom" -Force
    foreach ($path in $texts.Keys) { [IO.File]::WriteAllText("$work/$path",$texts[$path]) }
    & git -C $work init -q
    & git -C $work -c core.autocrlf=false add -A
    & git -C $work -c user.name=fixture -c user.email=fixture@local commit -q -m synthetic
    $p.commit=& git -C $work rev-parse HEAD
    Save-FixtureEnvironment @{
      SYSTEM_COLLECTIONURI='https://dev.azure.com/fixture/'; SYSTEM_TEAMPROJECTID=$p.projectId; SYSTEM_DEFINITIONID='42'
      BUILD_DEFINITIONVERSION='7'; BUILD_REPOSITORY_ID=$p.repositoryId; BUILD_REPOSITORY_PROVIDER='TfsGit'
      BUILD_SOURCEBRANCH=$p.ref; BUILD_SOURCEVERSION=$p.commit; BUILD_BUILDID='56'; SYSTEM_JOBATTEMPT='1'
      MAESTER300_CONNECTION='connection'; MAESTER300_CHECKOUT='none'; MAESTER300_MANIFEST='none'
    }
    $scope300=Get-JobScope
    $archiveTarget300=Get-Maester300ArchiveTarget -Name isolated -TenantId $tenant -SubscriptionId $subscription
    $job300=@{ Scope=$scope300; Target=$archiveTarget300; ClientId=$client; Root=$work; MailRecipient=''
      Flags=@{web='false';exchange='false';teams='false';azure='false';failOnFindings='false'} }
    $includeExchangeBool=$includeTeamsBool=$includeAzureBool=$teamsConnected=$false
    $useMaester300=$true; $graphAccessToken=$token
    $customProfile=Get-Maester300CustomProfile -ProjectRoot $work
    $runId=[guid]::NewGuid().ToString(); $outputFolder=$TestDrive
    $f.invoked=0
    function Get-MgContext { $context }
    function Get-AzContext { $az }
    function Get-Maester300PinnedCatalog { [pscustomobject]@{Tests=@([pscustomobject]@{Id='MT.1068';Service=@('Graph')})} }
    function Invoke-Maester300WithEngineEvidence { $f.invoked++ }
    $ast=[Management.Automation.Language.Parser]::ParseFile($runner,[ref]$null,[ref]$null)
    $block=$ast.Find({param($node)
      $node -is [Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -ceq '$useMaester300' -and
      $node.Clauses[0].Item2.Extent.Text.Contains('Invoke-Maester300WithEngineEvidence')
    },$true)
    $invoke=[scriptblock]::Create($block.Extent.Text)
    $scenario = $_
    switch ($scenario) {
      'changed role' { $context.Scopes+='Mail.Send' }
      'wrong attempt' { $env:SYSTEM_JOBATTEMPT='2' }
      'checkout drift' { Add-Content "$work/azure-pipelines.yml" 'drift' }
      'unavailable team' { $includeTeamsBool=$true }
      'bad exclusion' { $scope300.Plan.exclusionsSha256='e'*64 }
      'mail enabled' { $job300.MailRecipient='fixture' }
      'other build' { $env:BUILD_BUILDID='99' }
      'other revision' { $env:BUILD_DEFINITIONVERSION='8' }
      'workload change' { $includeAzureBool=$true }
      'malformed boolean' { $job300.Flags.exchange='invalid' }
      'additional custom' { Set-Content "$work/Custom/extra.ps1" 'fixture' }
      'other client' { $job300.ClientId=$principal }
    }
    if ($scenario -eq 'approved') {
      $log=(& $invoke 6>&1 | Out-String)
      $log | Should -Match 'MAESTER300_SCOPE='
      $log | Should -Not -Match "synthetic|private|$tenant|$client|Directory.Read.All"
      $f.invoked | Should -Be 1
      $f.archive | Should -Be 1
    } else {
      { & $invoke } | Should -Throw
      $f.invoked | Should -Be 0
      $f.archive | Should -Be 0
    }
  }
}

Describe 'Production trust boundary' {
  It 'denies a self-supplied dispatch packet before any ADO read' {
    Mock Invoke-WebRequest { throw 'unexpected read' }
    { & $verifier -Approval 'self' -Effective 'self' -EndpointStatement 'self' -QueueRequest @{method='POST'} -Proposal @{ version='3.0.0' } -AdoReadToken (ConvertTo-SecureString 'synthetic' -AsPlainText -Force) -MaesterPackagePath 'fixture' } |
      Should -Throw '*scope.approvalAuthorityUnavailable*'
    Should -Invoke Invoke-WebRequest -Times 0 -Exactly
  }

  It 'fails the actual runner before any installer, login or assessment without configured trust' {
    $values=@{TF_BUILD='True'; BUILD_REASON='Manual'; MAESTER300_APPROVAL='self'; MAESTER300_EFFECTIVE='self'
      MAESTER300_ARCHIVE_TENANT='11111111-1111-4111-8111-111111111111'; MAESTER300_ARCHIVE_SUBSCRIPTION='22222222-2222-4222-8222-222222222222'
      MAESTER300_ARCHIVE_NAME='isolated'; MAESTER300_ARCHIVE_ID='/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/isolated'}
    $saved=@{}
    try {
      Save-FixtureEnvironment $values
      { & $runner -MaesterVersion '3.0.0' -TenantId $values.MAESTER300_ARCHIVE_TENANT -SubscriptionId $values.MAESTER300_ARCHIVE_SUBSCRIPTION -StorageAccountName isolated } |
        Should -Throw '*scope.approvalAuthorityUnavailable*'
    } finally { foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key,$saved[$key]) } }
  }
}

Describe 'Selected 3.0 workload connection boundaries' {
  BeforeAll {
    $source = [IO.File]::ReadAllText($runner)
    $start = $source.IndexOf('if ($includeExchangeBool) {' + [char]10 + "  Write-Host 'Connecting to Exchange")
    $end = $source.IndexOf('$workingDirectory = Get-Location',$start)
    $calls = [scriptblock]::Create($source.Substring($start,$end-$start))
  }
  It 'uses only the bound workload connections for <_>' -ForEach @('both','Teams denied','Exchange denied','IPPS denied','domain missing') {
    $scenario=$_
    $useMaester300=$includeExchangeBool=$includeTeamsBool=$true
    $exoConnected=$teamsConnected=$ippsConnected=$false
    $tenantId='11111111-1111-4111-8111-111111111111'
    $clientId='22222222-2222-4222-8222-222222222222'
    $graphAccessToken='synthetic-bound'
    $trace=[Collections.Generic.List[string]]::new()
    function Get-AzAccessTokenPlainText { 'synthetic-workload' }
    function Invoke-MgGraphRequest {
      if ($scenario -ne 'domain missing') { @{value=@(@{id='fixture.invalid';isInitial=$true})} }
    }
    function Get-AzAccessToken { $trace.Add('fallback'); throw 'unauthorized fallback' }
    function Start-Sleep { $trace.Add('delay'); throw 'unexpected retry' }
    function Connect-ExchangeOnline {
      param($AccessToken,$Organization,$AppId,$ShowBanner)
      $trace.Add('Exchange')
      if ($Organization -cne 'fixture.invalid' -or $AppId -cne $clientId -or $scenario -eq 'Exchange denied') { throw 'private reply' }
    }
    function Connect-IPPSSession {
      param($AccessToken,$Organization,$AppId,$ShowBanner)
      $trace.Add('IPPS')
      if ($Organization -cne 'fixture.invalid' -or $AppId -cne $clientId -or $scenario -eq 'IPPS denied') { throw 'private reply' }
    }
    function Connect-MicrosoftTeams {
      param($TenantId,$AccessTokens)
      $trace.Add('Teams')
      if ($TenantId -cne '11111111-1111-4111-8111-111111111111' -or $AccessTokens[0] -cne 'synthetic-bound' -or
          $scenario -eq 'Teams denied') { throw 'private reply' }
    }
    if ($scenario -eq 'both') {
      $messages = (. $calls 6>&1 | Out-String)
      $messages | Should -Not -Match 'synthetic|private reply|token summary|token format'
      $trace | Should -Be @('Exchange','IPPS','Teams')
      ($exoConnected -and $ippsConnected -and $teamsConnected) | Should -BeTrue
    } else {
      { & $calls } | Should -Throw '*scope.workloadUnavailable*'
      $trace | Should -Not -Contain 'delay'
      $trace | Should -Not -Contain 'fallback'
      if ($scenario -eq 'domain missing') { $trace.Count | Should -Be 0 }
    }
  }
}
