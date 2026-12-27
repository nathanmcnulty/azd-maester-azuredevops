#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$PackageDirectory)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$work = [IO.Directory]::CreateTempSubdirectory('ado-drift-3-').FullName
$ambient = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
try {
  $lock = Get-Content (Join-Path $repo 'runtime-packages.lock.json') -Raw | ConvertFrom-Json
  $lock.packages = @($lock.packages | Where-Object name -CEQ 'Maester')
  if ($lock.packages.Count -ne 1 -or $lock.packages[0].version -cne '3.0.0') { throw 'Expected the production Maester pin.' }
  $subset = Join-Path $work 'packages.json'
  $lock | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $subset
  & (Join-Path $repo 'scripts/Install-LockedModules.ps1') -LockPath $subset -DestinationRoot $work -PackageDirectory $PackageDirectory
  Import-Module (Join-Path $work 'Maester/3.0.0/Maester.psd1') -Force
  Import-Module (Join-Path $repo 'scripts/Maester.DriftRun.psm1') -Force
  Import-Module (Join-Path $repo 'scripts/Maester.DriftInputs.psm1') -Force
  $transport = [Collections.Generic.List[string]]::new()
  & (Get-Module Maester) {
    param($Attempts)
    foreach ($name in 'Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph','Connect-AzAccount') {
      Set-Item "function:script:$name" -Value { $Attempts.Add($MyInvocation.MyCommand.Name); throw 'Transport forbidden.' }.GetNewClosure()
    }
  } $transport

  $inputRoot = (New-Item -ItemType Directory -Path (Join-Path $work 'inputs')).FullName
  $tenant = '11111111-1111-4111-8111-111111111111'
  $runId = '22222222-2222-4222-8222-222222222222'
  $revision = 'a' * 40
  $schema = @{type='object';properties=@{enabled=@{type='boolean'};ignored=@{type='string';maxLength=32}};required=@('enabled','ignored');additionalProperties=$false}
  $identity = @{schemaVersion='2.0';maesterVersion='3.0.0';tenantId=$tenant;environment='fixture';host='azuredevops';normalizationRevision='identity.v1'}
  $baseline = $identity + @{revision=$revision;approvalReference='offline-fixture';cases=@()}
  $current = $identity + @{runId=$runId;producerId='fixture';producerRevision=$revision;capturedAt=[datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ');cases=@()}
  foreach ($id in 'equal','changed') {
    $before = Join-Path $inputRoot "$id.baseline.json"
    $after = Join-Path $inputRoot "$id.current.json"
    [IO.File]::WriteAllText($before, '{"enabled":true,"ignored":"baseline-secret"}')
    $afterValue = @{enabled=($id -eq 'equal');ignored='current-secret'} | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($after, $afterValue)
    $baseline.cases += @{id=$id;sha256=(Get-FileHash $before).Hash.ToLowerInvariant();length=(Get-Item $before).Length;schemaRevision='fixture.v1';schema=$schema;excludeProperties=@('ignored')}
    $current.cases += @{id=$id;sha256=(Get-FileHash $after).Hash.ToLowerInvariant();length=(Get-Item $after).Length}
  }
  $baselineFile = Join-Path $inputRoot 'baseline-manifest.json'
  $currentFile = Join-Path $inputRoot 'current-manifest.json'
  [IO.File]::WriteAllText($baselineFile, ($baseline | ConvertTo-Json -Depth 20 -Compress))
  $current.baselineManifestSha256 = (Get-FileHash $baselineFile).Hash.ToLowerInvariant()
  [IO.File]::WriteAllText($currentFile, ($current | ConvertTo-Json -Depth 20 -Compress))
  $run = New-MaesterDriftRunRoot
  try {
    $settings = @{
      InputRoot=$inputRoot;StagingParent=$run.StagingParent;TenantId=$tenant;Environment='fixture';RunId=$runId
      ExpectedBaselineManifestSha256=$current.baselineManifestSha256
      ExpectedCurrentManifestSha256=(Get-FileHash $currentFile).Hash.ToLowerInvariant()
      ProducerId='fixture';ProducerRevision=$revision
    }
    $receipt = Initialize-MaesterDriftInput @settings
    $env:MAESTER_FOLDER_DRIFT = 'unapproved-ambient'
    $result = Invoke-MaesterApprovedDrift -Receipt $receipt -RunRoot $run.Root -OutputParent $run.OutputParent
    $rows = @($result.Result.Tests | Where-Object Result -CNE 'NotRun')
    $junit = [xml](Get-Content -LiteralPath $result.JunitPath -Raw)
    if ($rows.Count -ne 8 -or $result.Result.PassedCount -ne 7 -or $result.Result.FailedCount -ne 1 -or
        @($rows | Where-Object Result -CEQ 'Failed')[0].Id -cne 'MT.1060.changed.4' -or
        $junit.testsuites.tests -cne '8' -or $junit.testsuites.failures -cne '1' -or
        $env:MAESTER_FOLDER_DRIFT -cne 'unapproved-ambient' -or (Test-Path $receipt.StageRoot)) {
      throw 'Drift comparison, report inventory or cleanup did not match the approved run.'
    }
    if ((Get-Content -LiteralPath $result.OutputJsonPath -Raw) -match '(baseline|current)-secret' -or $transport.Count) {
      throw 'A configured exclusion or the offline transport boundary failed.'
    }
    'Maester 3.0.0 native drift verified with eight results, one finding, exact JUnit and private staging cleanup.'
  }
  finally { Remove-DriftOwnedDirectory -Path $run.Root -Parent $run.Parent -LeafPattern ('^' + [regex]::Escape($run.Leaf) + '\z') }
}
finally {
  $restore = if ($null -eq $ambient) { [Management.Automation.Language.NullString]::Value } else { $ambient }
  [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restore, 'Process')
  [IO.Directory]::Delete($work, $true)
}
