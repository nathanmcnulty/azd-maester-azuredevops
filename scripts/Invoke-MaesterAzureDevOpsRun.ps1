#Requires -Version 7.6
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
  [string]$FailOnTestFailures = 'false',

  [Parameter(Mandatory = $false)]
  [switch]$EnableApprovedDrift,

  [ValidateSet('2.2.0', '3.0.0')]
  [string]$MaesterVersion = '2.2.0',

  [Parameter(Mandatory = $false)]
  [string]$DriftInputRoot,

  [Parameter(Mandatory = $false)]
  [string]$DriftExpectedBaselineManifestSha256,

  [Parameter(Mandatory = $false)]
  [string]$DriftExpectedTenantId,

  [Parameter(Mandatory = $false)]
  [string]$DriftEnvironment,

  [Parameter(Mandatory = $false)]
  [string]$DriftRunId,

  [Parameter(Mandatory = $false)]
  [string]$DriftProducerId,

  [Parameter(Mandatory = $false)]
  [string]$DriftProducerRevision,

  [Parameter(Mandatory = $false)]
  [ValidateRange(1, 60)]
  [int]$DriftMaxAgeMinutes = 30,

  [Parameter(Mandatory = $false)]
  [switch]$EnableCustomTests
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Maester.AssessmentAuthorization.psm1') -ErrorAction Stop

function Repair-MaesterRecommendationDiscovery {
  param([Parameter(Mandatory)][string]$TestsPath)
  $ErrorActionPreference = 'Stop'
  # The locked suite swallows denied discovery and can also lose flattened Graph results.
  # Patch only the private copy and verify the complete source before and after.
  $path = Join-Path $TestsPath 'Maester/Entra/Test-EntraRecommendations.Tests.ps1'
  $file = Get-Item -LiteralPath $path
  if ($file -isnot [IO.FileInfo] -or $file.LinkType) { throw 'assessment.recommendationSourceInvalid' }
  $source = [IO.File]::ReadAllText($path).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  $encoding = [Text.UTF8Encoding]::new($false)
  $originalHash = '5EDD5EEF9CA44CFDB8CA3A7E874B412B2659F5C17E7C3AF08D1799E29F5F294D'
  $patchedHash = '55223C90250D8BDEC6DA9AC1886092C4935CD7EC670CF19B8CBB9A0CF6BB073A'
  $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source)))
  if ($hash -cne $originalHash) { throw 'assessment.recommendationSourceUnrecognized' }
  $beforeDiscovery = @'
BeforeDiscovery {
    try {
        $EntraRecommendationsResponse = Invoke-MtGraphRequest -DisableCache -ApiVersion beta -RelativeUri 'directory/recommendations?$expand=impactedResources' -OutputType Hashtable
        $EntraRecommendations = @($EntraRecommendationsResponse.value)
        Write-Verbose "Found $($EntraRecommendations.Count) Entra recommendations"
    } catch {
        Write-Verbose 'Authentication needed. Please call Connect-MgGraph.'
    }
}
'@
  $afterDiscovery = @'
BeforeDiscovery {
    $graph = [uri](Get-MgEnvironment -Name (Get-MgContext).Environment -ErrorAction Stop).GraphEndpoint
    if (-not $graph.IsAbsoluteUri -or $graph.Scheme -cne 'https') {
        throw 'assessment.recommendationEndpointInvalid'
    }
    $path = '/beta/directory/recommendations'
    $uri = [uri]::new($graph, $path + '?$expand=impactedResources')
    $seenPages = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $seenIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $EntraRecommendations = @(
        do {
            if (-not $seenPages.Add($uri.AbsoluteUri)) { throw 'assessment.recommendationPageRepeated' }
            $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType Hashtable -ErrorAction Stop
            if ($page -isnot [Collections.IDictionary] -or $page['value'] -isnot [array]) {
                throw 'assessment.recommendationResponseInvalid'
            }
            foreach ($recommendation in $page['value']) {
                if ($recommendation -isnot [Collections.IDictionary] -or
                    $recommendation['id'] -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($recommendation['id']) -or
                    -not $seenIds.Add($recommendation['id']) -or
                    $recommendation['displayName'] -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($recommendation['displayName']) -or
                    $recommendation['status'] -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($recommendation['status'])) {
                    throw 'assessment.recommendationRecordInvalid'
                }
                $recommendation
            }
            $next = $page['@odata.nextLink']
            $uri = $null
            if ($page.Contains('@odata.nextLink') -and
                ($next -isnot [string] -or -not [uri]::TryCreate($next, [UriKind]::Absolute, [ref]$uri) -or
                 $uri.Scheme -cne 'https' -or $uri.Authority -ine $graph.Authority -or
                 $uri.UserInfo -or $uri.Fragment -or $uri.AbsolutePath -cne $path)) {
                throw 'assessment.recommendationContinuationInvalid'
            }
        } while ($uri)
    )
}
'@
  $source = $source.Replace($beforeDiscovery, $afterDiscovery).Replace(
    '-ForEach $EntraRecommendations {', '-ForEach $EntraRecommendations -AllowNullOrEmptyForEach {')
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source))) -cne $patchedHash) {
    throw 'assessment.recommendationPatchInvalid'
  }
  if ($file.IsReadOnly) { $file.IsReadOnly = $false }
  [IO.File]::WriteAllText($path, $source, $encoding)
}

function Repair-Maester22MdiDiscovery {
  param([Parameter(Mandatory)][string]$TestsPath)
  $ErrorActionPreference = 'Stop'
  # Patch only the reviewed Maester 2.2.0 test in the invocation-owned copy.
  $mdi = 'Maester/Defender/Test-MtMdiHealthIssues.Tests.ps1'
  $original = '178842316bd94c8ef400a0a7f3a64ad8f04664c84085bdd46ae49ec8d8983395'
  $effective = '88daa4ec3546de41c434e0b59c025cd088baae56b02ad0ec75ccbc6b94016729'
  $mdiPath = Join-Path $TestsPath $mdi
  $file = Get-Item -LiteralPath $mdiPath
  if ($file -isnot [IO.FileInfo] -or $file.LinkType -or $file.Length -gt 1MB) { throw 'assessment.mdiSourceInvalid' }
  $bytes = [IO.File]::ReadAllBytes($mdiPath)
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $original) {
    throw 'assessment.mdiSourceUnrecognized'
  }
  $encoding = [Text.UTF8Encoding]::new($false)
  $mdiSource = $encoding.GetString($bytes)

  # Invoke-MtGraphRequest enumerates value, so its output cannot distinguish a
  # successful empty collection from an absent response. Read the same Graph
  # resource as HTTP, keeping paging and the populated test body.
  $mdiDiscovery = @'
BeforeDiscovery {
    function Stop-MdiDiscovery([string]$Reason) {
        Write-Host "custom.mdiDiagnostic reason=$Reason"
        throw "custom.mdi.$Reason"
    }

    function Assert-MdiJsonKeys([System.Text.Json.JsonElement]$Element) {
        if ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
            $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($property in $Element.EnumerateObject()) {
                if (-not $keys.Add($property.Name)) { throw 'ambiguousObject' }
                Assert-MdiJsonKeys $property.Value
            }
        } elseif ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) {
            foreach ($member in $Element.EnumerateArray()) { Assert-MdiJsonKeys $member }
        }
    }

    try {
        $environment = (Get-MgContext -ErrorAction Stop).Environment
        if ($environment -isnot [string] -or [string]::IsNullOrWhiteSpace($environment)) { throw 'invalidGraphEnvironment' }
        $graphEndpoint = (Get-MgEnvironment -Name $environment -ErrorAction Stop).GraphEndpoint
        $endpoint = $null
        if ($graphEndpoint -isnot [string] -or -not [uri]::TryCreate($graphEndpoint, [UriKind]::Absolute, [ref]$endpoint) -or
            $endpoint.Scheme -cne 'https' -or $endpoint.UserInfo -or $endpoint.Query -or
            $endpoint.Fragment -or $endpoint.AbsolutePath -cne '/') { throw 'invalidGraphEndpoint' }
        $path = '/beta/security/identities/healthIssues'
        $uri = [uri]::new($endpoint, $path)
    } catch {
        Stop-MdiDiscovery 'graphContext'
    }
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $MdiAllHealthIssues = [System.Collections.Generic.List[object]]::new()
    do {
        if ($seen.Count -ge 256) { Stop-MdiDiscovery 'pageLimit' }
        if (-not $seen.Add($uri.AbsoluteUri)) { Stop-MdiDiscovery 'invalidNextLink' }
        $httpStatus = $null
        try {
            $response = Invoke-MgGraphRequest -Method GET -Uri $uri -Headers @{ ConsistencyLevel = 'eventual' } `
                -OutputType HttpResponseMessage -StatusCodeVariable httpStatus -SkipHttpErrorCheck -Verbose:$false -Debug:$false -ErrorAction Stop
        } catch [System.Net.Http.HttpRequestException], [System.OperationCanceledException], [System.TimeoutException] {
            Stop-MdiDiscovery 'transport'
        } catch {
            if ($_.CategoryInfo.Category -eq 'AuthenticationError') { Stop-MdiDiscovery 'sdkAuthentication' }
            Stop-MdiDiscovery 'request'
        }
        try {
            # The SDK can return a string for text/plain even in raw response mode.
            if ($response -is [System.Net.Http.HttpResponseMessage]) { $httpStatus = [int]$response.StatusCode }
            $reason = switch ($httpStatus) {
                200 { $null }
                401 { 'http401' }
                403 { 'http403' }
                404 { 'http404' }
                429 { 'http429' }
                { $_ -ge 500 -and $_ -le 599 } { 'http5xx' }
                $null { 'missingResponse' }
                default { 'httpUnexpected' }
            }
            if ($reason) { Stop-MdiDiscovery $reason }
            if ($response -isnot [System.Net.Http.HttpResponseMessage]) { Stop-MdiDiscovery 'invalidResponseType' }
            try { $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() }
            catch { Stop-MdiDiscovery 'responseRead' }
            $document = $null
            try {
                $document = [System.Text.Json.JsonDocument]::Parse($body)
                Assert-MdiJsonKeys $document.RootElement
                $page = ConvertFrom-Json -InputObject $body -AsHashtable -NoEnumerate -ErrorAction Stop
            } catch { Stop-MdiDiscovery 'invalidJson' }
            finally { if ($document) { $document.Dispose() } }
        } finally {
            if ($response -is [System.Net.Http.HttpResponseMessage]) { $response.Dispose() }
        }
        if ($page -isnot [System.Collections.IDictionary] -or $page['value'] -isnot [array]) {
            Stop-MdiDiscovery 'invalidCollection'
        }
        # A wire property named Keys can shadow the dictionary property.
        foreach ($property in $page.GetEnumerator()) {
            $key = $property.Key
            if ([string]::Equals($key, 'error', [StringComparison]::OrdinalIgnoreCase) -or
                ([string]::Equals($key, '@odata.nextLink', [StringComparison]::OrdinalIgnoreCase) -and
                 -not [string]::Equals($key, '@odata.nextLink', [StringComparison]::Ordinal))) {
                Stop-MdiDiscovery 'invalidCollection'
            }
        }
        foreach ($issue in $page['value']) {
            if ($issue -isnot [System.Collections.IDictionary] -or
                $issue['displayName'] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue['displayName']) -or
                $issue['status'] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue['status']) -or
                $issue['severity'] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue['severity'])) {
                Stop-MdiDiscovery 'invalidIssue'
            }
            $MdiAllHealthIssues.Add($issue)
        }
        $next = $null
        if ($page.Contains('@odata.nextLink') -and
            ($page['@odata.nextLink'] -isnot [string] -or
             -not [uri]::TryCreate($page['@odata.nextLink'], [UriKind]::Absolute, [ref]$next) -or
             $next.Scheme -cne 'https' -or $next.Authority -ine $endpoint.Authority -or
             $next.AbsolutePath -cne $path -or $next.UserInfo -or $next.Fragment)) {
            Stop-MdiDiscovery 'invalidNextLink'
        }
        $uri = $next
    } while ($uri)

'@
  $mdiEmpty = @'
if ($MdiAllHealthIssues.Count -eq 0) {
    Write-Host 'custom.mdiDiagnostic reason=confirmedEmpty'
    Describe "Defender for Identity health issues" -Tag "Maester", "Defender", "MDI", "MT.1059" {
        It "MT.1059: MDI Health Issues - empty collection" -Tag "MT.1059" {
            Add-MtTestResultDetail -SkippedBecause Custom -SkippedCustomReason 'Microsoft Graph returned an empty Defender for Identity health issues collection.'
        }
    }
}
'@
  $bodyStart = $mdiSource.IndexOf('    $MdiHealthIssues =', [StringComparison]::Ordinal)
  $crlf = "`r`n"
  $mdiBody = $mdiSource.Substring($bodyStart).Replace('-ForEach $MdiHealthIssuesGrouped {',
    '-ForEach $MdiHealthIssuesGrouped -AllowNullOrEmptyForEach:($MdiAllHealthIssues.Count -eq 0) {')
  $resultStart = '        #region Add detailed test description'
  $unknownStatus = @'
        # Graph can return a future status. Preserve a genuine open finding, but
        # do not report an issue resolved when its only unresolved state is unknown.
        if ('Open' -notin $_.Group.status -and
            @($_.Group.status | Where-Object { $_ -notin @('Open', 'Closed', 'Dismissed', 'Suppressed') }).Count -gt 0) {
            Add-MtTestResultDetail -SkippedBecause Custom -SkippedCustomReason 'Microsoft Graph returned an unrecognized Defender for Identity health issue status.'
            return
        }

'@
  $mdiBody = $mdiBody.Replace($resultStart, $unknownStatus.Replace("`r`n", "`n").Replace("`n", $crlf) + $crlf + $resultStart)
  $mdiSource = $mdiDiscovery.Replace("`r`n", "`n").Replace("`n", $crlf) + $crlf + $mdiBody +
    $crlf + $mdiEmpty.Replace("`r`n", "`n").Replace("`n", $crlf) + $crlf

  $patched = $encoding.GetBytes($mdiSource)
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($patched)) -ine $effective) {
    throw 'assessment.mdiPatchInvalid'
  }
  if ($file.IsReadOnly) { $file.IsReadOnly = $false }
  [IO.File]::WriteAllBytes($mdiPath, $patched)
}

function Copy-MaesterRecommendationSuite {
  param([Parameter(Mandatory)][string]$SourcePath, [Parameter(Mandatory)][string]$StageRoot)

  $source = Get-Item -LiteralPath $SourcePath -ErrorAction Stop
  if ($source.LinkType -or (Get-ChildItem -LiteralPath $SourcePath -Recurse -Force -ErrorAction Stop |
      Where-Object LinkType | Select-Object -First 1)) {
    throw 'assessment.recommendationSuiteContainsLink'
  }
  $testPath = Join-Path $StageRoot 'maester-tests'
  Copy-Item -LiteralPath $SourcePath -Destination $testPath -Recurse -Force -ErrorAction Stop
  Repair-MaesterRecommendationDiscovery -TestsPath $testPath
  $testPath
}

function ConvertTo-Bool {
  param([Parameter(Mandatory = $true)][string]$Value)

  if ([string]::IsNullOrWhiteSpace($Value)) {
    return $false
  }

  return $Value.Trim().ToLower() -eq 'true'
}

function Assert-ApprovedDriftCliOptions {
  param(
    [Parameter(Mandatory = $true)][bool]$Enabled,
    [Parameter(Mandatory = $true)][System.Collections.IDictionary]$BoundParameters,
    [string]$InputRoot,
    [string]$ExpectedBaselineManifestSha256,
    [string]$ExpectedTenantId,
    [string]$ConfiguredTenantId,
    [string]$Environment,
    [string]$RunId,
    [string]$ProducerId,
    [string]$ProducerRevision,
    [string]$StorageAccountName,
    [string]$MailRecipient,
    [bool]$IncludeWebApp
  )

  $driftParameterNames = @(
    'DriftInputRoot', 'DriftExpectedBaselineManifestSha256', 'DriftExpectedTenantId',
    'DriftEnvironment', 'DriftRunId', 'DriftProducerId', 'DriftProducerRevision',
    'DriftMaxAgeMinutes'
  )
  if (-not $Enabled) {
    foreach ($name in $driftParameterNames) {
      if ($BoundParameters.ContainsKey($name)) { throw 'drift.optionsRequireEnablement' }
    }
    return
  }

  foreach ($value in @($InputRoot, $ExpectedBaselineManifestSha256, $ExpectedTenantId, $ConfiguredTenantId, $Environment, $RunId, $ProducerId, $ProducerRevision)) {
    if ([string]::IsNullOrWhiteSpace($value)) { throw 'drift.optionsIncomplete' }
  }
  if ($ExpectedBaselineManifestSha256 -cnotmatch '^[0-9a-f]{64}\z' -or $ProducerRevision -cnotmatch '^[0-9a-f]{40}\z') {
    throw 'drift.optionsInvalid'
  }
  if (-not [string]::Equals($ExpectedTenantId, $ConfiguredTenantId, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'drift.tenantConfigurationMismatch'
  }
  if (-not [string]::IsNullOrWhiteSpace($MailRecipient) -or $IncludeWebApp) {
    throw 'drift.publishingAudienceUnsupported'
  }
  if ([string]::IsNullOrWhiteSpace($StorageAccountName)) { throw 'drift.storageDestinationRequired' }
  if ($StorageAccountName -cnotmatch '^[a-z0-9]{3,24}\z') { throw 'drift.storageDestinationInvalid' }
}

function Assert-ApprovedDriftOutputScope {
  param(
    [Parameter(Mandatory = $true)][string]$RunRoot,
    [Parameter(Mandatory = $true)][AllowEmptyString()][AllowNull()][string[]]$WorkspaceRoots
  )
  function Resolve-DriftPhysicalPath {
    param([string]$Path, [string]$Base, [int]$LinkDepth = 0)

    $pathRoot = [IO.Path]::GetPathRoot($Path)
    if ($pathRoot) {
      if (-not [IO.Path]::IsPathFullyQualified($Path)) { throw 'drift.outputPathUnresolved' }
      $current = $pathRoot
      $Path = $Path.Substring($pathRoot.Length)
    } else {
      $current = $Base
    }

    $separators = [char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    foreach ($part in $Path.Split($separators, [StringSplitOptions]::RemoveEmptyEntries)) {
      if ($part -ceq '.') { continue }
      if ($part -ceq '..') {
        $parent = [IO.Path]::GetDirectoryName($current)
        if ($parent) { $current = $parent }
        continue
      }

      $candidate = [IO.Path]::Combine($current, $part)
      try { $attributes = [IO.File]::GetAttributes($candidate) }
      catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
        $current = $candidate
        continue
      }
      if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
        # Read the raw link target. Normalizing '..' before following earlier
        # links can change the directory reached by the filesystem.
        $target = [IO.DirectoryInfo]::new($candidate).LinkTarget
        if (-not $target -or $LinkDepth -ge 40) { throw 'drift.outputPathUnresolved' }
        $current = Resolve-DriftPhysicalPath -Path $target -Base $current -LinkDepth ($LinkDepth + 1)
      } else {
        $current = $candidate
      }
    }
    return $current
  }

  $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($RunRoot))
  $physicalRoot = Resolve-DriftPhysicalPath $root
  $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  foreach ($workspace in $WorkspaceRoots) {
    if ([string]::IsNullOrWhiteSpace($workspace)) { continue }
    $boundary = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($workspace))
    $prefix = $boundary.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $physicalBoundary = Resolve-DriftPhysicalPath $boundary
    $physicalPrefix = $physicalBoundary.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    if ([string]::Equals($root, $boundary, $comparison) -or $root.StartsWith($prefix, $comparison) -or
        [string]::Equals($physicalRoot, $physicalBoundary, $comparison) -or $physicalRoot.StartsWith($physicalPrefix, $comparison)) {
      throw 'drift.outputInsideWorkspace'
    }
  }
}

function Remove-ApprovedDriftRunRoot {
  if (-not $EnableApprovedDrift -or $null -eq $approvedDriftRun) { return }
  Remove-DriftOwnedDirectory `
    -Path $approvedDriftRun.Root `
    -Parent $approvedDriftRun.Parent `
    -LeafPattern ('^' + [regex]::Escape($approvedDriftRun.Leaf) + '\z')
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

function Initialize-MaesterPipelineOutputFolder {
  param([Parameter(Mandatory)][string]$Path)

  if (-not (Test-Path -LiteralPath $Path)) {
    New-Item -Path $Path -ItemType Directory -ErrorAction Stop | Out-Null
  }
  $folder = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
  if (-not $folder.PSIsContainer -or ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      (Get-ChildItem -LiteralPath $folder.FullName -Force -ErrorAction Stop | Select-Object -First 1)) {
    throw 'The Maester test-results directory must be an empty, ordinary directory for this execution.'
  }
  return $folder.FullName
}

function Get-VerifiedMaesterFindingCount {
  param([object[]]$Output, [int]$PesterExitCode, [string]$ResultPath)

  if (-not (Test-Path -LiteralPath $ResultPath -PathType Leaf)) {
    throw 'The required Maester test result file was not generated.'
  }
  $xmlFile = Get-Item -LiteralPath $ResultPath -Force -ErrorAction Stop
  if ($xmlFile.Length -eq 0 -or ($xmlFile.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'The current Maester test result file must be a nonempty, ordinary file.'
  }
  $streamErrorCount = @($Output | Where-Object { $_ -is [Management.Automation.ErrorRecord] }).Count
  if ($streamErrorCount -gt 0) {
    throw "Maester emitted $streamErrorCount execution error record(s) on the error stream."
  }
  if ($Output.Count -ne 1 -or $null -eq $Output[0] -or
      -not [string]::Equals($Output[0].PSObject.Properties['CurrentVersion']?.Value, '2.2.0', [StringComparison]::Ordinal) -or
      -not [string]::Equals($Output[0].PSObject.Properties['EndOfJson']?.Value, 'EndOfJson', [StringComparison]::Ordinal)) {
    throw 'Maester did not return a single complete locked assessment.'
  }

  $assessment = $Output[0]
  $tests = @($assessment.Tests)
  if ($assessment.ErrorCount -is [int] -and $assessment.ErrorCount -gt 0) {
    throw "Maester returned $($assessment.ErrorCount) structured execution error(s)."
  }
  if ($assessment.Result -cnotin 'Passed', 'Failed' -or $assessment.ErrorCount -isnot [int] -or $assessment.ErrorCount -ne 0 -or
      $tests.Count -eq 0 -or $tests.Count -ne $assessment.TotalCount) {
    throw 'Maester returned an incomplete assessment or execution errors.'
  }

  $assertionCount = 0
  $findingCount = 0
  $passedCount = 0
  $investigateCount = 0
  $skippedCount = 0
  $notRunCount = 0
  foreach ($test in $tests) {
    $errors = @($test.ErrorRecord | Where-Object { $null -ne $_ })
    if ($errors.Count -gt 0) {
      $permittedRecords = switch -CaseSensitive ($test.Result) {
        'Failed' { 'PesterAssertionFailed' }
        'Investigate' { 'PesterAssertionFailed'; 'PesterTestInconclusive'; 'PesterTestSkipped' }
        'Skipped' { 'PesterTestSkipped' }
      }
      if (@($errors | Where-Object {
        $_ -isnot [Management.Automation.ErrorRecord] -or $_.FullyQualifiedErrorId -cnotin $permittedRecords
      }).Count -gt 0) {
        throw 'Maester encountered a test execution error in an assessment row.'
      }
      if (@($errors | Where-Object FullyQualifiedErrorId -CEQ 'PesterAssertionFailed').Count -gt 0) {
        $assertionCount++
      }
    }
    switch -CaseSensitive ($test.Result) {
      'Failed' {
        if ($errors.Count -eq 0) { throw 'Maester reported a failed test without a policy assertion.' }
        Assert-MaesterAuthorizationSensitiveFinding -Test $test
        $findingCount++
      }
      'Passed' { $passedCount++ }
      'Investigate' { $investigateCount++ }
      'Skipped' { $skippedCount++ }
      'NotRun' { $notRunCount++ }
      default { throw 'Maester returned an unsupported test outcome.' }
    }
  }

  if ($PesterExitCode -ne $assertionCount -or $findingCount -ne $assessment.FailedCount -or
      $passedCount -ne $assessment.PassedCount -or $investigateCount -ne $assessment.InvestigateCount -or
      $skippedCount -ne $assessment.SkippedCount -or $notRunCount -ne $assessment.NotRunCount -or
      ($passedCount + $assertionCount) -eq 0 -or
      ($PesterExitCode -eq 0) -ne ($assessment.Result -eq 'Passed')) {
    throw 'Maester assessment counts do not reconcile with the completed Pester run.'
  }

  $settings = [Xml.XmlReaderSettings]::new()
  $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
  $settings.XmlResolver = $null
  $reader = [Xml.XmlReader]::Create($ResultPath, $settings)
  try {
    $xml = [Xml.XmlDocument]::new()
    $xml.XmlResolver = $null
    $xml.Load($reader)
  }
  finally { $reader.Dispose() }

  $result = $xml.DocumentElement
  if ($result.LocalName -notin 'test-results', 'testsuites' -or
      $result.GetAttribute('errors') -cne '0' -or
      $result.GetAttribute('failures') -cne [string]$assertionCount) {
    throw 'Pester result file does not reconcile with the verified Maester assessment.'
  }
  return $findingCount
}

function Get-ApprovedAdoCustomPackage {
  param([string]$RepoRoot, [string]$TenantId, [string]$SubscriptionId, [string]$StorageAccountName, [switch]$Enabled)
  if (-not $Enabled) { return }
  if ($env:BUILD_REASON -cne 'Manual' -or -not $IsLinux -or $PSVersionTable.PSVersion -lt [version]'7.6') {
    throw 'Approved custom tests require a manual run on Linux with PowerShell 7.6 or newer.'
  }
  if ($env:MAESTER_APPROVED_CHECKOUT -cnotmatch '^[a-f0-9]{40}\z' -or
      $env:MAESTER_APPROVED_MANIFEST -cnotmatch '^[a-f0-9]{64}\z') {
    throw 'Approved custom tests require a reviewed checkout revision and manifest SHA-256.'
  }
  $checkedOut = & git -C $RepoRoot rev-parse HEAD
  if ($LASTEXITCODE -ne 0 -or $checkedOut -cne $env:BUILD_SOURCEVERSION -or $checkedOut -cne $env:MAESTER_APPROVED_CHECKOUT) {
    throw 'The checkout does not match the approved pipeline revision.'
  }
  $trackedChanges = & git -C $RepoRoot status --porcelain -- _maester-custom
  if ($LASTEXITCODE -ne 0 -or $trackedChanges) { throw 'Approved package files must be clean checkout content.' }
  $trackedPackage = @(& git -C $RepoRoot ls-files -- _maester-custom)
  if ($LASTEXITCODE -ne 0 -or $trackedPackage.Count -ne 2 -or
      '_maester-custom/manifest.json' -cnotin $trackedPackage -or '_maester-custom/package.zip' -cnotin $trackedPackage) {
    throw 'The checkout must contain the exact two approved package files.'
  }
  if ($StorageAccountName -cnotmatch '^[a-z0-9]{3,24}\z') { throw 'Approved custom tests require the configured private archive.' }
  Import-Module (Join-Path $RepoRoot 'scripts/Maester.CustomTests.psm1') -Force
  $package = Read-MaesterCustomPackage (Join-Path $RepoRoot '_maester-custom') $env:MAESTER_APPROVED_MANIFEST
  Assert-MaesterCustomTarget $package $TenantId $TenantId $SubscriptionId
  return $package
}

function Assert-ApprovedAdoArmSubscription {
  param([string]$ArmToken, [string]$TenantId, [string]$SubscriptionId)
  $subscription = Invoke-RestMethod -Method Get -Uri "https://management.azure.com/subscriptions/${SubscriptionId}?api-version=2022-12-01" `
    -Headers @{ Authorization = "Bearer $ArmToken" }
  if (-not $subscription -or -not $subscription.subscriptionId -or -not $subscription.tenantId -or
      $subscription.subscriptionId -ne $SubscriptionId -or $subscription.tenantId -ne $TenantId -or $subscription.state -cne 'Enabled') {
    throw 'The approved assessment requires the exact enabled subscription and tenant.'
  }
}

function Publish-ApprovedAdoCustomReport {
  param($Assessment, [string]$PrivateOutput, [string]$TenantId, [string]$SubscriptionId, [string]$StorageAccountName)
  $blobName = "maester-custom-$($assessment.Evidence.ManifestSha256)-$([guid]::NewGuid().ToString('N')).html.gz"
  $gzip = Join-Path $privateOutput $blobName
  Compress-FileToGzip -InputFilePath $assessment.ReportPath -OutputFilePath $gzip

  $armToken = Get-AzAccessTokenPlainText -ResourceUrl 'https://management.azure.com/' -Tenant $TenantId
  $storageToken = Get-AzAccessTokenPlainText -ResourceUrl 'https://storage.azure.com/' -Tenant $TenantId
  Assert-ApprovedAdoArmSubscription -ArmToken $armToken -TenantId $TenantId -SubscriptionId $SubscriptionId
  $configuredArchive = $env:MAESTER_APPROVED_ARCHIVE_ID
  $safeSubscription = [regex]::Escape($SubscriptionId)
  $safeName = [regex]::Escape($StorageAccountName)
  if ($configuredArchive -inotmatch "^/subscriptions/$safeSubscription/resourceGroups/[a-z0-9_.()-]+/providers/Microsoft.Storage/storageAccounts/$safeName\z") {
    throw 'The approved report archive requires an exact deployed storage account resource ID.'
  }
  $storage = Invoke-RestMethod -Method Get -Uri "https://management.azure.com${configuredArchive}?api-version=2023-05-01" `
    -Headers @{ Authorization = "Bearer $armToken" }
  if ($storage.id -ne $configuredArchive -or $storage.properties.allowBlobPublicAccess -isnot [bool] -or
      $storage.properties.allowBlobPublicAccess) {
    throw 'The approved report archive is not the expected private storage account.'
  }
  $blobHeaders = @{
    'Authorization' = "Bearer $storageToken"
    'x-ms-version' = '2021-12-02'
    'x-ms-date' = [datetime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    'x-ms-blob-type' = 'BlockBlob'
    'x-ms-blob-content-encoding' = 'gzip'
    'If-None-Match' = '*'
    'x-ms-meta-manifestsha256' = $assessment.Evidence.ManifestSha256
    'x-ms-meta-archivesha256' = $assessment.Evidence.ArchiveSha256
    'x-ms-meta-sourcerevision' = $assessment.Evidence.SourceRevision
  }
  Invoke-RestMethod -Method Put -Uri "https://$StorageAccountName.blob.core.windows.net/archive/$blobName" `
    -Headers $blobHeaders -InFile $gzip -ContentType 'application/gzip' | Out-Null
}

$includeExchangeBool = ConvertTo-Bool -Value $IncludeExchange
$includeTeamsBool = ConvertTo-Bool -Value $IncludeTeams
$includeWebAppBool = ConvertTo-Bool -Value $IncludeWebApp
$failOnTestFailuresBool = ConvertTo-Bool -Value $FailOnTestFailures
if ($includeWebAppBool -and
    ([string]::IsNullOrWhiteSpace($WebAppName) -or [string]::IsNullOrWhiteSpace($WebAppResourceGroup))) {
  throw 'IncludeWebApp requires the exact WebAppName and WebAppResourceGroup.'
}

Assert-ApprovedDriftCliOptions `
  -Enabled $EnableApprovedDrift `
  -BoundParameters $PSBoundParameters `
  -InputRoot $DriftInputRoot `
  -ExpectedBaselineManifestSha256 $DriftExpectedBaselineManifestSha256 `
  -ExpectedTenantId $DriftExpectedTenantId `
  -ConfiguredTenantId $TenantId `
  -Environment $DriftEnvironment `
  -RunId $DriftRunId `
  -ProducerId $DriftProducerId `
  -ProducerRevision $DriftProducerRevision `
  -StorageAccountName $StorageAccountName `
  -MailRecipient $MailRecipient `
  -IncludeWebApp $includeWebAppBool

$useMaester300 = $MaesterVersion -ceq '3.0.0'
if ($useMaester300 -and ($EnableApprovedDrift -or $EnableCustomTests -or $includeWebAppBool)) {
  throw 'Maester 3.0.0 opt-in does not accept approved drift, the 2.2 approved custom package, or web-app publishing.'
}
if ($useMaester300 -and ($env:TF_BUILD -ne 'true' -or $env:BUILD_REASON -cne 'Manual')) {
  throw 'The Maester 3.0.0 opt-in is only available in a manually queued pipeline run.'
}
if ($useMaester300) {
  Import-Module (Join-Path $PSScriptRoot 'Maester.Assessment300.psm1') -Force -ErrorAction Stop
  $includeAzureBool = ConvertTo-Bool -Value $IncludeAzure
  $archiveTarget300 = Get-Maester300ArchiveTarget -Name $StorageAccountName -TenantId $TenantId -SubscriptionId $SubscriptionId
  Import-Module (Join-Path $PSScriptRoot 'Maester.Scope300.psm1') -Force -ErrorAction Stop
  $scope300 = Read-Maester300Scope -Phase runtime -Approval $env:MAESTER300_APPROVAL -Effective $env:MAESTER300_EFFECTIVE
  $job300 = @{
    Scope=$scope300; Target=$archiveTarget300; ClientId=$ClientId; Root=(Split-Path $PSScriptRoot -Parent)
    MailRecipient=$MailRecipient
    Flags=@{ exchange=$IncludeExchange; teams=$IncludeTeams; azure=$IncludeAzure; web=$IncludeWebApp; failOnFindings=$FailOnTestFailures }
  }
  Assert-Maester300Job @job300
  $customProfile = Get-Maester300CustomProfile -ProjectRoot (Split-Path $PSScriptRoot -Parent)
}
$lockName = if ($useMaester300) { 'runtime-packages.maester300.lock.json' } else { 'runtime-packages.lock.json' }
if ($EnableApprovedDrift -and $EnableCustomTests) {
  throw 'Approved drift and custom tests require separate assessments.'
}
if ($EnableCustomTests) {
  Assert-ApprovedDriftOutputScope -RunRoot ([IO.Path]::GetTempPath()) -WorkspaceRoots @(
    (Get-Location).Path, $env:BUILD_SOURCESDIRECTORY, $env:SYSTEM_DEFAULTWORKINGDIRECTORY
  )
}
$customPackage = Get-ApprovedAdoCustomPackage -RepoRoot (Split-Path $PSScriptRoot -Parent) -TenantId $TenantId `
  -SubscriptionId $SubscriptionId -StorageAccountName $StorageAccountName -Enabled:$EnableCustomTests
Write-Host 'Installing hash-verified PowerShell modules...'
$lockPath = Join-Path (Split-Path $PSScriptRoot -Parent) $lockName
$lock = Get-Content -LiteralPath $lockPath -Raw -ErrorAction Stop | ConvertFrom-Json
$versions = @{}
foreach ($package in $lock.packages) { $versions[[string]$package.name] = [string]$package.version }
if ($versions['Maester'] -cne $MaesterVersion) {
  throw "The runtime package lock does not specify Maester $MaesterVersion."
}
$tempRoot = if ([string]::IsNullOrWhiteSpace($env:AGENT_TEMPDIRECTORY)) { [IO.Path]::GetTempPath() } else { $env:AGENT_TEMPDIRECTORY }
$moduleRoot = Join-Path $tempRoot "maester-modules-$([guid]::NewGuid().ToString('N'))"
& (Join-Path $PSScriptRoot 'Install-LockedModules.ps1') -LockPath $lockPath -DestinationRoot $moduleRoot
$env:PSModulePath = "$moduleRoot$([IO.Path]::PathSeparator)$env:PSModulePath"

$requiredModules = @('PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Az.Storage', 'Microsoft.Graph.Authentication', 'Pester', 'Maester')
if ($includeExchangeBool) { $requiredModules += 'ExchangeOnlineManagement' }
if ($includeTeamsBool) { $requiredModules += 'MicrosoftTeams' }
if ($includeWebAppBool) { $requiredModules += 'Az.Websites' }
foreach ($name in $requiredModules) {
  if (-not $versions.ContainsKey($name)) { throw "Runtime package lock is missing '$name'." }
  $manifest = Join-Path $moduleRoot "$name/$($versions[$name])/$name.psd1"
  Import-Module -Name $manifest -Force -ErrorAction Stop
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
if (-not $EnableCustomTests -and $azCtx -and $azCtx.Subscription) {
  Update-AzConfig -DefaultSubscriptionForLogin $azCtx.Subscription.Id -WarningAction SilentlyContinue | Out-Null
}

Write-Host 'Acquiring Microsoft Graph token and connecting...'
$graphAccessToken = Get-AzAccessTokenPlainText -ResourceUrl 'https://graph.microsoft.com' -Tenant $TenantId
$graphSecureToken = ConvertTo-SecureString -String $graphAccessToken -AsPlainText -Force
Connect-MgGraph -AccessToken $graphSecureToken -NoWelcome
if ($useMaester300) {
  Assert-Maester300GraphContext -Context (Get-MgContext)
  Assert-Maester300Access -Scope $scope300 -Context (Get-MgContext) -AzContext $azCtx -GraphToken $graphAccessToken
  $ippsConnected = $teamsConnected = $exoConnected = $false
}
if ($EnableCustomTests) {
  $graphContext = Get-MgContext
  Assert-MaesterCustomTarget $customPackage $graphContext.TenantId $azCtx.Tenant.Id $azCtx.Subscription.Id
  if ($graphContext.ClientId -ne $ClientId -or $azCtx.Account.Id -ne $ClientId) {
    throw 'The authenticated Graph and Azure workload identities do not match the selected application.'
  }
}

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
    if ($useMaester300) { throw 'scope.workloadUnavailable' }
    Write-Warning ("Could not resolve tenant initial domain for Exchange. Error: {0}" -f $_.Exception.Message)
  }

  if ($useMaester300 -and !$exoOrganization) { throw 'scope.workloadUnavailable' }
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
          if ($useMaester300) { throw 'scope.workloadUnavailable' }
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
      if ($useMaester300) { throw 'scope.workloadUnavailable' }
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

      $ippsConnected = $true
      Write-Host 'Security & Compliance (IPPS) connection established.'
    }
    catch {
      if ($useMaester300) { throw 'scope.workloadUnavailable' }
      Write-Warning ("Security & Compliance (IPPS) connection failed. Compliance-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
    }
  }
}

if ($includeTeamsBool) {
  Write-Host 'Connecting to Microsoft Teams with workload identity tokens...'
  try {
    $teamsToken = Get-AzAccessTokenPlainText -ResourceUrl '48ac35b8-9aa8-4d74-927d-1f4a14a0b239' -Tenant $TenantId

    if (-not $useMaester300) {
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
    }

    $tokenAttempts = @(
      [pscustomobject]@{
        Name   = 'graph-resource-url'
        Tokens = @($graphAccessToken, $teamsToken)
      }
    )

    $legacyGraphToken = $null
    try {
      if (-not $useMaester300) {
        $legacyGraphToken = ConvertTo-PlainTextToken -TokenValue (Get-AzAccessToken -ResourceTypeName MSGraph).Token
      }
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

    if ($useMaester300) { $teamsConnectionModes = @($teamsConnectionModes | Where-Object UseTenant) }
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
          if ($useMaester300) { throw 'scope.workloadUnavailable' }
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
    if ($useMaester300) { throw 'scope.workloadUnavailable' }
    Write-Warning ("Microsoft Teams connection failed. Teams-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
  }
}

$workingDirectory = Get-Location
$approvedDriftRun = $null
$approvedDriftReceipt = $null
$approvedDriftRunResult = $null
$approvedDriftPrimaryFailure = $null
$outputFolder = $null
$maester300OutputVerified = $false
$recommendationStage = $null

try {
  if ($EnableApprovedDrift) {
    Import-Module (Join-Path $PSScriptRoot 'Maester.DriftInputs.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'Maester.DriftRun.psm1') -Force -ErrorAction Stop
    Assert-MaesterDriftTenantContext -ExpectedTenantId $DriftExpectedTenantId
    $approvedDriftRun = New-MaesterDriftRunRoot
    Assert-ApprovedDriftOutputScope -RunRoot $approvedDriftRun.Root -WorkspaceRoots @(
      $workingDirectory.Path, $env:BUILD_SOURCESDIRECTORY, $env:SYSTEM_DEFAULTWORKINGDIRECTORY
    )
    $outputFolder = $approvedDriftRun.OutputParent
  }
  elseif ($useMaester300) {
    $outputFolder = [IO.Directory]::CreateTempSubdirectory('maester300-assessment-').FullName
    Assert-ApprovedDriftOutputScope -RunRoot $outputFolder -WorkspaceRoots @(
      $workingDirectory.Path, $env:BUILD_SOURCESDIRECTORY, $env:SYSTEM_DEFAULTWORKINGDIRECTORY
    )
    $runId = [guid]::NewGuid().ToString('D')
  }
  elseif (-not $EnableCustomTests) {
    $outputFolder = Initialize-MaesterPipelineOutputFolder -Path (Join-Path $workingDirectory.Path 'test-results')
    if ($env:TF_BUILD -eq 'true') {
      Write-Host '##vso[task.setvariable variable=MaesterDiagnosticOutputReady;isReadOnly=true]true'
    }
  }

  $maesterModule = (Get-Command Invoke-Maester -ErrorAction Stop).Module
  $expectedMaesterRoot = Join-Path $moduleRoot "Maester/$MaesterVersion"
  $pathComparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  if (-not $maesterModule -or $maesterModule.Version -ne [version]$MaesterVersion -or
      -not [string]::Equals($maesterModule.ModuleBase, $expectedMaesterRoot, $pathComparison)) {
    throw "The active Invoke-Maester command is outside the verified Maester $MaesterVersion module."
  }

  if (-not $useMaester300) {
    $testsCandidates = @(
      (Join-Path -Path $expectedMaesterRoot -ChildPath 'maester-tests')
      (Join-Path -Path $expectedMaesterRoot -ChildPath 'tests')
    )
    $testsRoot = $null
    foreach ($candidate in $testsCandidates) {
      if (-not (Test-Path -Path $candidate -PathType Container)) {
        continue
      }

      $testFile = Get-ChildItem -Path $candidate -Recurse -Filter '*.Tests.ps1' -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($testFile) {
        $testsRoot = $candidate
        break
      }
    }

    if (-not $testsRoot) {
      throw "Could not locate the embedded Maester 2.2.0 tests under module path '$expectedMaesterRoot'."
    }

    $recommendationStage = [IO.Directory]::CreateTempSubdirectory('maester-recommendations-').FullName
    $testsRoot = Copy-MaesterRecommendationSuite -SourcePath $testsRoot -StageRoot $recommendationStage
    Repair-Maester22MdiDiscovery -TestsPath $testsRoot
    Write-Host "Using embedded Maester 2.2.0 tests from '$testsRoot'."
  }

  if ($EnableCustomTests) {
    $armToken = Get-AzAccessTokenPlainText -ResourceUrl 'https://management.azure.com/' -Tenant $TenantId
    Assert-ApprovedAdoArmSubscription -ArmToken $armToken -TenantId $TenantId -SubscriptionId $SubscriptionId
    $privateOutput = [IO.Directory]::CreateTempSubdirectory('maester-ado-custom-report-').FullName
    try {
      Assert-ApprovedDriftOutputScope -RunRoot $privateOutput -WorkspaceRoots @(
        $workingDirectory.Path, $env:BUILD_SOURCESDIRECTORY, $env:SYSTEM_DEFAULTWORKINGDIRECTORY
      )
      $config = New-PesterConfiguration
      $config.TestRegistry.Enabled = $false
      $assessment = Invoke-MaesterAzureDevOpsCustomAssessment -Package $customPackage -BuiltInTestsPath $testsRoot -InvokeParameters @{
        Path = $testsRoot
        OutputFolder = $privateOutput
        PesterConfiguration = $config
        NonInteractive = $true
        SkipGraphConnect = $true
      }
      Publish-ApprovedAdoCustomReport -Assessment $assessment -PrivateOutput $privateOutput -TenantId $TenantId `
        -SubscriptionId $SubscriptionId -StorageAccountName $StorageAccountName
      $failed = @($assessment.Evidence.Cases.Values | Where-Object { $_ -ceq 'Failed' }).Count
      Write-Host "Approved custom assessment archived. Manifest SHA-256: $($assessment.Evidence.ManifestSha256). Cases executed: $($assessment.Evidence.ExecutedCount). Custom findings: $failed."
      if ($assessment.FailedCount -gt 0 -and $failOnTestFailuresBool) { throw 'Approved custom assessment reported findings.' }
    }
    finally { [IO.Directory]::Delete($privateOutput, $true) }
    exit 0
  }

  if ($EnableApprovedDrift) {
    try {
      $approvedDriftReceipt = Initialize-MaesterDriftInput `
        -InputRoot $DriftInputRoot `
        -StagingParent $approvedDriftRun.StagingParent `
        -ExpectedBaselineManifestSha256 $DriftExpectedBaselineManifestSha256 `
        -TenantId $DriftExpectedTenantId `
        -Environment $DriftEnvironment `
        -RunId $DriftRunId `
        -ProducerId $DriftProducerId `
        -ProducerRevision $DriftProducerRevision `
        -MaxAgeMinutes $DriftMaxAgeMinutes
    }
    catch {
      $failure = [InvalidOperationException]::new('drift.inputPreparationFailed')
      $failure.Data['PreparationException'] = $_.Exception
      throw $failure
    }
  }

  $resultsXmlPath = if ($EnableApprovedDrift) { $null } else { Join-Path -Path $outputFolder -ChildPath 'test-results.xml' }
  $latestHtmlPath = if ($EnableApprovedDrift) { $null } else { Join-Path -Path $outputFolder -ChildPath 'latest.html' }

  if (-not $useMaester300) {
    $pesterConfiguration = New-PesterConfiguration
    # Exclude ambient drift before discovery. The explicit approved adapter removes
    # only this exclusion after validating and privately staging approved bytes.
    $pesterConfiguration.Run.ExcludePath = @((Join-Path -Path $testsRoot -ChildPath 'Maester/Drift/MT1060Drift.tests.ps1'))
    if (-not $EnableApprovedDrift) {
      $pesterConfiguration.TestResult.Enabled = $true
      $pesterConfiguration.TestResult.OutputFormat = 'NUnitXml'
      $pesterConfiguration.TestResult.OutputPath = $resultsXmlPath
    }

    $maesterInvokeParameters = @{
      Path = $testsRoot
      PesterConfiguration = $pesterConfiguration
      OutputFolder = $outputFolder
      OutputFolderFileName = 'assessment'
      NonInteractive = $true
      DisableTelemetry = $true
      WarningAction = 'SilentlyContinue'
    }
  }

  Write-Host 'Running Maester tests...'
  $assessmentInvocationErrors = @()
  $invocationException = $null
  # Pipelines must stay non-interactive; never allow device-code/browser auth prompts.
  $previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
  try {
    $global:LASTEXITCODE = -1
    if ($EnableApprovedDrift) {
      [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $approvedDriftReceipt.StageRoot, 'Process')
      $approvedDriftRunResult = Invoke-MaesterApprovedDrift `
        -Receipt $approvedDriftReceipt `
        -RunRoot $approvedDriftRun.Root `
        -OutputParent $approvedDriftRun.OutputParent `
        -TestsPath $testsRoot `
        -SuitePath (Join-Path $testsRoot 'Maester/Drift/MT1060Drift.tests.ps1') `
        -MaesterInvokeParameters $maesterInvokeParameters -ErrorVariable assessmentInvocationErrors
    }
    else {
      [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [System.Management.Automation.Language.NullString]::Value, 'Process')
      if ($useMaester300) {
        $enabledWorkloads = @('Graph')
        if ($includeExchangeBool) { $enabledWorkloads += @('ExchangeOnline', 'SecurityCompliance') }
        if ($includeTeamsBool) { $enabledWorkloads += 'Teams' }
        if ($includeAzureBool) { $enabledWorkloads += 'Azure' }
        $catalog300 = Get-Maester300PinnedCatalog
        $nativePlan = $null
        $engineSha256 = $null
        $assessment300Parameters = @{
          Path = $customProfile.TestsPath
          Config = @{ Metadata = @{ RunId = $runId } }
          ExcludeTestId = Get-Maester300ExcludedTestIdsForDisabledWorkloads -Catalog $catalog300 -IncludeExchange $includeExchangeBool -IncludeTeams $includeTeamsBool -IncludeAzure $includeAzureBool
          SkipPack = $true
          SkipGraphConnect = $true
          NonInteractive = $true
          NoLogo = $true
          DisableTelemetry = $true
          SkipVersionCheck = $true
          OutputMode = 'Plain'
          WarningAction = 'SilentlyContinue'
        }
        if (($includeTeamsBool -and !$teamsConnected) -or ($includeExchangeBool -and (!$exoConnected -or !$ippsConnected))) {
          throw 'scope.workloadUnavailable'
        }
        Assert-Maester300Selection -Scope $scope300 -Workloads $enabledWorkloads -Exclusions $assessment300Parameters.ExcludeTestId
        Assert-Maester300Job @job300
        Assert-Maester300Access -Scope $scope300 -Context (Get-MgContext) -AzContext (Get-AzContext) -GraphToken $graphAccessToken
        Assert-Maester300PrivateArchive -Target $archiveTarget300
        Write-Host ('MAESTER300_SCOPE=' + (Get-Maester300ScopeReceipt $scope300 | ConvertTo-Json -Compress))
        $assessmentOutput = @(Invoke-Maester300WithEngineEvidence -Parameters $assessment300Parameters -OutputDirectory $outputFolder `
          -ExpectedPesterIds $customProfile.ExpectedPesterIds -VerifiedEngineSha256 ([ref]$engineSha256) -VerifiedNativePlan ([ref]$nativePlan))
      }
      else {
        $assessmentOutput = @(Invoke-Maester @maesterInvokeParameters -PassThru -ErrorVariable assessmentInvocationErrors 2>&1)
      }
    }
    $assessmentExitCode = $global:LASTEXITCODE
  }
  catch {
    $invocationException = $_.Exception
    if ($EnableApprovedDrift) {
      $failure = [InvalidOperationException]::new('drift.runFailed')
      $failure.Data['InvocationException'] = $invocationException
      throw $failure
    }
    throw
  }
  finally {
    $restoreDriftRoot = if ($null -eq $previousDriftRoot) { [System.Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoreDriftRoot, 'Process')
    if (-not $useMaester300 -and ($null -eq $invocationException -or $invocationException.Message -cne 'drift.stagingCleanupFailed')) {
      Assert-MaesterAssessmentRequests -TestsPath $testsRoot -InvocationErrors $assessmentInvocationErrors
    }
  }
  Write-Host 'Maester execution completed.'

  if ($EnableApprovedDrift) {
    $latestHtmlPath = $approvedDriftRunResult.OutputHtmlPath
    $resultsXmlPath = $approvedDriftRunResult.JunitPath
    $assessmentOutput = @($approvedDriftRunResult.Result)
    $failureCount = Get-VerifiedMaesterFindingCount -Output $assessmentOutput -PesterExitCode $assessmentExitCode -ResultPath $resultsXmlPath
    if (-not (Test-Path -LiteralPath $latestHtmlPath -PathType Leaf) -or (Get-Item -LiteralPath $latestHtmlPath).Length -eq 0) {
      throw 'No nonempty approved drift HTML report was generated.'
    }
    Write-Host 'Selected approved drift HTML report.'
  }
  elseif ($useMaester300) {
    $resultsXmlPath = Join-Path $outputFolder 'assessment-junit.xml'
    # With raw NUnit3 enabled, Maester leaves the XML destination to Pester.
    # Produce the merged format independently and reconcile it with structured results.
    & $maesterModule {
      param($Result, $Path)
      Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
    } $assessmentOutput[0] $resultsXmlPath
    $verifiedReport = $null
    $evidence = Get-MaesterAssessmentEvidence -NativePlan $nativePlan -Catalog $catalog300 -Output $assessmentOutput -RunId $runId -OutputDirectory $outputFolder `
      -JunitPath $resultsXmlPath -ExpectedTenantIds @($TenantId) -EnabledWorkloads $enabledWorkloads -VerifiedReportBytes ([ref]$verifiedReport)
    $failureCount = $evidence.Counts.FailedCount
    $reportFiles = @{
      ReportPath = Join-Path $outputFolder 'assessment.html'
      LatestPath = $latestHtmlPath
      ReportSha256 = $evidence.ReportSha256
    }
    [IO.File]::WriteAllBytes($latestHtmlPath, $verifiedReport)
    if ($env:TF_BUILD -eq 'true') {
      Assert-Maester300PrivateAdoProject
    }
  }
  else {
    $failureCount = Get-VerifiedMaesterFindingCount -Output $assessmentOutput -PesterExitCode $assessmentExitCode -ResultPath $resultsXmlPath
    $expectedHtml = Join-Path $outputFolder 'assessment.html'
    $reportedHtml = [string]$assessmentOutput[0].OutputFiles.OutputHtmlFile
    if (-not [string]::Equals($reportedHtml, $expectedHtml, $pathComparison) -or
        -not (Test-Path -LiteralPath $expectedHtml -PathType Leaf)) {
      throw 'Maester did not identify the exact HTML report for this execution.'
    }
    $generatedHtml = Get-Item -LiteralPath $expectedHtml -Force -ErrorAction Stop
    if ($generatedHtml.Length -eq 0 -or ($generatedHtml.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw 'The current Maester HTML report must be a nonempty, ordinary file.'
    }
    Copy-Item -LiteralPath $generatedHtml.FullName -Destination $latestHtmlPath -ErrorAction Stop

    Write-Host "Selected Maester HTML report: $($generatedHtml.Name)"
  }

  $timestamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
  $archiveName = if ($useMaester300) { "maester-report-$timestamp-$runId.html.gz" } else { "maester-report-$timestamp.html.gz" }
  $archiveGzipPath = Join-Path -Path $outputFolder -ChildPath $archiveName
  if ($useMaester300) {
    Assert-Maester300PublicationFiles @reportFiles
    $reportFiles.ArchiveSha256 = New-Maester300ReportArchive -ReportBytes $verifiedReport -ExpectedReportSha256 $reportFiles.ReportSha256 -ArchivePath $archiveGzipPath
    $reportFiles.ArchivePath = $archiveGzipPath
    $artifact300 = New-Maester300Artifact -Evidence $evidence -EngineSha256 $engineSha256 -OutputDirectory $outputFolder -ReportFiles $reportFiles
  } else {
    Compress-FileToGzip -InputFilePath $latestHtmlPath -OutputFilePath $archiveGzipPath
  }

  if ($useMaester300) {
    Publish-Maester300Archive -Target $archiveTarget300 -ReportFiles $reportFiles -Artifact $artifact300
  }
  elseif (-not [string]::IsNullOrWhiteSpace($StorageAccountName)) {
    Write-Host "Uploading reports to storage account '$StorageAccountName'..."
    $storageContext = New-AzStorageContext -StorageAccountName $StorageAccountName -UseConnectedAccount
    $archiveBlob = Split-Path -Path $archiveGzipPath -Leaf
    Set-AzStorageBlobContent -File $archiveGzipPath -Container 'archive' -Blob $archiveBlob -Context $storageContext -Force -ErrorAction Stop | Out-Null
    Set-AzStorageBlobContent -File $latestHtmlPath -Container 'latest' -Blob 'latest.html' -Context $storageContext -Force -ErrorAction Stop | Out-Null
  }
  else {
    Write-Warning 'StorageAccountName was not provided. Skipping report upload to Azure Storage.'
  }

  if ($includeWebAppBool) {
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

    Publish-AzWebApp -ResourceGroupName $WebAppResourceGroup -Name $WebAppName -ArchivePath $zipPath -Force | Out-Null
  }

  if ($useMaester300) {
    Assert-Maester300PublicationFiles @reportFiles
    Assert-Maester300Artifact @artifact300
  }
  $maester300OutputVerified = $useMaester300
  if ($useMaester300 -and $env:TF_BUILD -eq 'true') {
    $escapedOutput = $artifact300.Directory.Replace('%', '%AZP25').Replace("`r", '%0D').Replace("`n", '%0A')
    Write-Host "##vso[task.setvariable variable=Maester300OutputDirectory;isReadOnly=true]$escapedOutput"
    Write-Host "##vso[task.setvariable variable=Maester300RunId;isReadOnly=true]$runId"
    Write-Host "##vso[task.setvariable variable=Maester300ManifestSha256;isReadOnly=true]$($artifact300.ManifestSha256)"
    Write-Host '##vso[task.setvariable variable=Maester300OutputReady;isReadOnly=true]true'
  }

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
}
catch {
  $approvedDriftPrimaryFailure = $_.Exception
  throw
}
finally {
  if ($useMaester300 -and -not $maester300OutputVerified -and $null -ne $outputFolder) {
    Remove-Item -LiteralPath $outputFolder -Recurse -Force -ErrorAction SilentlyContinue
  }
  try {
    if ($null -ne $recommendationStage) {
      Remove-Item -LiteralPath $recommendationStage -Recurse -Force -ErrorAction Stop
    }
  }
  finally {
    if ($EnableApprovedDrift -and $null -ne $approvedDriftRun) {
      try {
        Remove-ApprovedDriftRunRoot
      }
      catch {
        $failure = [InvalidOperationException]::new('drift.runCleanupFailed')
        $failure.Data['RunRoot'] = $approvedDriftRun.Root
        $failure.Data['CleanupException'] = $_.Exception
        if ($null -ne $approvedDriftPrimaryFailure) { $failure.Data['PrimaryException'] = $approvedDriftPrimaryFailure }
        throw $failure
      }
    }
  }
}

exit 0
