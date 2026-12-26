#Requires -Version 7.6
param(
  [Parameter(Mandatory)][ValidateSet("Matrix","Negative","Baseline","Conditional","Handoff")][string]$Case,
  [Parameter(Mandatory)][string]$PackageDirectory,
  [Parameter(Mandatory)][string]$Workspace
)
$ErrorActionPreference = 'Stop'
if ($env:TF_BUILD -or $env:GITHUB_ACTIONS) { throw 'Offline rehearsal only.' }
if (Test-Path -LiteralPath $Workspace) { throw 'Use a new workspace.' }
$Workspace = (New-Item -ItemType Directory -Path $Workspace).FullName
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. "$PSScriptRoot/Review.ps1"
. "$PSScriptRoot/Synthetic.ps1"
# Verify the rehearsal overlays the exact offline ADO runtime. A review commit
# can add files under review/maester300 only. No remote or CI lookup.
$base = (Get-ReviewSubject 0).commit
$tree = & git -C $repo rev-parse --verify "$base^{tree}"
if ($LASTEXITCODE -or $tree -cne 'f393ef1b7a8fb148fe099856cedf349d4616398e') { throw 'fixture.source' }
& git -C $repo merge-base --is-ancestor $base HEAD
if ($LASTEXITCODE) { throw 'fixture.history' }
& git -C $repo diff --quiet --no-ext-diff $base -- . ':(exclude)review/maester300/**'
if ($LASTEXITCODE) { throw 'fixture.runtimeChanged' }
foreach ($sourceFile in 'scripts/Maester.Assessment300.psm1','runtime-packages.maester300.lock.json') {
  $item = Get-Item -LiteralPath "$repo/$sourceFile"
  $blob = & git -C $repo rev-parse --verify "$($base):$sourceFile"
  if ($LASTEXITCODE -or $item.LinkType -or $blob -cne (& git -C $repo hash-object --no-filters -- $sourceFile)) {
    throw 'fixture.runtimeChanged'
  }
}
$runtime = Get-Content -LiteralPath (Join-Path $repo 'runtime-packages.maester300.lock.json') -Raw | ConvertFrom-Json
$modules = Join-Path $Workspace 'modules'
$null = New-Item -ItemType Directory -Path $modules
foreach ($binding in @{ Maester = '3.0.0'; Pester = '6.2.0'; 'Microsoft.Graph.Authentication' = '2.41.0' }.GetEnumerator()) {
  $name = $binding.Key
  $version = $binding.Value
  $pin = @($runtime.packages | Where-Object { $_.name -ceq $name -and $_.version -ceq $version })
  $package = Join-Path $PackageDirectory "$name.$version.nupkg"
  if ($pin.Count -ne 1 -or (Get-FileHash -LiteralPath $package -Algorithm SHA256).Hash -ine $pin[0].sha256) {
    throw "Package does not match the reviewed runtime lock for $name $version."
  }
  [IO.Compression.ZipFile]::ExtractToDirectory($package, (Join-Path $modules $name $version))
}
$env:PSModulePath = $modules + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
Import-Module "$modules/Pester/6.2.0/Pester.psd1"
Import-Module "$modules/Maester/3.0.0/Maester.psd1"
Import-Module (Join-Path $repo 'scripts/Maester.Assessment300.psm1')
$global:OfflineTransportAttempts = 0
foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph','Connect-AzAccount','Send-MtMail','Install-MtPack','Restore-MtPack') {
  Set-Item "function:global:$command" { $global:OfflineTransportAttempts++; throw 'Offline fixture forbids transport.' }
}
& (Get-Module Maester) {
  foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph','Send-MtMail','Install-MtPack','Restore-MtPack') {
    Set-Item "function:script:$command" { $global:OfflineTransportAttempts++; throw 'Offline fixture forbids module transport.' }
  }
}

$archive = Join-Path $PackageDirectory 'Maester.3.0.0.nupkg'
$profile = Get-ReviewProfile $archive
$catalog = Get-Maester300PinnedCatalog
$licenses = [string[]]($catalog.Tests.License -split '&' | Sort-Object -Unique)
$subject = Get-ReviewSubject 0
$directory = "$Workspace/packet-0"
New-SyntheticPacket $subject $profile $directory
$options = @{ Subject = $subject; Mask = 0; Directory = $directory; Archive = $archive; SyntheticLicense = $licenses }
Assert-Blocked 'default' { New-AdoReview @options } 'review.optInRequired'
Assert-Blocked 'untrusted packet' { New-AdoReview @options -OptIn } 'review.unapproved'

# Replace the empty registry only in this disposable fixture process.
$pins = Get-Content -LiteralPath "$PSScriptRoot/synthetic-pins.json" -Raw | ConvertFrom-Json -AsHashtable
function Get-ReviewPacketPin([string]$SubjectHash) {
  if (-not $pins.Contains($SubjectHash)) { throw 'review.unapproved' }
  $pins[$SubjectHash]
}

if ($Case -ceq 'Matrix') {
  $receipts = @(foreach ($mask in 0..7) {
    $options.Subject = Get-ReviewSubject $mask
    $options.Mask = $mask
    $options.Directory = "$Workspace/packet-$mask"
    if ($mask) { New-SyntheticPacket $options.Subject $profile $options.Directory }
    $review = New-AdoReview @options -OptIn
    Write-Host "mask=$mask native=914 excluded=$($review.BaselineExclusions)->$($review.ReviewExclusions) preview=$($review.Preview) long=$($review.LongRunning) delta=6"
    $review
  })
  Write-ReviewJson "$Workspace/matrix.json" $receipts
} elseif ($Case -ceq 'Negative') {
  . "$PSScriptRoot/Negative.ps1"
} else {
  . "$PSScriptRoot/OfflineGraph.ps1"
  . "$PSScriptRoot/Engine.ps1"
}
if ($global:OfflineTransportAttempts) { throw 'Unexpected transport attempt.' }
Write-Host "PASS $Case | synthetic only | coverageClaim=false"
