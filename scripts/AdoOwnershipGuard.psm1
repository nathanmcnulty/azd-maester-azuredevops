#Requires -Version 7.4
Set-StrictMode -Version Latest

function Test-HasTrackedJsonIds {
  param([string]$Json)
  if ([string]::IsNullOrWhiteSpace($Json)) { return $false }
  try {
    $parsed = $Json | ConvertFrom-Json -ErrorAction Stop
    return (@($parsed | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0)
  }
  catch {
    return $false
  }
}

function Resolve-AdoCleanupOwnershipFilter {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][Collections.IDictionary]$EnvironmentValues
  )

  $getVal = {
    param([string]$Name)
    if ($EnvironmentValues.Contains($Name) -and $null -ne $EnvironmentValues[$Name]) {
      return ([string]$EnvironmentValues[$Name]).Trim()
    }
    return ''
  }

  $repoCreated = (& $getVal 'AZDO_REPOSITORY_CREATED') -ieq 'true'
  $repoId = & $getVal 'AZDO_REPOSITORY_ID'
  $pipelineCreated = (& $getVal 'AZDO_PIPELINE_CREATED') -ieq 'true'
  $pipelineId = & $getVal 'AZDO_PIPELINE_ID'
  $scCreated = (& $getVal 'AZDO_SERVICE_CONNECTION_CREATED') -ieq 'true'
  $scId = & $getVal 'AZDO_SERVICE_CONNECTION_ID'
  $appCreated = (& $getVal 'AZDO_WORKLOAD_APP_CREATED') -ieq 'true'
  $appObjectId = & $getVal 'AZDO_WORKLOAD_APP_OBJECT_ID'
  $hasTrackedExoGrants = Test-HasTrackedJsonIds -Json (& $getVal 'EXO_APPROLE_ASSIGNMENT_IDS')

  $keysToMask = [Collections.Generic.List[string]]::new()
  $preserved = [Collections.Generic.List[string]]::new()

  if (-not $repoCreated -or [string]::IsNullOrWhiteSpace($repoId)) {
    foreach ($k in @('AZDO_REPOSITORY_CREATED', 'AZDO_REPOSITORY_ID', 'AZDO_REPOSITORY')) {
      if (-not [string]::IsNullOrWhiteSpace((& $getVal $k))) {
        $keysToMask.Add($k)
      }
    }
    $preserved.Add('repository')
  }

  if (-not $pipelineCreated -or [string]::IsNullOrWhiteSpace($pipelineId)) {
    foreach ($k in @('AZDO_PIPELINE_ID', 'AZDO_PIPELINE_NAME')) {
      if (-not [string]::IsNullOrWhiteSpace((& $getVal $k))) {
        $keysToMask.Add($k)
      }
    }
    $preserved.Add('pipeline')
  }

  if (-not $scCreated -or [string]::IsNullOrWhiteSpace($scId)) {
    foreach ($k in @('AZDO_SERVICE_CONNECTION_ID', 'AZDO_SERVICE_CONNECTION_NAME')) {
      if (-not [string]::IsNullOrWhiteSpace((& $getVal $k))) {
        $keysToMask.Add($k)
      }
    }
    $preserved.Add('serviceConnection')
  }

  # Never delete a reused/unowned Entra workload application.
  if (-not $appCreated -or [string]::IsNullOrWhiteSpace($appObjectId)) {
    foreach ($k in @('AZDO_WORKLOAD_APP_OBJECT_ID', 'AZDO_WORKLOAD_APP_ID')) {
      if (-not [string]::IsNullOrWhiteSpace((& $getVal $k))) {
        $keysToMask.Add($k)
      }
    }
    $preserved.Add('workloadApplication')
  }

  # When EXO_APPROLE_ASSIGNMENT_IDS is empty, mask SP/display-name keys so vendored cleanup
  # cannot perform discovery-based deletion of pre-existing Exchange grants.
  if (-not $hasTrackedExoGrants) {
    foreach ($k in @('AZDO_WORKLOAD_SERVICE_PRINCIPAL_OBJECT_ID', 'EXO_SERVICE_PRINCIPAL_DISPLAY_NAME', 'AZDO_WORKLOAD_IDENTITY_DISPLAY_NAME')) {
      if (-not [string]::IsNullOrWhiteSpace((& $getVal $k))) {
        $keysToMask.Add($k)
      }
    }
    $preserved.Add('exchangeGrants')
  }

  return [pscustomobject]@{
    DeleteRepository          = ($repoCreated -and -not [string]::IsNullOrWhiteSpace($repoId))
    DeletePipeline            = ($pipelineCreated -and -not [string]::IsNullOrWhiteSpace($pipelineId))
    DeleteServiceConnection   = ($scCreated -and -not [string]::IsNullOrWhiteSpace($scId))
    DeleteWorkloadApplication = ($appCreated -and -not [string]::IsNullOrWhiteSpace($appObjectId))
    AllowExchangeGrantCleanup = $hasTrackedExoGrants
    KeysToMask                = @($keysToMask | Select-Object -Unique)
    PreservedResources        = @($preserved | Select-Object -Unique)
  }
}

function Protect-UnownedAdoResourcesBeforePreDown {
  [CmdletBinding()]
  param(
    [string]$EnvironmentName = $env:AZURE_ENV_NAME
  )

  $azdArgs = @('env', 'get-values')
  if (-not [string]::IsNullOrWhiteSpace($EnvironmentName)) {
    $azdArgs += @('-e', $EnvironmentName)
  }
  $rawLines = @(& azd @azdArgs 2>$null)
  if ($LASTEXITCODE -ne 0 -or $rawLines.Count -eq 0) {
    throw "ownership.unreadableEnvironment: Cannot read azd environment ownership metadata (exit=$LASTEXITCODE, lines=$($rawLines.Count)). Stopping predown cleanup to prevent unowned resource deletion."
  }

  $envMap = @{}
  foreach ($line in $rawLines) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $idx = $line.IndexOf('=')
    if ($idx -le 0) { continue }
    $k = $line.Substring(0, $idx).Trim()
    $v = $line.Substring($idx + 1).Trim()
    if ($v.Length -ge 2 -and (($v.StartsWith('"') -and $v.EndsWith('"')) -or ($v.StartsWith("'") -and $v.EndsWith("'")))) {
      $v = $v.Substring(1, $v.Length - 2)
    }
    $envMap[$k] = $v
  }
  if ($envMap.Count -eq 0) {
    throw 'ownership.unreadableEnvironment: Parsed zero azd environment keys. Stopping predown cleanup to prevent unowned resource deletion.'
  }

  $plan = Resolve-AdoCleanupOwnershipFilter -EnvironmentValues $envMap
  foreach ($key in $plan.KeysToMask) {
    $setArgs = @('env', 'set', $key, '')
    if (-not [string]::IsNullOrWhiteSpace($EnvironmentName)) {
      $setArgs += @('-e', $EnvironmentName)
    }
    & azd @setArgs | Out-Null
    if ($LASTEXITCODE -ne 0) {
      throw "ownership.cleanupMaskFailed: Failed to protect unowned Azure DevOps resource key '$key' before predown cleanup."
    }
  }

  if ($plan.PreservedResources.Count -gt 0) {
    Write-Host ("Ownership guard preserving reused/unowned resource(s): {0}" -f ($plan.PreservedResources -join ', '))
  }

  return $plan
}

Export-ModuleMember -Function Resolve-AdoCleanupOwnershipFilter, Protect-UnownedAdoResourcesBeforePreDown
