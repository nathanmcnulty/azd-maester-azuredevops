#Requires -Version 7.6
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No owner or effective-access attestor has been qualified. These pins may
# only change in reviewed source. Neither queue parameters nor a digest sent
# with a packet are trust anchors.
function Get-ScopeSignerPins {
  @{ approval = @(); effective = @(); endpoint = @() }
}

function Get-ScopeHash([byte[]]$Bytes) {
  [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Read-ScopeJson([byte[]]$Bytes) {
  $json = [Text.UTF8Encoding]::new($false,$true).GetString($Bytes)
  $options = [Text.Json.JsonDocumentOptions]@{ AllowDuplicateProperties=$false; MaxDepth=12 }
  $document = [Text.Json.JsonDocument]::Parse($json, $options)
  try {
    if ($document.RootElement.ValueKind -ne 'Object') { throw 'scope.invalidDocument' }
    ConvertFrom-Json -InputObject $json -AsHashtable -DateKind String -Depth 12
  } finally { $document.Dispose() }
}

function Read-ScopeStatement($Envelope, $Purpose) {
  $pins = Get-ScopeSignerPins
  if (!$pins[$Purpose].Count) { throw "scope.$($Purpose)AuthorityUnavailable" }
  try {
    if ($Envelope -isnot [string] -or !$Envelope -or $Envelope.Length -gt 65536) { throw }
    $cms = [Security.Cryptography.Pkcs.SignedCms]::new()
    $cms.Decode([Convert]::FromBase64String($Envelope))
    if ($cms.Detached -or $cms.SignerInfos.Count -ne 1) { throw }
    $signer = $cms.SignerInfos[0]
    $certificate = $signer.Certificate
    $pin = Get-ScopeHash $certificate.RawData
    $now = [datetime]::UtcNow
    $uses = @($pins.Keys | Where-Object { $pin -cin $pins[$_] })
    if ($pin -cnotin $pins[$Purpose] -or $uses.Count -ne 1 -or
        $now -lt $certificate.NotBefore.ToUniversalTime() -or $now -ge $certificate.NotAfter.ToUniversalTime() -or
        $signer.DigestAlgorithm.Value -cne '2.16.840.1.101.3.4.2.1') { throw }
    # Direct certificate pins. No network chain discovery or interactive trust.
    $cms.CheckSignature($true)
    $data = Read-ScopeJson $cms.ContentInfo.Content
    Assert-ScopeEqual $data.kind "ado300.$Purpose.v1"
    @{ value=$data; digest=Get-ScopeHash $cms.ContentInfo.Content }
  } catch { throw "scope.$($Purpose)Unverified" }
}

function Assert-ScopeFields($Object,[string[]]$Names) {
  if ($Object -isnot [Collections.IDictionary] -or $Object.psbase.Count -ne $Names.Count) { throw 'scope.fields' }
  foreach ($name in $Names) {
    if ([array]::IndexOf([object[]]$Object.psbase.Keys,$name) -lt 0) {
      throw 'scope.fields'
    }
  }
}

function Assert-ScopeEqual($Actual,$Expected) {
  if ($Actual -isnot [string] -or $Expected -isnot [string] -or ![string]::Equals($Actual,$Expected,[StringComparison]::Ordinal)) {
    throw 'scope.bindingMismatch'
  }
}

function Assert-ScopeSet($Actual,$Expected) {
  if ($Actual -isnot [array] -or $Expected -isnot [array] -or !$Expected.Count -or $Actual.Count -ne $Expected.Count) { throw 'scope.setMismatch' }
  $set = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($value in $Expected) {
    if ($value -isnot [string] -or !$value -or !$set.Add($value)) { throw 'scope.invalidSet' }
  }
  foreach ($value in $Actual) {
    if ($value -isnot [string] -or !$set.Remove($value)) { throw 'scope.setMismatch' }
  }
}

function Assert-ScopeTime($Record,[long]$Lifetime) {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  if ($Record.issued -isnot [long] -or $Record.expires -isnot [long] -or
      $Record.issued -gt $now -or $Record.expires -le $now -or $Record.expires - $Record.issued -gt $Lifetime) {
    throw 'scope.stale'
  }
}

function Get-ScopeWorkloads($Plan) {
  'Graph'
  if ($Plan.exchange) { 'ExchangeOnline'; 'SecurityCompliance' }
  if ($Plan.teams) { 'Teams' }
  if ($Plan.azure) { 'Azure' }
}

function Assert-ScopeFiles($Plan) {
  $files = $Plan.files
  $required = @($Plan.yaml, 'scripts/Invoke-MaesterAzureDevOpsRun.ps1','scripts/Maester.AssessmentAuthorization.psm1',
    'scripts/Maester.CustomTests.psm1','scripts/Install-LockedModules.ps1','scripts/Maester.DriftInputs.psm1',
    'scripts/Maester.DriftRun.psm1','scripts/Maester.Assessment300.psm1','scripts/Maester.Scope300.psm1',
    'runtime-packages.lock.json','runtime-packages.maester300.lock.json','maester300-pester-ids.json')
  if ($files -isnot [Collections.IDictionary] -or $files.psbase.Count -gt 128) { throw 'scope.files' }
  $custom = @($files.psbase.Keys | Where-Object { $_ -cmatch '\ACustom/[A-Za-z0-9_./-]+\z' })
  if (!@($custom | Where-Object { $_ -like '*.Tests.ps1' }).Count) { throw 'scope.custom' }
  Assert-ScopeSet @($files.psbase.Keys) ($required + $custom)
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($path in $files.psbase.Keys) {
    if (!$seen.Add($path) -or $path -cmatch '(^|/)(\.{1,2}|\.git|)(/|$)|\.(?:/|$)' -or
        $files[$path] -isnot [string] -or $files[$path] -cnotmatch '\A[0-9a-f]{64}\z') { throw 'scope.fileBinding' }
  }
}

function Read-Maester300Scope {
  param([Parameter(Mandatory)][ValidateSet('dispatch','runtime',IgnoreCase=$false)][string]$Phase, $Approval, $Effective)
  $approved = Read-ScopeStatement $Approval approval
  $observed = Read-ScopeStatement $Effective effective
  $p = $approved.value
  $e = $observed.value
  Assert-ScopeFields $p @('kind','issued','expires','organization','organizationId','projectId','definitionId','revision',
    'definitionName','endpointId','repositoryId','ref','commit','yaml','files','parameters','connection','tenantId','clientId','principalId',
    'subscriptionId','storageId','storageName','exchange','teams','azure','failOnFindings','graphRoles','workloads',
    'authorizationSha256','exclusionsSha256','schedule')
  Assert-ScopeFields $e @('kind','issued','expires','approvalSha256','phase','tenantId','clientId','principalId','graphRoles',
    'workloads','authorizationSha256','buildId','attempt','tokenSha256')
  Assert-ScopeTime $p 86400
  Assert-ScopeTime $e 900
  Assert-ScopeEqual $e.phase $Phase
  Assert-ScopeEqual $e.approvalSha256 $approved.digest
  if ($e.issued -lt $p.issued) { throw 'scope.stale' }
  foreach ($key in 'organizationId','projectId','endpointId','repositoryId','tenantId','clientId','principalId','subscriptionId') {
    $id = [guid]::Empty
    if ($p[$key] -isnot [string] -or ![guid]::TryParseExact($p[$key],'D',[ref]$id) -or $id -eq [guid]::Empty) { throw 'scope.id' }
    Assert-ScopeEqual $p[$key] $id.ToString('D')
  }
  foreach ($key in 'tenantId','clientId','principalId','authorizationSha256') { Assert-ScopeEqual $e[$key] $p[$key] }
  foreach ($key in 'exchange','teams','azure','failOnFindings') {
    if ($p[$key] -isnot [bool]) { throw 'scope.flags' }
  }
  $formats = @{
    organization='\A[A-Za-z0-9][A-Za-z0-9-]{0,63}\z'; definitionName='\A[A-Za-z0-9 _.-]{1,128}\z'
    connection='\A[A-Za-z0-9 _.-]{1,128}\z'; ref='\Arefs/heads/[a-zA-Z0-9][a-zA-Z0-9_./-]*\z'
    commit='\A(?!0{40})[0-9a-f]{40}\z'; yaml='\A[A-Za-z0-9_./-]+\.ya?ml\z'
    storageName='\A[a-z0-9]{3,24}\z'; schedule='\A[0-9 ,*/-]{0,100}\z'
    authorizationSha256='\A(?!0{64})[a-f0-9]{64}\z'; exclusionsSha256='\A(?!0{64})[a-f0-9]{64}\z'
  }
  foreach ($key in $formats.Keys) {
    if ($p[$key] -isnot [string] -or $p[$key] -cnotmatch $formats[$key]) { throw 'scope.format' }
  }
  foreach ($key in 'definitionId','revision') {
    if ($p[$key] -isnot [long] -or $p[$key] -lt 1 -or $p[$key] -gt [int]::MaxValue) { throw 'scope.definition' }
  }
  if ($p.yaml.StartsWith('/') -or $p.ref -match '\.\.|//|/\.|\.(?:lock)?(?:/|$)|/$' -or $p.storageId -isnot [string] -or
      $p.storageId -cnotmatch "\A/subscriptions/$($p.subscriptionId)/resourceGroups/[A-Za-z0-9_.()-]{1,90}(?<!\.)/providers/Microsoft\.Storage/storageAccounts/$($p.storageName)\z") {
    throw 'scope.target'
  }
  Assert-ScopeFields $p.parameters @('maesterVersion','enableCustomTests','approvedCheckout','approvedManifest')
  Assert-ScopeEqual $p.parameters.maesterVersion '3.0.0'
  Assert-ScopeEqual $p.parameters.approvedCheckout 'none'
  Assert-ScopeEqual $p.parameters.approvedManifest 'none'
  if ($p.parameters.enableCustomTests -isnot [bool] -or $p.parameters.enableCustomTests) { throw 'scope.parameters' }
  Assert-ScopeSet $p.workloads @(Get-ScopeWorkloads $p)
  Assert-ScopeSet $e.workloads $p.workloads
  Assert-ScopeSet $e.graphRoles $p.graphRoles
  # A ceiling from the existing Minimal and Extended read profiles, never
  # a source of approval or a claim of sufficient permissions for 3.0.
  $ceiling = @(
    'DeviceManagementConfiguration.Read.All'
    'DeviceManagementManagedDevices.Read.All'
    'DeviceManagementRBAC.Read.All'
    'DeviceManagementServiceConfig.Read.All'
    'Directory.Read.All'
    'DirectoryRecommendations.Read.All'
    'IdentityRiskEvent.Read.All'
    'Policy.Read.All'
    'Policy.Read.ConditionalAccess'
    'PrivilegedAccess.Read.AzureAD'
    'ReportSettings.Read.All'
    'Reports.Read.All'
    'RoleEligibilitySchedule.Read.Directory'
    'RoleManagement.Read.All'
    'SecurityIdentitiesHealth.Read.All'
    'SecurityIdentitiesSensors.Read.All'
    'SharePointTenantSettings.Read.All'
    'ThreatHunting.Read.All'
    'UserAuthenticationMethod.Read.All'
  )
  foreach ($role in $p.graphRoles) {
    if ([array]::IndexOf($ceiling,$role) -lt 0) { throw 'scope.unapprovedRole' }
  }
  if ('Policy.Read.All' -cnotin $p.graphRoles) { throw 'scope.coreRole' }
  Assert-ScopeFiles $p
  if ($Phase -ceq 'dispatch') {
    foreach ($key in 'buildId','attempt','tokenSha256') { if ($null -ne $e[$key]) { throw 'scope.phase' } }
  } else {
    foreach ($key in 'buildId','attempt') {
      if ($e[$key] -isnot [string] -or $e[$key] -cnotmatch '\A[1-9][0-9]*\z') { throw 'scope.run' }
    }
    if ($e.tokenSha256 -isnot [string] -or $e.tokenSha256 -cnotmatch '\A[a-f0-9]{64}\z') { throw 'scope.token' }
  }
  @{ Plan=$p; Observed=$e; Approval=$approved.digest; Evidence=$observed.digest }
}

function Read-Maester300EndpointApproval {
  param($Scope,$EndpointApproval)
  $attestation = Read-ScopeStatement $EndpointApproval endpoint
  $proof = $attestation.value
  $plan = $Scope.Plan
  Assert-ScopeFields $proof @('kind','issued','expires','approvalSha256','endpointId','projectName','issuer','subject','audience','authorizedDefinitionId','resourceGroupScope','requestSha256')
  Assert-ScopeTime $proof 86400
  Assert-ScopeEqual $proof.approvalSha256 $Scope.Approval
  Assert-ScopeEqual $proof.endpointId $plan.endpointId
  Assert-ScopeEqual $proof.audience 'api://AzureADTokenExchange'
  Assert-ScopeEqual $proof.resourceGroupScope $plan.storageId.Substring(0,$plan.storageId.IndexOf('/providers/',[StringComparison]::Ordinal))
  if ($proof.requestSha256 -isnot [string] -or $proof.requestSha256 -cnotmatch '\A[0-9a-f]{64}\z') { throw 'scope.requestDigest' }
  if ($proof.issued -lt $plan.issued -or $proof.authorizedDefinitionId -isnot [long] -or
      $proof.authorizedDefinitionId -ne $plan.definitionId -or $proof.projectName -isnot [string] -or
      $proof.projectName -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9 _.-]{0,127}\z') { throw 'scope.endpointApproval' }

  # Mirror the two exact issuer/subject forms in the existing bootstrap.
  if ($proof.issuer -ceq "https://vstoken.dev.azure.com/$($plan.organizationId)") {
    Assert-ScopeEqual $proof.issuer "https://vstoken.dev.azure.com/$($plan.organizationId)"
    Assert-ScopeEqual $proof.subject "sc://$($plan.organization)/$($proof.projectName)/$($plan.connection)"
  } else {
    Assert-ScopeEqual $proof.issuer "https://login.microsoftonline.com/$($plan.tenantId)/v2.0"
    $suffix = "/sc/$($plan.organizationId)/$($plan.endpointId)"
    if ($proof.subject -isnot [string] -or $proof.subject -match '[\s\x00-\x1f\x7f]' -or
        $proof.subject.Length -le $suffix.Length -or !$proof.subject.EndsWith($suffix,[StringComparison]::Ordinal)) {
      throw 'scope.endpointSubject'
    }
  }
  $attestation
}

function Assert-Maester300Job {
  param($Scope,$Target,$ClientId,$Flags,$MailRecipient,$Root)
  $p = $Scope.Plan
  $job = @{
    TF_BUILD='True'; BUILD_REASON='Manual'; SYSTEM_COLLECTIONURI="https://dev.azure.com/$($p.organization)/"
    SYSTEM_TEAMPROJECTID=$p.projectId; SYSTEM_DEFINITIONID=[string]$p.definitionId; BUILD_DEFINITIONVERSION=[string]$p.revision
    BUILD_REPOSITORY_ID=$p.repositoryId; BUILD_REPOSITORY_PROVIDER='TfsGit'; BUILD_SOURCEBRANCH=$p.ref
    BUILD_SOURCEVERSION=$p.commit; BUILD_BUILDID=$Scope.Observed.buildId; SYSTEM_JOBATTEMPT=$Scope.Observed.attempt
    MAESTER300_CONNECTION=$p.connection; MAESTER300_CHECKOUT='none'; MAESTER300_MANIFEST='none'
  }
  foreach ($key in $job.Keys) {
    $actual = [Environment]::GetEnvironmentVariable($key)
    if ($key -eq 'TF_BUILD' -and $actual -ceq 'true') { continue }
    Assert-ScopeEqual $actual $job[$key]
  }
  Assert-ScopeEqual $ClientId $p.clientId
  Assert-ScopeEqual $Target.TenantId $p.tenantId
  Assert-ScopeEqual $Target.SubscriptionId $p.subscriptionId
  Assert-ScopeEqual $Target.ResourceId $p.storageId
  Assert-ScopeEqual $Target.Name $p.storageName
  Assert-ScopeEqual $MailRecipient ''
  Assert-ScopeEqual $Flags.web 'false'
  foreach ($key in 'exchange','teams','azure','failOnFindings') {
    Assert-ScopeEqual $Flags[$key] $p[$key].ToString().ToLowerInvariant()
  }

  # Check actual checkout bytes, including the explicit Pester profile. Never
  # regenerate expected digests from the workspace or normalize line endings.
  $head = @(& git -C $Root rev-parse --verify HEAD 2>$null)
  if ($LASTEXITCODE -ne 0 -or $head.Count -ne 1) { throw 'scope.checkout' }
  Assert-ScopeEqual $head[0] $p.commit
  foreach ($path in $p.files.psbase.Keys) {
    $file = Get-Item -LiteralPath (Join-Path $Root $path) -Force
    if ($file -isnot [IO.FileInfo] -or $file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'scope.checkout' }
    Assert-ScopeEqual (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant() $p.files[$path]
  }
  $custom = @(Get-ChildItem -LiteralPath (Join-Path $Root 'Custom') -Force -File -Recurse | ForEach-Object {
    [IO.Path]::GetRelativePath($Root,$_.FullName).Replace('\','/')
  })
  Assert-ScopeSet $custom @($p.files.psbase.Keys | Where-Object { $_.StartsWith('Custom/',[StringComparison]::Ordinal) })
}

function Assert-Maester300Access {
  param($Scope,$Context,$AzContext,[string]$GraphToken)
  $p = $Scope.Plan
  Assert-ScopeTime $p 86400
  Assert-ScopeTime $Scope.Observed 900
  Assert-ScopeEqual $AzContext.Account.Id $p.clientId
  Assert-ScopeEqual $AzContext.Tenant.Id $p.tenantId
  Assert-ScopeEqual $AzContext.Subscription.Id $p.subscriptionId
  Assert-ScopeEqual $Context.TenantId $p.tenantId
  Assert-ScopeEqual $Context.ClientId $p.clientId
  Assert-ScopeEqual $Context.Environment 'Global'
  Assert-ScopeEqual ([string]$Context.AuthType) 'UserProvidedAccessToken'
  Assert-ScopeEqual ([string]$Context.TokenCredentialType) 'UserProvidedAccessToken'
  if ($Context.Account) { throw 'scope.delegated' }
  Assert-ScopeSet $Context.Scopes $p.graphRoles
  # Require independent evidence for these very bytes. Local claim parsing
  # alone cannot authenticate a provider token or prove effective access.
  try {
    Assert-ScopeEqual (Get-ScopeHash ([Text.Encoding]::UTF8.GetBytes($GraphToken))) $Scope.Observed.tokenSha256
    if ($GraphToken -cnotmatch '\A[A-Za-z0-9_-]+\.([A-Za-z0-9_-]+)\.[A-Za-z0-9_-]+\z') { throw }
    $payload = $Matches[1].Replace('-','+').Replace('_','/')
    $claims = Read-ScopeJson ([Convert]::FromBase64String($payload.PadRight(4 * [math]::Ceiling($payload.Length / 4),'=')))
    Assert-ScopeEqual $claims.tid $p.tenantId
    Assert-ScopeEqual $claims.oid $p.principalId
    if ($claims.Contains('idtyp')) { Assert-ScopeEqual $claims.idtyp 'app' }
    if ($claims.Contains('scp') -or
        $claims.aud -isnot [string] -or [array]::IndexOf(@('https://graph.microsoft.com','https://graph.microsoft.com/','00000003-0000-0000-c000-000000000000'),$claims.aud) -lt 0) { throw }
    if (!$claims.Contains('appid') -and !$claims.Contains('azp')) { throw }
    foreach ($key in 'azp','appid') {
      if ($claims.Contains($key)) { Assert-ScopeEqual $claims[$key] $p.clientId }
    }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($claims.exp -isnot [long] -or $claims.nbf -isnot [long] -or $claims.exp -le $now -or $claims.nbf -gt $now) { throw }
    Assert-ScopeSet $claims.roles $p.graphRoles
  } catch { throw 'scope.graphTokenMismatch' }
}

function Assert-Maester300Selection {
  param($Scope,$Workloads,$Exclusions)
  Assert-ScopeSet $Workloads $Scope.Plan.workloads
  $ids = [string[]]@($Exclusions)
  Assert-ScopeSet $ids $ids
  [array]::Sort($ids,[StringComparer]::Ordinal)
  Assert-ScopeEqual (Get-ScopeHash ([Text.Encoding]::UTF8.GetBytes($ids -join "`n"))) $Scope.Plan.exclusionsSha256
}

function Get-Maester300ScopeReceipt {
  param($Scope)
  Assert-ScopeTime $Scope.Plan 86400
  Assert-ScopeTime $Scope.Observed 900
  [ordered]@{
    phase=$Scope.Observed.phase; approvalSha256=$Scope.Approval; effectiveSha256=$Scope.Evidence
    roleCount=$Scope.Plan.graphRoles.Count; workloadCount=$Scope.Plan.workloads.Count
    fileCount=$Scope.Plan.files.psbase.Count; exclusionsSha256=$Scope.Plan.exclusionsSha256
    expires=[math]::Min($Scope.Plan.expires,$Scope.Observed.expires)
  }
}

function Get-Maester300ScopeCatalog {
  param([string]$MaesterPackagePath)
  $bytes = [IO.File]::ReadAllBytes($MaesterPackagePath)
  $lock = Get-Content (Join-Path $PSScriptRoot '../runtime-packages.maester300.lock.json') -Raw | ConvertFrom-Json
  $pin = @($lock.packages | Where-Object name -CEQ Maester)
  if ($pin.Count -ne 1 -or $pin[0].version -cne '3.0.0' -or
      [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $pin[0].sha256) { throw 'dispatch.package' }
  $zip = [IO.Compression.ZipArchive]::new([IO.MemoryStream]::new($bytes))
  try {
    $reader = [IO.StreamReader]::new($zip.GetEntry('Maester.TestCatalog.json').Open())
    try { $catalog = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
  } finally { $zip.Dispose() }
  $catalog
}

Export-ModuleMember -Function Read-Maester300EndpointApproval, Get-Maester300ScopeCatalog, Read-Maester300Scope, Assert-Maester300Job, Assert-Maester300Access, Assert-Maester300Selection, Get-Maester300ScopeReceipt
