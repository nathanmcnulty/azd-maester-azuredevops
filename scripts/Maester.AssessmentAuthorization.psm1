#Requires -Version 7.6
Set-StrictMode -Version Latest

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
