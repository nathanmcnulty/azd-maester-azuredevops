[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$IncludeExchange = 'false',

  [Parameter(Mandatory = $false)]
  [string]$IncludeTeams = 'false',

  [Parameter(Mandatory = $false)]
  [string]$IncludeAzure = 'false',

  [Parameter(Mandatory = $false)]
  [string]$IncludeWebApp = 'false',

  [Parameter(Mandatory = $false)]
  [string]$StorageAccountName,

  [Parameter(Mandatory = $false)]
  [string]$WebAppName,

  [Parameter(Mandatory = $false)]
  [string]$WebAppResourceGroup,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$ClientId,

  [Parameter(Mandatory = $false)]
  [string]$MailRecipient = '',

  [Parameter(Mandatory = $false)]
  [string]$MailSender = '',

  [Parameter(Mandatory = $false)]
  [string]$FailOnTestFailures = 'false'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertTo-Bool {
  param([Parameter(Mandatory = $true)][string]$Value)

  if ([string]::IsNullOrWhiteSpace($Value)) {
    return $false
  }

  return $Value.Trim().ToLower() -eq 'true'
}

function ConvertTo-PlainTextToken {
  param([Parameter(Mandatory = $true)]$TokenValue)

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

function Get-AzAccessTokenPlainText {
  param(
    [Parameter(Mandatory = $true)]
    [string]$ResourceUrl,

    [Parameter(Mandatory = $false)]
    [string]$Tenant
  )

  $tokenParams = @{
    ResourceUrl = $ResourceUrl
  }

  if (-not [string]::IsNullOrWhiteSpace($Tenant)) {
    $tokenParams['TenantId'] = $Tenant
  }

  $tokenResponse = Get-AzAccessToken @tokenParams -AsSecureString
  return (ConvertTo-PlainTextToken -TokenValue $tokenResponse.Token).Trim()
}

function Get-JwtTokenSummary {
  param([Parameter(Mandatory = $true)][string]$Token)

  $tokenText = [string]$Token
  $tokenText = $tokenText.Trim()

  $dotCount = ([regex]::Matches($tokenText, '\.')).Count
  if ($dotCount -lt 2) {
    return [pscustomobject]@{
      AppId    = ''
      Tid      = ''
      Aud      = ''
      IdType   = ''
      HasScp   = $false
      IsJwt    = $false
      Length   = $tokenText.Length
      DotCount = $dotCount
    }
  }

  try {
    Add-Type -AssemblyName System.IdentityModel.Tokens.Jwt -ErrorAction SilentlyContinue
    $tokenHandler = [System.IdentityModel.Tokens.Jwt.JwtSecurityTokenHandler]::new()
    $jwt = $tokenHandler.ReadJwtToken($tokenText)
    $claimMap = @{}
    foreach ($claim in $jwt.Claims) {
      if (-not $claimMap.ContainsKey($claim.Type)) {
        $claimMap[$claim.Type] = $claim.Value
      }
    }

    $appidClaim = if ($claimMap.ContainsKey('appid')) { [string]$claimMap['appid'] } else { '' }
    $tidClaim = if ($claimMap.ContainsKey('tid')) { [string]$claimMap['tid'] } else { '' }
    $idtypClaim = if ($claimMap.ContainsKey('idtyp')) { [string]$claimMap['idtyp'] } else { '' }
    $hasScpClaim = $claimMap.ContainsKey('scp') -and -not [string]::IsNullOrWhiteSpace([string]$claimMap['scp'])

    return [pscustomobject]@{
      AppId    = $appidClaim
      Tid      = $tidClaim
      Aud      = [string]$jwt.Audiences -join ','
      IdType   = $idtypClaim
      HasScp   = $hasScpClaim
      IsJwt    = $true
      Length   = $tokenText.Length
      DotCount = $dotCount
    }
  }
  catch {
    return [pscustomobject]@{
      AppId    = ''
      Tid      = ''
      Aud      = ''
      IdType   = ''
      HasScp   = $false
      IsJwt    = $false
      Length   = $tokenText.Length
      DotCount = $dotCount
    }
  }
}

function Compress-BytesToGzip {
  param(
    [Parameter(Mandatory = $true)]
    [byte[]]$InputBytes
  )

  $memStream = [System.IO.MemoryStream]::new()
  try {
    $gzipStream = [System.IO.Compression.GzipStream]::new($memStream, [System.IO.Compression.CompressionMode]::Compress, $true)
    try {
      $gzipStream.Write($InputBytes, 0, $InputBytes.Length)
    }
    finally {
      $gzipStream.Dispose()
    }
    return ,$memStream.ToArray()
  }
  finally {
    $memStream.Dispose()
  }
}

function Expand-GzipBytes {
  param(
    [Parameter(Mandatory = $true)]
    [byte[]]$CompressedBytes
  )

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

function Assert-PrivateAdoProjectAtPublication {
  $collectionUri = [string]$env:SYSTEM_COLLECTIONURI
  $projectIdOrName = if (-not [string]::IsNullOrWhiteSpace([string]$env:SYSTEM_TEAMPROJECTID)) {
    [string]$env:SYSTEM_TEAMPROJECTID
  }
  else {
    [string]$env:SYSTEM_TEAMPROJECT
  }
  $systemToken = [string]$env:SYSTEM_ACCESSTOKEN

  if ([string]::IsNullOrWhiteSpace($collectionUri) -or
      [string]::IsNullOrWhiteSpace($projectIdOrName) -or
      [string]::IsNullOrWhiteSpace($systemToken)) {
    throw 'assessment.projectPrivacyUnverified: SYSTEM_COLLECTIONURI, SYSTEM_TEAMPROJECT/ID, and SYSTEM_ACCESSTOKEN are required to verify Azure DevOps project visibility is private at publication.'
  }

  $baseUri = $collectionUri.TrimEnd('/')
  $projectEncoded = [System.Uri]::EscapeDataString($projectIdOrName)
  $uri = "$baseUri/_apis/projects/$($projectEncoded)?api-version=7.1"
  $project = Invoke-RestMethod -Method GET -Uri $uri -Headers @{ Authorization = "Bearer $systemToken" } -ErrorAction Stop
  $visibility = if ($project -and $project.PSObject.Properties['visibility']) { [string]$project.visibility } else { '' }
  if ($visibility -ine 'private') {
    throw "assessment.projectNotPrivate: Azure DevOps project '$projectIdOrName' has visibility '$visibility'. Refusing to publish private assessment reports."
  }
}

function Assert-PrivateStorageContainer {
  param(
    [Parameter(Mandatory = $true)]
    $StorageContext,

    [Parameter(Mandatory = $true)]
    [string]$ContainerName
  )

  $container = Get-AzStorageContainer -Name $ContainerName -Context $StorageContext -ErrorAction Stop
  $publicAccess = $null
  if ($container.PSObject.Properties['PublicAccess'] -and $null -ne $container.PublicAccess) {
    $publicAccess = [string]$container.PublicAccess
  }
  elseif ($container.PSObject.Properties['CloudBlobContainer'] -and $container.CloudBlobContainer -and
      $container.CloudBlobContainer.Properties -and $null -ne $container.CloudBlobContainer.Properties.PublicAccess) {
    $publicAccess = [string]$container.CloudBlobContainer.Properties.PublicAccess
  }

  if (-not [string]::IsNullOrWhiteSpace($publicAccess) -and $publicAccess -ine 'Off' -and $publicAccess -ine 'None') {
    throw "assessment.storageContainerNotPrivate: Container '$ContainerName' has PublicAccess='$publicAccess'. Refusing to publish private assessment reports."
  }
}

$assessmentStartedAt = [datetimeoffset]::UtcNow
if ($PSVersionTable.PSVersion -lt [version]'7.4') {
  throw 'PowerShell 7.4 or newer is required for Maester 3.0.0.'
}

Import-Module (Join-Path -Path $PSScriptRoot -ChildPath 'Maester.AssessmentEvidence.psm1') -Force -ErrorAction Stop

$includeExchangeBool = ConvertTo-Bool -Value $IncludeExchange
$includeTeamsBool = ConvertTo-Bool -Value $IncludeTeams
$includeAzureBool = ConvertTo-Bool -Value $IncludeAzure
$includeWebAppBool = ConvertTo-Bool -Value $IncludeWebApp
$failOnTestFailuresBool = ConvertTo-Bool -Value $FailOnTestFailures
$mailRecipientTrimmed = if ([string]::IsNullOrWhiteSpace($MailRecipient)) { '' } else { $MailRecipient.Trim() }
$mailSenderTrimmed = if ([string]::IsNullOrWhiteSpace($MailSender)) { '' } else { $MailSender.Trim() }
$includeMailSendBool = -not [string]::IsNullOrWhiteSpace($mailRecipientTrimmed)

if ($includeMailSendBool -and [string]::IsNullOrWhiteSpace($mailSenderTrimmed)) {
  throw 'assessment.mailSenderRequired: MailSender must be explicitly configured when MailRecipient is set.'
}
if ($includeWebAppBool -and ([string]::IsNullOrWhiteSpace($WebAppName) -or [string]::IsNullOrWhiteSpace($WebAppResourceGroup))) {
  throw 'assessment.webAppDestinationRequired'
}

$workingDirectory = Get-Location
$stagedArtifactFolder = Join-Path -Path $workingDirectory -ChildPath 'published-results'
if (Test-Path -LiteralPath $stagedArtifactFolder) {
  Remove-Item -LiteralPath $stagedArtifactFolder -Recurse -Force
}

Write-Host 'Installing hash-verified PowerShell modules...'
$lockPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'runtime-packages.lock.json'
$evidenceSource = Get-MaesterEvidenceSource -ScriptsRoot $PSScriptRoot -LockPath $lockPath
$lock = Get-Content -LiteralPath $lockPath -Raw -ErrorAction Stop | ConvertFrom-Json
$versions = @{}
foreach ($package in $lock.packages) { $versions[[string]$package.name] = [string]$package.version }
if (-not $versions.ContainsKey('Maester') -or $versions['Maester'] -cne '3.0.0') {
  throw 'Runtime package lock must pin Maester 3.0.0.'
}
$tempRoot = if ([string]::IsNullOrWhiteSpace($env:AGENT_TEMPDIRECTORY)) { [IO.Path]::GetTempPath() } else { $env:AGENT_TEMPDIRECTORY }
$moduleRoot = Join-Path $tempRoot "maester-modules-$([guid]::NewGuid().ToString('N'))"
& (Join-Path $PSScriptRoot 'Install-LockedModules.ps1') -LockPath $lockPath -DestinationRoot $moduleRoot
$env:PSModulePath = "$moduleRoot$([IO.Path]::PathSeparator)$env:PSModulePath"

$evidenceModules = [ordered]@{}
foreach ($name in @('PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Az.Storage', 'Microsoft.Graph.Authentication', 'Pester', 'Maester')) {
  if (-not $versions.ContainsKey($name)) { throw "Runtime package lock is missing '$name'." }
  Import-Module $name -RequiredVersion $versions[$name] -Force -ErrorAction Stop
  $loadedModule = Get-Module -Name $name | Where-Object { [string]$_.Version -ceq $versions[$name] } | Select-Object -First 1
  if (-not $loadedModule -or $loadedModule.Path -notlike "$moduleRoot*") {
    throw "Locked module '$name/$($versions[$name])' was not loaded from the verified isolated module root."
  }
  $evidenceModules[$name] = [string]$loadedModule.Version
}
if ($includeExchangeBool) {
  Import-Module ExchangeOnlineManagement -RequiredVersion $versions['ExchangeOnlineManagement'] -Force -ErrorAction Stop
  $evidenceModules['ExchangeOnlineManagement'] = $versions['ExchangeOnlineManagement']
}
if ($includeTeamsBool) {
  Import-Module MicrosoftTeams -RequiredVersion $versions['MicrosoftTeams'] -Force -ErrorAction Stop
  $evidenceModules['MicrosoftTeams'] = $versions['MicrosoftTeams']
}
if ($includeWebAppBool) {
  Import-Module Az.Websites -RequiredVersion $versions['Az.Websites'] -Force -ErrorAction Stop
  $evidenceModules['Az.Websites'] = $versions['Az.Websites']
}

if ([string]::IsNullOrWhiteSpace($env:idToken) -or [string]::IsNullOrWhiteSpace($env:servicePrincipalId) -or
    [string]::IsNullOrWhiteSpace($env:tenantId)) {
  throw 'Azure DevOps workload identity token was not supplied by the service connection.'
}
if ($env:tenantId -ine $TenantId) { throw 'Azure DevOps service connection tenant differs from the configured Maester tenant.' }
if ([string]::IsNullOrWhiteSpace($ClientId) -or $env:servicePrincipalId -ine $ClientId) {
  throw 'Azure DevOps service connection application differs from the configured Maester application.'
}
$serviceSubscriptionId = (& az account show --query id --output tsv --only-show-errors) -join ''
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($serviceSubscriptionId)) { throw 'Azure CLI did not return the service connection subscription.' }
if ([string]::IsNullOrWhiteSpace($SubscriptionId) -or $serviceSubscriptionId -ine $SubscriptionId) {
  throw 'Azure DevOps service connection subscription differs from the configured Maester subscription.'
}
Connect-AzAccount -ServicePrincipal -ApplicationId $env:servicePrincipalId -Tenant $env:tenantId `
  -FederatedToken $env:idToken -Subscription $serviceSubscriptionId -ErrorAction Stop | Out-Null

$azCtx = Get-AzContext -ErrorAction Stop
if ($includeAzureBool) {
  if (-not $azCtx -or -not $azCtx.Subscription -or $azCtx.Subscription.Id -ine $SubscriptionId -or
      -not $azCtx.Tenant -or $azCtx.Tenant.Id -ine $TenantId) {
    throw 'Azure context does not match the configured Maester tenant and subscription while IncludeAzure=true.'
  }
}
if ($azCtx -and $azCtx.Subscription) {
  Update-AzConfig -DefaultSubscriptionForLogin $azCtx.Subscription.Id -WarningAction SilentlyContinue | Out-Null
}

Write-Host 'Acquiring Microsoft Graph token and connecting...'
$graphAccessToken = Get-AzAccessTokenPlainText -ResourceUrl 'https://graph.microsoft.com' -Tenant $TenantId
$graphSecureToken = ConvertTo-SecureString -String $graphAccessToken -AsPlainText -Force
Connect-MgGraph -AccessToken $graphSecureToken -NoWelcome -ErrorAction Stop

$capabilityEvidence = Get-MaesterRuntimeCapabilities `
  -Context (Get-MgContext) `
  -IncludeMailSend $includeMailSendBool `
  -IncludeReportSettingsWrite $false

if ($includeExchangeBool) {
  Write-Host 'Connecting to Exchange Online with workload identity token...'
  $outlookToken = Get-AzAccessTokenPlainText -ResourceUrl 'https://outlook.office365.com' -Tenant $TenantId

  $exoOrganization = $null
  $domainsResponse = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/domains?$select=id,isInitial' -ErrorAction Stop
  if ($domainsResponse -and $domainsResponse.value) {
    $initialDomain = @($domainsResponse.value | Where-Object { $_.isInitial -eq $true }) | Select-Object -First 1
    if ($initialDomain -and $initialDomain.id) {
      $exoOrganization = $initialDomain.id
    }
  }

  $exoBaseArgs = @{
    AccessToken = $outlookToken
    ShowBanner  = $false
    ErrorAction = 'Stop'
  }
  if (-not [string]::IsNullOrWhiteSpace($ClientId)) {
    $exoBaseArgs['AppId'] = $ClientId
  }

  $exoConnected = $false
  $exoLastError = ''
  $exoMaxAttempts = 3
  $exoRetryDelay = 20
  for ($exoAttempt = 1; $exoAttempt -le $exoMaxAttempts; $exoAttempt++) {
    try {
      $connectedThisAttempt = $false

      if ($exoOrganization) {
        try {
          $argsWithOrg = @{} + $exoBaseArgs
          $argsWithOrg['Organization'] = $exoOrganization
          Connect-ExchangeOnline @argsWithOrg | Out-Null
          $connectedThisAttempt = $true
        }
        catch {
          Write-Verbose ("Exchange connection with Organization '{0}' failed. Retrying without Organization. Error: {1}" -f $exoOrganization, $_.Exception.Message)
        }
      }

      if (-not $connectedThisAttempt) {
        Connect-ExchangeOnline @exoBaseArgs | Out-Null
        $connectedThisAttempt = $true
      }

      if ($connectedThisAttempt) {
        $exoConnected = $true
        Write-Host 'Exchange Online connection established.'
        break
      }
    }
    catch {
      $exoLastError = $_.Exception.Message
      if ($exoAttempt -lt $exoMaxAttempts) {
        Write-Warning ("Exchange Online connection attempt {0}/{1} failed: {2}. Retrying in {3}s..." -f $exoAttempt, $exoMaxAttempts, $exoLastError, $exoRetryDelay)
        Start-Sleep -Seconds $exoRetryDelay
        $exoRetryDelay = [Math]::Min($exoRetryDelay * 2, 120)
      }
    }
  }

  if (-not $exoConnected) {
    throw "Exchange Online connection failed after $exoMaxAttempts attempts while IncludeExchange=true. Last error: $exoLastError"
  }

  $ippsConnectArgs = @{
    AccessToken = $outlookToken
    ShowBanner  = $false
    ErrorAction = 'Stop'
  }
  if (-not [string]::IsNullOrWhiteSpace($ClientId)) {
    $ippsConnectArgs['AppId'] = $ClientId
  }
  if ($exoOrganization) {
    $ippsConnectArgs['Organization'] = $exoOrganization
  }
  try {
    Connect-IPPSSession @ippsConnectArgs | Out-Null
    Write-Host 'Security & Compliance (IPPS) connection established.'
  }
  catch {
    throw "Security & Compliance (IPPS) connection failed while IncludeExchange=true. Error: $($_.Exception.Message)"
  }
}

if ($includeTeamsBool) {
  Write-Host 'Connecting to Microsoft Teams with workload identity tokens...'
  $teamsToken = Get-AzAccessTokenPlainText -ResourceUrl '48ac35b8-9aa8-4d74-927d-1f4a14a0b239' -Tenant $TenantId

  $graphTokenSummary = Get-JwtTokenSummary -Token $graphAccessToken
  $teamsTokenSummary = Get-JwtTokenSummary -Token $teamsToken
  Write-Host ("Teams token summary: Graph(idtyp={0}, appid={1}, aud={2}); Teams(idtyp={3}, appid={4}, aud={5})" -f $graphTokenSummary.IdType, $graphTokenSummary.AppId, $graphTokenSummary.Aud, $teamsTokenSummary.IdType, $teamsTokenSummary.AppId, $teamsTokenSummary.Aud)

  if (-not [string]::IsNullOrWhiteSpace($ClientId)) {
    if (-not [string]::IsNullOrWhiteSpace($graphTokenSummary.AppId) -and $graphTokenSummary.AppId -ine $ClientId) {
      throw ("Graph access token appid '{0}' does not match expected workload identity client id '{1}'." -f $graphTokenSummary.AppId, $ClientId)
    }
    if (-not [string]::IsNullOrWhiteSpace($teamsTokenSummary.AppId) -and $teamsTokenSummary.AppId -ine $ClientId) {
      throw ("Teams access token appid '{0}' does not match expected workload identity client id '{1}'." -f $teamsTokenSummary.AppId, $ClientId)
    }
  }

  $tokenAttempts = @(
    [pscustomobject]@{
      Name   = 'graph-resource-url'
      Tokens = @($graphAccessToken, $teamsToken)
    }
  )

  try {
    $legacyGraphToken = ConvertTo-PlainTextToken -TokenValue (Get-AzAccessToken -ResourceTypeName MSGraph).Token
    if (-not [string]::IsNullOrWhiteSpace($legacyGraphToken) -and $legacyGraphToken -ne $graphAccessToken) {
      $tokenAttempts += [pscustomobject]@{
        Name   = 'graph-resource-type'
        Tokens = @($legacyGraphToken, $teamsToken)
      }
    }
  }
  catch {
    Write-Verbose ("Could not acquire fallback Graph token via ResourceTypeName. Error: {0}" -f $_.Exception.Message)
  }

  $teamsConnected = $false
  $teamsLastError = ''
  $teamsConnectionModes = @(
    [pscustomobject]@{ Name = 'without-tenant'; UseTenant = $false },
    [pscustomobject]@{ Name = 'with-tenant'; UseTenant = $true }
  )

  foreach ($attempt in $tokenAttempts) {
    foreach ($mode in $teamsConnectionModes) {
      if ($mode.UseTenant -and [string]::IsNullOrWhiteSpace($TenantId)) {
        continue
      }

      try {
        if ($mode.UseTenant) {
          Connect-MicrosoftTeams -AccessTokens $attempt.Tokens -TenantId $TenantId -ErrorAction Stop | Out-Null
        }
        else {
          Connect-MicrosoftTeams -AccessTokens $attempt.Tokens -ErrorAction Stop | Out-Null
        }
        $teamsConnected = $true
        Write-Host ("Microsoft Teams connection established (token mode: {0}, auth mode: {1})." -f $attempt.Name, $mode.Name)
        break
      }
      catch {
        $teamsLastError = $_.Exception.Message
        Write-Warning ("Microsoft Teams connection attempt '{0}/{1}' failed: {2}" -f $attempt.Name, $mode.Name, $teamsLastError)
      }
    }

    if ($teamsConnected) {
      break
    }
  }

  if (-not $teamsConnected) {
    throw "Microsoft Teams connection failed while IncludeTeams=true. Non-interactive app auth requires a supported Teams directory role. Last error: $teamsLastError"
  }
}

$enabledWorkloads = @('Graph')
if ($includeExchangeBool) { $enabledWorkloads += @('ExchangeOnline', 'SecurityCompliance') }
if ($includeTeamsBool) { $enabledWorkloads += 'Teams' }
if ($includeAzureBool) { $enabledWorkloads += 'Azure' }

$excludedTestIds = Get-Maester300ExcludedTestIdsForDisabledWorkloads `
  -IncludeExchange $includeExchangeBool `
  -IncludeTeams $includeTeamsBool `
  -IncludeAzure $includeAzureBool

$runId = [guid]::NewGuid().ToString('D')
$rawOutputFolder = (New-Item -ItemType Directory -Path (Join-Path -Path $tempRoot -ChildPath "maester-raw-$runId") -Force).FullName
$resultsXmlPath = Join-Path -Path $rawOutputFolder -ChildPath 'test-results.xml'

$pesterConfiguration = New-PesterConfiguration
$pesterConfiguration.TestResult.Enabled = $true
$pesterConfiguration.TestResult.OutputFormat = 'JUnitXml'
$pesterConfiguration.TestResult.OutputPath = $resultsXmlPath

$emptyCustomPath = (New-Item -ItemType Directory -Path (Join-Path -Path $tempRoot -ChildPath "maester-empty-custom-$runId") -Force).FullName
$previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
$maesterOutput = @()
try {
  # Isolate drift discovery by default and bind selection to the generated workload configuration.
  [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [System.Management.Automation.Language.NullString]::Value, 'Process')
  Write-Host ("Running Maester 3.0.0 built-in tests (workloads: {0}; excluded tests: {1})..." -f ($enabledWorkloads -join ', '), $excludedTestIds.Count)
  # Pipelines must stay non-interactive; never allow device-code/browser auth prompts.
  $maesterInvokeParameters = @{
    Path                 = $emptyCustomPath
    PesterConfiguration  = $pesterConfiguration
    OutputFolder         = $rawOutputFolder
    OutputFolderFileName = 'assessment'
    Config               = @{ Metadata = @{ RunId = $runId } }
    ExcludeTestId        = $excludedTestIds
    SkipPack             = $true
    SkipGraphConnect     = $true
    NonInteractive       = $true
    NoLogo               = $true
    DisableTelemetry     = $true
    SkipVersionCheck     = $true
    PassThru             = $true
    OutputMode           = 'Plain'
    WarningAction        = 'SilentlyContinue'
  }
  $maesterOutput = @(Invoke-Maester @maesterInvokeParameters 2>&1)
}
finally {
  $restoreDriftRoot = if ($null -eq $previousDriftRoot) { [System.Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
  [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoreDriftRoot, 'Process')
  Remove-Item -LiteralPath $emptyCustomPath -Recurse -Force -ErrorAction SilentlyContinue
}

# Validate decoded run identity, row types, enabled workload coverage, JUnit cases,
# and exact HTML/JSON/JUnit byte snapshots BEFORE any external publication or staging.
$verifiedReportBytes = $null
$verifiedJsonBytes = $null
$verifiedJunitBytes = $null
$assessmentEvidence = Get-MaesterAssessmentEvidence `
  -Output $maesterOutput `
  -RunId $runId `
  -OutputDirectory $rawOutputFolder `
  -JunitPath $resultsXmlPath `
  -ExpectedTenantIds @($TenantId) `
  -EnabledWorkloads $enabledWorkloads `
  -VerifiedReportBytes ([ref]$verifiedReportBytes) `
  -VerifiedJsonBytes ([ref]$verifiedJsonBytes) `
  -VerifiedJunitBytes ([ref]$verifiedJunitBytes)

Write-Host ("Assessment counts: Total={0}; Passed={1}; Failed={2}; Error={3}; Investigate={4}; Skipped={5}; NotRun={6}" -f `
  $assessmentEvidence.Counts.TotalCount, `
  $assessmentEvidence.Counts.PassedCount, `
  $assessmentEvidence.Counts.FailedCount, `
  $assessmentEvidence.Counts.ErrorCount, `
  $assessmentEvidence.Counts.InvestigateCount, `
  $assessmentEvidence.Counts.SkippedCount, `
  $assessmentEvidence.Counts.NotRunCount)

$timestamp = [datetimeoffset]::UtcNow.ToString('yyyyMMdd-HHmmss')
$archiveBlobName = "maester-report-$timestamp-$($runId.Replace('-', '')).html.gz"
$archiveGzipBytes = Compress-BytesToGzip -InputBytes $verifiedReportBytes
$archiveGzipSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($archiveGzipBytes)).ToLowerInvariant()
$assessmentEvidence['ArchiveGzipSha256'] = $archiveGzipSha256

$tempPublishDir = (New-Item -ItemType Directory -Path (Join-Path -Path $tempRoot -ChildPath "maester-publish-$runId") -Force).FullName
$tempLatestHtmlPath = Join-Path -Path $tempPublishDir -ChildPath 'latest.html'
$tempArchiveGzipPath = Join-Path -Path $tempPublishDir -ChildPath $archiveBlobName
[IO.File]::WriteAllBytes($tempLatestHtmlPath, $verifiedReportBytes)
[IO.File]::WriteAllBytes($tempArchiveGzipPath, $archiveGzipBytes)

$publication = [ordered]@{
  Archive     = 'Disabled'
  ArchiveBlob = $archiveBlobName
  Latest      = 'Disabled'
  WebApp      = 'Disabled'
  Mail        = 'Disabled'
}

try {
  # Verify ADO project privacy at publication time (covers scheduled runs, not just setup).
  Assert-PrivateAdoProjectAtPublication

  # Stage ONLY the evidence-accepted byte snapshots FIRST so a staging failure
  # never leaves storage 'latest' advanced without staged ADO artifacts.
  New-Item -Path $stagedArtifactFolder -ItemType Directory -Force | Out-Null
  $stagedReportPath = Join-Path -Path $stagedArtifactFolder -ChildPath 'assessment.html'
  $stagedLatestPath = Join-Path -Path $stagedArtifactFolder -ChildPath 'latest.html'
  $stagedJsonPath = Join-Path -Path $stagedArtifactFolder -ChildPath 'assessment.json'
  $stagedJunitPath = Join-Path -Path $stagedArtifactFolder -ChildPath 'test-results.xml'
  $stagedArchivePath = Join-Path -Path $stagedArtifactFolder -ChildPath $archiveBlobName
  $stagedReceiptPath = Join-Path -Path $stagedArtifactFolder -ChildPath 'assessment-evidence.json'

  [IO.File]::WriteAllBytes($stagedReportPath, $verifiedReportBytes)
  [IO.File]::WriteAllBytes($stagedLatestPath, $verifiedReportBytes)
  [IO.File]::WriteAllBytes($stagedJsonPath, $verifiedJsonBytes)
  [IO.File]::WriteAllBytes($stagedJunitPath, $verifiedJunitBytes)
  [IO.File]::WriteAllBytes($stagedArchivePath, $archiveGzipBytes)

  if (-not [string]::IsNullOrWhiteSpace($StorageAccountName)) {
    Write-Host "Uploading verified reports to private storage account '$StorageAccountName' (archive content verified before latest)..."
    $storageContext = New-AzStorageContext -StorageAccountName $StorageAccountName -UseConnectedAccount

    Assert-PrivateStorageContainer -StorageContext $storageContext -ContainerName 'archive'
    Assert-PrivateStorageContainer -StorageContext $storageContext -ContainerName 'latest'

    # Publish immutable archive FIRST and verify downloaded archive bytes BEFORE advancing latest.
    Set-AzStorageBlobContent -File $tempArchiveGzipPath -Container 'archive' -Blob $archiveBlobName -Context $storageContext -Force -ErrorAction Stop | Out-Null
    $verifiedArchiveDownloadPath = Join-Path -Path $tempPublishDir -ChildPath 'verify-archive.html.gz'
    Get-AzStorageBlobContent -Container 'archive' -Blob $archiveBlobName -Destination $verifiedArchiveDownloadPath -Context $storageContext -Force -ErrorAction Stop | Out-Null
    $downloadedArchiveBytes = [IO.File]::ReadAllBytes($verifiedArchiveDownloadPath)
    $downloadedArchiveSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($downloadedArchiveBytes)).ToLowerInvariant()
    if ($downloadedArchiveSha -cne $archiveGzipSha256) {
      throw "assessment.archiveUploadDigestMismatch: Uploaded archive '$archiveBlobName' SHA-256 '$downloadedArchiveSha' disagreed with expected '$archiveGzipSha256'."
    }
    $downloadedArchiveExpandedSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData((Expand-GzipBytes -CompressedBytes $downloadedArchiveBytes))).ToLowerInvariant()
    if ($downloadedArchiveExpandedSha -cne [string]$assessmentEvidence.ReportSha256) {
      throw "assessment.archiveUploadContentMismatch: Decompressed uploaded archive '$archiveBlobName' SHA-256 '$downloadedArchiveExpandedSha' disagreed with expected '$($assessmentEvidence.ReportSha256)'."
    }
    $publication.Archive = 'Published'

    Set-AzStorageBlobContent -File $tempLatestHtmlPath -Container 'latest' -Blob 'latest.html' -Context $storageContext -Force -ErrorAction Stop | Out-Null
    $verifiedLatestDownloadPath = Join-Path -Path $tempPublishDir -ChildPath 'verify-latest.html'
    Get-AzStorageBlobContent -Container 'latest' -Blob 'latest.html' -Destination $verifiedLatestDownloadPath -Context $storageContext -Force -ErrorAction Stop | Out-Null
    $downloadedLatestSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($verifiedLatestDownloadPath))).ToLowerInvariant()
    if ($downloadedLatestSha -cne [string]$assessmentEvidence.ReportSha256) {
      throw "assessment.latestUploadDigestMismatch: Uploaded 'latest.html' SHA-256 '$downloadedLatestSha' disagreed with expected '$($assessmentEvidence.ReportSha256)'."
    }
    $publication.Latest = 'Published'
  }
  else {
    Write-Warning 'StorageAccountName was not provided. Skipping report upload to Azure Storage.'
  }

  if ($includeWebAppBool) {
    Write-Host "Publishing verified report snapshot to Web App '$WebAppName'..."
    $webPackageDir = Join-Path -Path $tempPublishDir -ChildPath 'webapp-package'
    New-Item -Path $webPackageDir -ItemType Directory -Force | Out-Null
    [IO.File]::WriteAllBytes((Join-Path -Path $webPackageDir -ChildPath 'index.html'), $verifiedReportBytes)

    $zipPath = Join-Path -Path $tempPublishDir -ChildPath 'webapp-latest.zip'
    Compress-Archive -Path (Join-Path -Path $webPackageDir -ChildPath '*') -DestinationPath $zipPath -Force

    Publish-AzWebApp -ResourceGroupName $WebAppResourceGroup -Name $WebAppName -ArchivePath $zipPath -Force -ErrorAction Stop | Out-Null
    $publication.WebApp = 'Published'
  }

  # Never send inline from Invoke-Maester before the health gate passes.
  # Use Send-Maester300Mail (-CreateBodyOnly + direct Graph sendMail) with explicit approved sender.
  if ($includeMailSendBool) {
    $mailResult = Send-Maester300Mail `
      -MaesterResults $maesterOutput[0] `
      -Recipient $mailRecipientTrimmed `
      -SenderUserId $mailSenderTrimmed
    $publication.Mail = $mailResult.Status
  }

  $receipt = [ordered]@{
    SchemaVersion   = 1
    Kind            = 'MaesterAzureDevOpsAssessment'
    BuildId         = [string]$env:BUILD_BUILDID
    PipelineId      = [string]$env:SYSTEM_DEFINITIONID
    RepositoryId    = [string]$env:BUILD_REPOSITORY_ID
    SourceCommitSha = ([string]$env:BUILD_SOURCEVERSION).ToLowerInvariant()
    TenantId        = [string]$TenantId
    ClientId        = [string]$ClientId
    SubscriptionId  = [string]$SubscriptionId
    StartedAt       = $assessmentStartedAt.ToString('o')
    CompletedAt     = [datetimeoffset]::UtcNow.ToString('o')
    Source          = $evidenceSource
    Runtime         = [ordered]@{
      PowerShell   = $PSVersionTable.PSVersion.ToString()
      DotNet       = [Environment]::Version.ToString()
      Edition      = $PSVersionTable.PSEdition
      OS           = [System.Runtime.InteropServices.RuntimeInformation]::OSDescription
      Architecture = [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()
      Modules      = $evidenceModules
    }
    Permissions     = $capabilityEvidence
    Assessment      = $assessmentEvidence
    Publication     = $publication
  }
  $receiptJson = $receipt | ConvertTo-Json -Depth 8
  [IO.File]::WriteAllText($stagedReceiptPath, $receiptJson, [System.Text.UTF8Encoding]::new($false))

  # Release ADO artifact and JUnit publishers ONLY after verified staging and receipt write complete.
  Write-Host '##vso[task.setvariable variable=MAESTER_EVIDENCE_ACCEPTED]true'
}
finally {
  Remove-Item -LiteralPath $rawOutputFolder -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $tempPublishDir -Recurse -Force -ErrorAction SilentlyContinue
}

$failureCount = $assessmentEvidence.Counts.FailedCount
if ($failureCount -gt 0) {
  $failureMessage = "$failureCount Maester test(s) failed."
  if ($failOnTestFailuresBool) {
    Write-Host "AZD_MAESTER_RESULT=FINDINGS;FAILED=$failureCount"
    throw $failureMessage
  }

  Write-Warning "$failureMessage Continuing because FailOnTestFailures=false."
}

Write-Host 'Maester pipeline run completed successfully.'
Write-Host "Staged Results XML: $stagedJunitPath"
Write-Host "Staged Latest HTML: $stagedLatestPath"
Write-Host "Staged Archive gzip: $stagedArchivePath"
