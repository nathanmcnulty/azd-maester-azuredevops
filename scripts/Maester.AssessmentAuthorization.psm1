#Requires -Version 7.6
Set-StrictMode -Version Latest

function Assert-Maester22EntitlementReads {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$TestsPath,
    [Parameter(Mandatory)][string]$MaesterModuleBase,
    [AllowNull()][AllowEmptyCollection()][object[]]$InvocationErrors
  )

  if (-not $InvocationErrors) { return }
  $suitePath = [IO.Path]::GetFullPath((Join-Path $TestsPath 'Maester/Entra'))
  $modulePath = [regex]::Escape((Join-Path $MaesterModuleBase 'Maester.psm1'))
  $suitePrefix = [regex]::Escape($suitePath + [IO.Path]::DirectorySeparatorChar)
  $pathOptions = if ($IsWindows) { '(?im)' } else { '(?m)' }
  $testName = 'Test-MtEntitlementManagement(?:ValidResourceRoles|DeletedGroups|InactivePolicies|OrphanedResources|ValidApprovers)'
  $wrapperFrame = "$pathOptions^at <ScriptBlock>, $suitePrefix(?<test>$testName)\.Tests\.ps1: line 3\r?$"
  $requestFrame = "$pathOptions^at (?:Invoke-MtGraphRequestCache|Invoke-MtGraphRequest), ${modulePath}: line \d+\r?$"
  $pagingFrame = "$pathOptions^at Complete-Result, ${modulePath}: line \d+\r?$"
  # These exact Maester 2.2.0 lines read a single object the test can report
  # as missing. A missing collection or continuation is incomplete evidence.
  $missingObjectLines = @{
    'Test-MtEntitlementManagementValidResourceRoles' = @(57939, 58018)
    'Test-MtEntitlementManagementDeletedGroups' = @(56733, 56786, 56793, 56854, 56860)
    'Test-MtEntitlementManagementValidApprovers' = @(57616, 57670)
  }

  foreach ($record in $InvocationErrors) {
    if ($record -isnot [Management.Automation.ErrorRecord] -or $record.ScriptStackTrace -cnotmatch $requestFrame) { continue }
    $wrapper = [regex]::Match($record.ScriptStackTrace, $wrapperFrame)
    if (-not $wrapper.Success) { continue }
    $test = $wrapper.Groups['test'].Value
    $exception = $record.Exception
    $status = if ($exception -is [Net.Http.HttpRequestException]) { $exception.StatusCode }
    if ($null -eq $status -and $exception.GetType().FullName -ceq 'Microsoft.Graph.PowerShell.Authentication.Helpers.HttpResponseException') {
      $status = $exception.Response?.StatusCode
    }
    if ($status -eq [Net.HttpStatusCode]::NotFound -and $missingObjectLines.ContainsKey($test) -and
        $record.ScriptStackTrace -cnotmatch $pagingFrame -and
        $record.ScriptStackTrace -cmatch "$pathOptions^at ${test}, ${modulePath}: line (?<line>\d+)\r?$" -and
        [int]$Matches.line -in $missingObjectLines[$test]) { continue }
    throw 'assessment.entitlementReadIncomplete'
  }
}

function Assert-MaesterAssessmentRequests {
  param([string]$TestsPath, [object[]]$InvocationErrors)

  # Match the request site in the verified private suite. The engine gate covers other discovery errors.
  $entraSuiteDirectory = [IO.Path]::GetFullPath((Join-Path $TestsPath 'Maester/Entra'))
  $regexOptions = if ($IsWindows) { '(?im)' } else { '(?m)' }
  $entraCallSite = $regexOptions + [regex]::Escape(", ${entraSuiteDirectory}$([IO.Path]::DirectorySeparatorChar)")
  $requestSite = $entraCallSite + 'Test-EntraRecommendations\.Tests\.ps1: line 13\r?$'
  if (@($InvocationErrors | Where-Object {
    $_ -is [Management.Automation.ErrorRecord] -and $_.ScriptStackTrace -cmatch $requestSite
  }).Count -gt 0) {
    throw 'Maester could not read the Entra recommendations during MT.1024 discovery.'
  }
  # Some entitlement controls catch denied reads and still emit ordinary-looking details.
  # Use the locked test call site and typed HTTP status, preserving actual not-found findings.
  $entitlementCallSite = $entraCallSite + 'Test-MtEntitlementManagement(?:DeletedGroups|InactivePolicies|OrphanedResources|ValidApprovers|ValidResourceRoles)\.Tests\.ps1: line 3\r?$'
  foreach ($requestError in $InvocationErrors) {
    if ($requestError -isnot [Management.Automation.ErrorRecord] -or $requestError.ScriptStackTrace -cnotmatch $entitlementCallSite) {
      continue
    }
    $exception = $requestError.Exception
    if ($exception -isnot [Net.Http.HttpRequestException]) { continue }
    $status = $exception.StatusCode
    if ($null -eq $status -and $exception.GetType().FullName -ceq 'Microsoft.Graph.PowerShell.Authentication.Helpers.HttpResponseException') {
      $status = $exception.Response?.StatusCode
    }
    if ($status -in [Net.HttpStatusCode]::Unauthorized, [Net.HttpStatusCode]::Forbidden) {
      throw 'A locked Maester entitlement control encountered an unauthorized or forbidden Graph read.'
    }
  }
  $maester = (Get-Command Invoke-Maester -ErrorAction SilentlyContinue)?.Module
  if ($maester -and $maester.Version -eq [version]'2.2.0') {
    Assert-Maester22EntitlementReads -TestsPath $TestsPath -MaesterModuleBase $maester.ModuleBase -InvocationErrors $InvocationErrors
  }
}

function Assert-MaesterAuthorizationSensitiveFinding {
  param([Parameter(Mandatory)]$Test)

  # These locked checks write policy details after evaluating the setting.
  # A failed Pester assertion alone cannot establish that the read completed.
  $testId = $test.PSObject.Properties['Id']?.Value
  if ($testId -is [string] -and $testId -cmatch '\AMT\.(?:1024(?:\.[A-Za-z0-9_.-]+)?|1070|110[6-9]|1110)\z') {
    $detail = $test.PSObject.Properties['ResultDetail']?.Value
    if ($detail -isnot [Collections.IDictionary] -or $detail['TestResult'] -isnot [string] -or
        [string]::IsNullOrWhiteSpace($detail['TestResult']) -or
        -not [string]::IsNullOrEmpty($detail['TestSkipped']) -or
        -not [string]::IsNullOrEmpty($detail['SkippedReason'])) {
      throw 'A Maester Failed row lacked completed policy evidence for an authorization-sensitive control.'
    }
  }
}

Export-ModuleMember -Function Assert-MaesterAssessmentRequests, Assert-MaesterAuthorizationSensitiveFinding
