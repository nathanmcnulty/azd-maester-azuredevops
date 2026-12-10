#Requires -Version 7.4
Set-StrictMode -Version Latest

function Get-AdoOwnershipTarget {
  [CmdletBinding()]
  param([Parameter(Mandatory)][Collections.IDictionary]$EnvironmentValues)

  $target = [string]$EnvironmentValues['AZDO_OWNERSHIP_TARGET']
  $organization, $project = $target -split '/', 2
  if ($organization -match '^[A-Za-z0-9][A-Za-z0-9-]*$' -and [guid]::TryParse($project, [ref][guid]::Empty)) {
    return "$organization/$project"
  }
  if ($target) { return $null }

  # Older runs saved URLs derived from the actual project. Wizard settings are mutable.
  $targets = @(foreach ($key in 'AZDO_PIPELINE_URL', 'AZDO_REPOSITORY_URL') {
      $uri = $null
      if ([uri]::TryCreate([string]$EnvironmentValues[$key], [UriKind]::Absolute, [ref]$uri) -and
          $uri.Scheme -eq 'https' -and $uri.Host -eq 'dev.azure.com' -and
          $uri.AbsolutePath -match '^/([A-Za-z0-9][A-Za-z0-9-]*)/([^/]+)/(?:_build|_git)(?:/|$)') {
        "$($Matches[1])/$([uri]::UnescapeDataString($Matches[2]))"
      }
    })
  $targets = @($targets | Sort-Object -Unique)
  if ($targets.Count -eq 1) { return $targets[0] }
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
  $easyAuthCreated = (& $getVal 'EASY_AUTH_ENTRA_APP_CREATED') -ieq 'true'
  $easyAuthObjectId = & $getVal 'EASY_AUTH_ENTRA_APP_OBJECT_ID'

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

  if (-not $easyAuthCreated -or [string]::IsNullOrWhiteSpace($easyAuthObjectId)) {
    $keysToMask.Add('EASY_AUTH_ENTRA_APP_OBJECT_ID')
    $preserved.Add('easyAuthApplication')
  }

  return [pscustomobject]@{
    DeleteRepository          = ($repoCreated -and -not [string]::IsNullOrWhiteSpace($repoId))
    DeletePipeline            = ($pipelineCreated -and -not [string]::IsNullOrWhiteSpace($pipelineId))
    DeleteServiceConnection   = ($scCreated -and -not [string]::IsNullOrWhiteSpace($scId))
    DeleteWorkloadApplication = ($appCreated -and -not [string]::IsNullOrWhiteSpace($appObjectId))
    DeleteEasyAuthApplication = ($easyAuthCreated -and -not [string]::IsNullOrWhiteSpace($easyAuthObjectId))
    KeysToMask                = @($keysToMask | Select-Object -Unique)
    PreservedResources        = @($preserved | Select-Object -Unique)
  }
}

function Protect-UnownedAdoResourcesBeforePreDown {
  [CmdletBinding()]
  param(
    [string]$EnvironmentName = $env:AZURE_ENV_NAME
  )

  $azdArgs = @('env', 'get-values', '--output', 'json')
  if (-not [string]::IsNullOrWhiteSpace($EnvironmentName)) {
    $azdArgs += @('-e', $EnvironmentName)
  }
  try {
    $raw = & azd @azdArgs 2>$null
    if ($LASTEXITCODE -ne 0) { throw "azd exited with code $LASTEXITCODE." }
    $envMap = $raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($envMap -isnot [hashtable] -or $envMap.Count -eq 0) { throw 'No environment values were returned.' }
    if ($EnvironmentName -and $envMap['AZURE_ENV_NAME'] -ine $EnvironmentName) { throw 'Environment name did not match.' }
  }
  catch {
    throw "ownership.unreadableEnvironment: Cannot verify azd environment ownership metadata. $($_.Exception.Message)"
  }

  $plan = Resolve-AdoCleanupOwnershipFilter -EnvironmentValues $envMap
  foreach ($key in $plan.KeysToMask) { $envMap.Remove($key) }

  if ($plan.DeleteRepository -or $plan.DeletePipeline -or $plan.DeleteServiceConnection) {
    $target = Get-AdoOwnershipTarget -EnvironmentValues $envMap
    if ($target) {
      $envMap['AZDO_ORGANIZATION'], $envMap['AZDO_PROJECT'] = $target -split '/', 2
    }
    else {
      Write-Warning 'Preserving Azure DevOps objects because their original organization and project could not be verified.'
      $envMap.Remove('AZDO_ORGANIZATION')
      $envMap.Remove('AZDO_PROJECT')
    }
  }

  if ($plan.PreservedResources.Count -gt 0) {
    Write-Host ("Ownership guard preserving reused/unowned resource(s): {0}" -f ($plan.PreservedResources -join ', '))
  }

  return $envMap
}

Export-ModuleMember -Function Get-AdoOwnershipTarget, Resolve-AdoCleanupOwnershipFilter, Protect-UnownedAdoResourcesBeforePreDown
