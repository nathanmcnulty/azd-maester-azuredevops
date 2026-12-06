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
      AppId  = ''
      Tid    = ''
      Aud    = ''
      IdType = ''
      HasScp = $false
      IsJwt  = $false
      Length = $tokenText.Length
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

    $appidClaim = ''
    if ($claimMap.ContainsKey('appid')) {
      $appidClaim = [string]$claimMap['appid']
    }

    $tidClaim = ''
    if ($claimMap.ContainsKey('tid')) {
      $tidClaim = [string]$claimMap['tid']
    }

    $idtypClaim = ''
    if ($claimMap.ContainsKey('idtyp')) {
      $idtypClaim = [string]$claimMap['idtyp']
    }

    $hasScpClaim = $claimMap.ContainsKey('scp') -and -not [string]::IsNullOrWhiteSpace([string]$claimMap['scp'])

    return [pscustomobject]@{
      AppId  = $appidClaim
      Tid    = $tidClaim
      Aud    = [string]$jwt.Audiences -join ','
      IdType = $idtypClaim
      HasScp = $hasScpClaim
      IsJwt  = $true
      Length = $tokenText.Length
      DotCount = $dotCount
    }
  }
  catch {
    return [pscustomobject]@{
      AppId  = ''
      Tid    = ''
      Aud    = ''
      IdType = ''
      HasScp = $false
      IsJwt  = $false
      Length = $tokenText.Length
      DotCount = $dotCount
    }
  }
}

function Compress-FileToGzip {
  param(
    [Parameter(Mandatory = $true)]
    [string]$InputFilePath,

    [Parameter(Mandatory = $true)]
    [string]$OutputFilePath
  )

  $inputBytes = [System.IO.File]::ReadAllBytes($InputFilePath)
  $outputDirectory = Split-Path -Path $OutputFilePath -Parent
  if (-not (Test-Path -Path $outputDirectory)) {
    New-Item -Path $outputDirectory -ItemType Directory -Force | Out-Null
  }

  $outStream = [System.IO.File]::Open($OutputFilePath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
  try {
    $gzipStream = New-Object System.IO.Compression.GzipStream($outStream, [System.IO.Compression.CompressionMode]::Compress)
    try {
      $gzipStream.Write($inputBytes, 0, $inputBytes.Length)
    }
    finally {
      $gzipStream.Dispose()
    }
  }
  finally {
    $outStream.Dispose()
  }
}

$assessmentStartedAt = [datetimeoffset]::UtcNow
if ($PSVersionTable.PSVersion -lt [version]'7.4') {
  throw 'PowerShell 7.4 or newer is required for Maester 3.0.0.'
}

Import-Module (Join-Path -Path $PSScriptRoot -ChildPath 'Maester.AssessmentEvidence.psm1') -Force -ErrorAction Stop

$includeExchangeBool = ConvertTo-Bool -Value $IncludeExchange
$includeTeamsBool = ConvertTo-Bool -Value $IncludeTeams
$includeWebAppBool = ConvertTo-Bool -Value $IncludeWebApp
$failOnTestFailuresBool = ConvertTo-Bool -Value $FailOnTestFailures
$mailRecipientTrimmed = if ([string]::IsNullOrWhiteSpace($MailRecipient)) { '' } else { $MailRecipient.Trim() }
$includeMailSendBool = -not [string]::IsNullOrWhiteSpace($mailRecipientTrimmed)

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

$azCtx = Get-AzContext -ErrorAction SilentlyContinue
if ($azCtx -and $azCtx.Subscription) {
  Update-AzConfig -DefaultSubscriptionForLogin $azCtx.Subscription.Id -WarningAction SilentlyContinue | Out-Null
}

Write-Host 'Acquiring Microsoft Graph token and connecting...'
$graphAccessToken = Get-AzAccessTokenPlainText -ResourceUrl 'https://graph.microsoft.com' -Tenant $TenantId
$graphSecureToken = ConvertTo-SecureString -String $graphAccessToken -AsPlainText -Force
Connect-MgGraph -AccessToken $graphSecureToken -NoWelcome

$capabilityEvidence = Get-MaesterRuntimeCapabilities `
  -Context (Get-MgContext) `
  -IncludeMailSend $includeMailSendBool `
  -IncludeReportSettingsWrite $false

if ($includeExchangeBool) {
  Write-Host 'Connecting to Exchange Online with workload identity token...'
  $outlookToken = Get-AzAccessTokenPlainText -ResourceUrl 'https://outlook.office365.com' -Tenant $TenantId

  $exoOrganization = $null
  try {
    $domainsResponse = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/domains?$select=id,isInitial'
    if ($domainsResponse -and $domainsResponse.value) {
      $initialDomain = @($domainsResponse.value | Where-Object { $_.isInitial -eq $true }) | Select-Object -First 1
      if ($initialDomain -and $initialDomain.id) {
        $exoOrganization = $initialDomain.id
      }
    }
  }
  catch {
    Write-Warning ("Could not resolve tenant initial domain for Exchange. Error: {0}" -f $_.Exception.Message)
  }

  $exoBaseArgs = @{
    AccessToken = $outlookToken
    ShowBanner  = $false
  }
  if (-not [string]::IsNullOrWhiteSpace($ClientId)) {
    $exoBaseArgs['AppId'] = $ClientId
  }

  $exoConnected = $false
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
      if ($exoAttempt -lt $exoMaxAttempts) {
        Write-Warning ("Exchange Online connection attempt {0}/{1} failed: {2}. Retrying in {3}s..." -f $exoAttempt, $exoMaxAttempts, $_.Exception.Message, $exoRetryDelay)
        Start-Sleep -Seconds $exoRetryDelay
        $exoRetryDelay = [Math]::Min($exoRetryDelay * 2, 120)
      }
      else {
        Write-Warning ("Exchange Online connection failed after {0} attempts. Exchange-related tests may be skipped. Last error: {1}" -f $exoMaxAttempts, $_.Exception.Message)
      }
    }
  }

  if ($exoConnected) {
    try {
      $ippsConnectArgs = @{
        AccessToken = $outlookToken
        ShowBanner  = $false
      }
      if (-not [string]::IsNullOrWhiteSpace($ClientId)) {
        $ippsConnectArgs['AppId'] = $ClientId
      }
      if ($exoOrganization) {
        $ippsConnectArgs['Organization'] = $exoOrganization
      }
      Connect-IPPSSession @ippsConnectArgs | Out-Null

      Write-Host 'Security & Compliance (IPPS) connection established.'
    }
    catch {
      Write-Warning ("Security & Compliance (IPPS) connection failed. Compliance-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
    }
  }
}

if ($includeTeamsBool) {
  Write-Host 'Connecting to Microsoft Teams with workload identity tokens...'
  try {
    $teamsToken = Get-AzAccessTokenPlainText -ResourceUrl '48ac35b8-9aa8-4d74-927d-1f4a14a0b239' -Tenant $TenantId

    $graphTokenSummary = Get-JwtTokenSummary -Token $graphAccessToken
    $teamsTokenSummary = Get-JwtTokenSummary -Token $teamsToken
    Write-Host ("Teams token summary: Graph(idtyp={0}, appid={1}, aud={2}); Teams(idtyp={3}, appid={4}, aud={5})" -f $graphTokenSummary.IdType, $graphTokenSummary.AppId, $graphTokenSummary.Aud, $teamsTokenSummary.IdType, $teamsTokenSummary.AppId, $teamsTokenSummary.Aud)
    Write-Host ("Teams token format: GraphIsJwt={0}, TeamsIsJwt={1}, GraphLength={2}, TeamsLength={3}, GraphDots={4}, TeamsDots={5}" -f $graphTokenSummary.IsJwt, $teamsTokenSummary.IsJwt, $graphTokenSummary.Length, $teamsTokenSummary.Length, $graphTokenSummary.DotCount, $teamsTokenSummary.DotCount)

    if (-not [string]::IsNullOrWhiteSpace($ClientId)) {
      if (-not [string]::IsNullOrWhiteSpace($graphTokenSummary.AppId) -and $graphTokenSummary.AppId -ne $ClientId) {
        Write-Warning ("Graph access token appid '{0}' does not match expected workload identity client id '{1}'." -f $graphTokenSummary.AppId, $ClientId)
      }
      if (-not [string]::IsNullOrWhiteSpace($teamsTokenSummary.AppId) -and $teamsTokenSummary.AppId -ne $ClientId) {
        Write-Warning ("Teams access token appid '{0}' does not match expected workload identity client id '{1}'." -f $teamsTokenSummary.AppId, $ClientId)
      }
    }

    $tokenAttempts = @(
      [pscustomobject]@{
        Name   = 'graph-resource-url'
        Tokens = @($graphAccessToken, $teamsToken)
      }
    )

    $legacyGraphToken = $null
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
    $teamsConnectionModes = @(
      [pscustomobject]@{
        Name = 'without-tenant'
        UseTenant = $false
      },
      [pscustomobject]@{
        Name = 'with-tenant'
        UseTenant = $true
      }
    )

    foreach ($attempt in $tokenAttempts) {
      foreach ($mode in $teamsConnectionModes) {
        if ($mode.UseTenant -and [string]::IsNullOrWhiteSpace($TenantId)) {
          continue
        }

        try {
          if ($mode.UseTenant) {
            Connect-MicrosoftTeams -AccessTokens $attempt.Tokens -TenantId $TenantId | Out-Null
          }
          else {
            Connect-MicrosoftTeams -AccessTokens $attempt.Tokens | Out-Null
          }
          $teamsConnected = $true
          Write-Host ("Microsoft Teams connection established (token mode: {0}, auth mode: {1})." -f $attempt.Name, $mode.Name)
          break
        }
        catch {
          Write-Warning ("Microsoft Teams connection attempt '{0}/{1}' failed: {2}" -f $attempt.Name, $mode.Name, $_.Exception.Message)
        }
      }

      if ($teamsConnected) {
        break
      }
    }

    if (-not $teamsConnected) {
      Write-Warning 'Microsoft Teams connection failed. Teams-related tests may be skipped. Non-interactive app auth requires a supported Teams directory role (for example Teams Administrator or Teams Communications Administrator).'
    }
  }
  catch {
    Write-Warning ("Microsoft Teams connection failed. Teams-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
  }
}

$workingDirectory = Get-Location
$outputFolder = Join-Path -Path $workingDirectory -ChildPath 'test-results'
if (-not (Test-Path -Path $outputFolder)) {
  New-Item -Path $outputFolder -ItemType Directory -Force | Out-Null
}

$resultsXmlPath = Join-Path -Path $outputFolder -ChildPath 'test-results.xml'
$reportPath = Join-Path -Path $outputFolder -ChildPath 'assessment.html'
$latestHtmlPath = Join-Path -Path $outputFolder -ChildPath 'latest.html'

$pesterConfiguration = New-PesterConfiguration
$pesterConfiguration.TestResult.Enabled = $true
$pesterConfiguration.TestResult.OutputFormat = 'JUnitXml'
$pesterConfiguration.TestResult.OutputPath = $resultsXmlPath

$emptyCustomPath = (New-Item -ItemType Directory -Path (Join-Path -Path $tempRoot -ChildPath "maester-empty-custom-$([guid]::NewGuid().ToString('N'))") -Force).FullName
$previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
$maesterOutput = @()
try {
  # Isolate drift discovery by default and run only the built-in Maester 3.0.0 catalog.
  [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [System.Management.Automation.Language.NullString]::Value, 'Process')
  Write-Host 'Running Maester 3.0.0 built-in tests...'
  # Pipelines must stay non-interactive; never allow device-code/browser auth prompts.
  $maesterInvokeParameters = @{
    Path                = $emptyCustomPath
    PesterConfiguration = $pesterConfiguration
    OutputHtmlFile      = $reportPath
    Config              = @{}
    SkipPack            = $true
    NonInteractive      = $true
    NoLogo              = $true
    DisableTelemetry    = $true
    SkipVersionCheck    = $true
    PassThru            = $true
    OutputMode          = 'Plain'
    WarningAction       = 'SilentlyContinue'
  }
  $maesterOutput = @(Invoke-Maester @maesterInvokeParameters)
}
finally {
  $restoreDriftRoot = if ($null -eq $previousDriftRoot) { [System.Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
  [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoreDriftRoot, 'Process')
  Remove-Item -LiteralPath $emptyCustomPath -Recurse -Force -ErrorAction SilentlyContinue
}

# Validate typed outcomes, qualifying core controls (MT.1068/MT.1069), JUnit
# compatibility, and deterministic HTML report binding BEFORE promoting reports.
$assessmentEvidence = Get-MaesterAssessmentEvidence -Output $maesterOutput -JunitPath $resultsXmlPath -ReportPath $reportPath
Write-Host ("Assessment counts: Total={0}; Passed={1}; Failed={2}; Error={3}; Investigate={4}; Skipped={5}; NotRun={6}" -f `
  $assessmentEvidence.Counts.TotalCount, `
  $assessmentEvidence.Counts.PassedCount, `
  $assessmentEvidence.Counts.FailedCount, `
  $assessmentEvidence.Counts.ErrorCount, `
  $assessmentEvidence.Counts.InvestigateCount, `
  $assessmentEvidence.Counts.SkippedCount, `
  $assessmentEvidence.Counts.NotRunCount)

Copy-Item -LiteralPath $reportPath -Destination $latestHtmlPath -Force -ErrorAction Stop
Write-Host "Selected verified Maester HTML report: $(Split-Path -Path $reportPath -Leaf)"

$publication = [ordered]@{
  Archive = 'Disabled'
  Latest  = 'Disabled'
  WebApp  = 'Disabled'
  Mail    = 'Disabled'
}

$timestamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
$archiveGzipPath = Join-Path -Path $outputFolder -ChildPath "maester-report-$timestamp.html.gz"
Compress-FileToGzip -InputFilePath $latestHtmlPath -OutputFilePath $archiveGzipPath

if (-not [string]::IsNullOrWhiteSpace($StorageAccountName)) {
  Write-Host "Uploading reports to storage account '$StorageAccountName'..."
  $storageContext = New-AzStorageContext -StorageAccountName $StorageAccountName -UseConnectedAccount

  Set-AzStorageBlobContent -File $latestHtmlPath -Container 'latest' -Blob 'latest.html' -Context $storageContext -Force -ErrorAction Stop | Out-Null
  $publication.Latest = 'Published'
  Set-AzStorageBlobContent -File $archiveGzipPath -Container 'archive' -Blob (Split-Path -Path $archiveGzipPath -Leaf) -Context $storageContext -Force -ErrorAction Stop | Out-Null
  $publication.Archive = 'Published'
}
else {
  Write-Warning 'StorageAccountName was not provided. Skipping report upload to Azure Storage.'
}

if ($includeWebAppBool -and -not [string]::IsNullOrWhiteSpace($WebAppName) -and -not [string]::IsNullOrWhiteSpace($WebAppResourceGroup)) {
  Write-Host "Publishing latest report to Web App '$WebAppName'..."
  $webPackageDir = Join-Path -Path $outputFolder -ChildPath 'webapp-package'
  if (Test-Path -Path $webPackageDir) {
    Remove-Item -Path $webPackageDir -Recurse -Force
  }
  New-Item -Path $webPackageDir -ItemType Directory -Force | Out-Null

  Copy-Item -Path $latestHtmlPath -Destination (Join-Path -Path $webPackageDir -ChildPath 'index.html') -Force

  $zipPath = Join-Path -Path $outputFolder -ChildPath 'webapp-latest.zip'
  if (Test-Path -Path $zipPath) {
    Remove-Item -Path $zipPath -Force
  }
  Compress-Archive -Path (Join-Path -Path $webPackageDir -ChildPath '*') -DestinationPath $zipPath -Force

  Publish-AzWebApp -ResourceGroupName $WebAppResourceGroup -Name $WebAppName -ArchivePath $zipPath -Force -ErrorAction Stop | Out-Null
  $publication.WebApp = 'Published'
}
elseif ($includeWebAppBool) {
  throw 'assessment.webAppDestinationRequired'
}

# Never send inline from Invoke-Maester before the health gate passes.
if ($includeMailSendBool) {
  $assessmentResult = @($maesterOutput | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Tests'] })[0]
  Send-MtMail -MaesterResults $assessmentResult -Recipient $mailRecipientTrimmed -UserId $mailRecipientTrimmed -ErrorAction Stop | Out-Null
  $publication.Mail = 'Sent'
}

# Serialize sanitized assessment evidence receipt alongside the private report artifact.
$receipt = [ordered]@{
  SchemaVersion = 1
  Kind          = 'MaesterAzureDevOpsAssessment'
  BuildId       = [string]$env:BUILD_BUILDID
  StartedAt     = $assessmentStartedAt.ToString('o')
  CompletedAt   = [datetimeoffset]::UtcNow.ToString('o')
  Source        = $evidenceSource
  Runtime       = [ordered]@{
    PowerShell   = $PSVersionTable.PSVersion.ToString()
    DotNet       = [Environment]::Version.ToString()
    Edition      = $PSVersionTable.PSEdition
    OS           = [System.Runtime.InteropServices.RuntimeInformation]::OSDescription
    Architecture = [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()
    Modules      = $evidenceModules
  }
  Permissions   = $capabilityEvidence
  Assessment    = $assessmentEvidence
  Publication   = $publication
}
$receipt | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path -Path $outputFolder -ChildPath 'assessment-evidence.json') -Encoding utf8 -ErrorAction Stop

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
Write-Host "Results XML: $resultsXmlPath"
Write-Host "Latest HTML: $latestHtmlPath"
Write-Host "Archive gzip: $archiveGzipPath"
