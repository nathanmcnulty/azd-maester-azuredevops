#Requires -Version 7.6
# Adapted from azd-maester-containerappjob 947aa005, Maester.CustomTests.psm1.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Maester.AssessmentAuthorization.psm1') -ErrorAction Stop
$ErrorActionPreference = 'Stop'
if (-not $IsLinux) { throw 'Custom package tools require Linux.' }
$script:MaxArchive = 8MB
$script:MaxFile = 1MB
$script:MaxExpanded = 16MB
$script:MaxFiles = 128
$script:Utf8 = [Text.UTF8Encoding]::new($false, $true)

function Get-CustomHash {
  param([byte[]]$Bytes)
  [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Assert-CustomLocalPath {
  param([string]$Path, [switch]$Directory)
  $item = Get-Item -LiteralPath $Path -Force
  if ($item.PSIsContainer -ne [bool]$Directory) { throw 'custom.invalidLocalPath' }
  for ($ancestor = $item; $null -ne $ancestor; $ancestor = $ancestor.Parent) {
    if ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'custom.invalidLocalPath' }
    if ($ancestor -is [IO.FileInfo]) {
      $ancestor = $ancestor.Directory
      if ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'custom.invalidLocalPath' }
    }
  }
  if (-not $Directory) {
    # GNU stat reports the Unix file type and link count without opening FIFOs or devices.
    $metadata = & stat -c '%f %h' -- $item.FullName
    if ($LASTEXITCODE -ne 0 -or $metadata -cnotmatch '^8[0-9a-f]{3} 1\z') { throw 'custom.invalidLocalPath' }
  }
}

function Read-CustomBytes {
  param([IO.Stream]$Stream, [long]$Limit)
  $buffer = [byte[]]::new(65536)
  $memory = [IO.MemoryStream]::new()
  try {
    while (($count = $Stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
      if ($memory.Length + $count -gt $Limit) { throw 'custom.sizeLimit' }
      $memory.Write($buffer, 0, $count)
    }
    ,$memory.ToArray()
  } finally { $memory.Dispose() }
}

function Read-CustomLocalFile {
  param([string]$Path, [long]$Limit)
  Assert-CustomLocalPath $Path
  $stream = [IO.File]::OpenRead((Get-Item -LiteralPath $Path -Force).FullName)
  try { Read-CustomBytes $stream $Limit }
  finally { $stream.Dispose() }
}

function Assert-CustomPath {
  param([string]$Path, $Paths)
  if ($Path.Length -gt 240 -or $Path -cnotmatch '^(?:[A-Za-z0-9_-][A-Za-z0-9_.-]*(?<!\.)/)*[A-Za-z0-9_-][A-Za-z0-9_.-]*\.(?:ps1|psm1|md)\z') {
    throw 'custom.invalidPath'
  }
  $parts = $Path.Split('/')
  $prefix = ''
  foreach ($part in $parts) {
    if ($part -match '^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|$)') { throw 'custom.invalidPath' }
    $prefix += $part
    $isFile = $prefix -ceq $Path
    if ($Paths.ContainsKey($prefix)) {
      if ($isFile -or $Paths[$prefix] -cne "$prefix/") { throw 'custom.pathCollision' }
    } else {
      $Paths.Add($prefix, $(if ($isFile) { $prefix } else { "$prefix/" }))
    }
    $prefix += '/'
  }
}

function Assert-CustomObject {
  param($Value, [string[]]$Keys)
  if ($Value -isnot [Collections.IDictionary] -or $Value.get_Count() -ne $Keys.Count) { throw 'custom.manifestShape' }
  foreach ($key in $Value.Keys) { if ($key -cnotin $Keys) { throw 'custom.manifestShape' } }
}

function Read-CustomManifest {
  param([byte[]]$Bytes)
  $json = $script:Utf8.GetString($Bytes)
  $document = [Text.Json.JsonDocument]::Parse($json)
  try {
    $pending = [Collections.Generic.Stack[Text.Json.JsonElement]]::new()
    $pending.Push($document.RootElement)
    while ($pending.Count) {
      $element = $pending.Pop()
      switch ($element.ValueKind) {
        Object {
          $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          foreach ($property in $element.EnumerateObject()) {
            if (-not $keys.Add($property.Name)) { throw 'custom.manifestShape' }
            $pending.Push($property.Value)
          }
        }
        Array { foreach ($child in $element.EnumerateArray()) { $pending.Push($child) } }
      }
    }
  } finally { $document.Dispose() }
  $manifest = ConvertFrom-Json -InputObject $json -AsHashtable -DateKind String
  Assert-CustomObject $manifest @('SchemaVersion','PackageId','SourceRepository','SourceRevision','Host','TenantId','SubscriptionId','Maester','Pester','PowerShellMinimum','ArchiveSha256','ArchiveLength','Files','PermissionRequirements','PermissionGaps')
  foreach ($key in 'PackageId','SourceRepository','SourceRevision','Host','TenantId','SubscriptionId','Maester','Pester','PowerShellMinimum','ArchiveSha256') {
    if ($manifest[$key] -isnot [string]) { throw 'custom.manifestShape' }
  }
  if ($manifest.SchemaVersion -isnot [long] -or $manifest.SchemaVersion -ne 1 -or
      $manifest.PackageId -cnotmatch '^[A-Z][A-Z0-9-]{0,31}\z' -or
      $manifest.SourceRepository -cnotmatch '^https://[a-z0-9][a-z0-9.-]+/[A-Za-z0-9_-][A-Za-z0-9_./-]{0,190}\z' -or
      $manifest.SourceRepository.Substring(8) -match '/\.{1,2}(?:/|$)|//' -or
      $manifest.SourceRevision -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})\z' -or $manifest.SourceRevision -match '^0+$' -or
      $manifest.Host -cne 'azure-devops' -or $manifest.Maester -cne '2.2.0' -or $manifest.Pester -cne '6.2.0' -or $manifest.PowerShellMinimum -cne '7.6' -or
      $manifest.ArchiveSha256 -cnotmatch '^[0-9a-f]{64}\z' -or $manifest.ArchiveLength -isnot [long] -or
      $manifest.ArchiveLength -lt 1 -or $manifest.ArchiveLength -gt $script:MaxArchive) { throw 'custom.invalidManifest' }
  foreach ($key in 'TenantId','SubscriptionId') {
    $id = [guid]::Empty
    if (-not [guid]::TryParseExact($manifest[$key], 'D', [ref]$id) -or $id -eq [guid]::Empty) { throw 'custom.invalidTarget' }
  }
  foreach ($key in 'PermissionRequirements','PermissionGaps') {
    if ($manifest[$key] -isnot [array] -or $manifest[$key].Count -gt 32) { throw 'custom.invalidPermissions' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($permission in $manifest[$key]) {
      if ($permission -isnot [string] -or $permission -cnotmatch '^[A-Za-z0-9][A-Za-z0-9 ./_:-]{0,127}\z' -or -not $seen.Add($permission)) {
        throw 'custom.invalidPermissions'
      }
    }
  }
  if ($manifest.Files -isnot [array] -or $manifest.Files.Count -lt 1 -or $manifest.Files.Count -gt $script:MaxFiles) { throw 'custom.fileLimit' }
  $paths = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
  $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $idPattern = '^CUSTOM\.' + [regex]::Escape($manifest.PackageId) + '\.[A-Z0-9][A-Z0-9.-]{0,47}\z'
  $total = 0L
  foreach ($file in $manifest.Files) {
    Assert-CustomObject $file @('Path','Length','Sha256','TestIds')
    if ($file.Path -isnot [string] -or $file.Length -isnot [long] -or $file.Length -lt 1 -or $file.Length -gt $script:MaxFile -or
        $file.Sha256 -isnot [string] -or $file.Sha256 -cnotmatch '^[0-9a-f]{64}\z' -or $file.TestIds -isnot [array]) { throw 'custom.invalidFile' }
    Assert-CustomPath $file.Path $paths
    $isTest = $file.Path.EndsWith('.Tests.ps1', [StringComparison]::Ordinal)
    if (($file.Path -match '\.tests\.ps1\z' -and -not $isTest) -or $isTest -ne ($file.TestIds.Count -gt 0)) { throw 'custom.invalidTests' }
    foreach ($testId in $file.TestIds) {
      if ($testId -isnot [string] -or $testId -cnotmatch $idPattern -or -not $ids.Add($testId) -or $ids.Count -gt 128) { throw 'custom.invalidTestId' }
    }
    $total += $file.Length
    if ($total -gt $script:MaxExpanded) { throw 'custom.sizeLimit' }
  }
  if ($ids.Count -eq 0) { throw 'custom.invalidTests' }
  $manifest
}

function Get-CustomTestIds {
  param([string]$Path, [byte[]]$Bytes)
  if ($Path -cnotmatch '\.ps(?:1|m1)\z') { return }
  $tokens = $null
  $errors = $null
  $ast = [Management.Automation.Language.Parser]::ParseInput($script:Utf8.GetString($Bytes), [ref]$tokens, [ref]$errors)
  if ($errors.Count) { throw 'custom.invalidScript' }
  foreach ($command in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -match '(?:^|\\)It$' }, $true)) {
    if ($command.GetCommandName() -ine 'It' -or $command.InvocationOperator -ne 'Unknown' -or $command.CommandElements.Count -lt 2 -or
        $command.CommandElements[1] -isnot [Management.Automation.Language.StringConstantExpressionAst] -or
        $command.CommandElements[1].Value -cnotmatch '^([^:]+): [^<>\r\n]+\z') { throw 'custom.literalTestNameRequired' }
    $Matches[1]
  }
}

function Read-MaesterCustomPackage {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$PackageRoot, [Parameter(Mandatory)][string]$ManifestSha256)
  Assert-CustomLocalPath $PackageRoot -Directory
  $manifestBytes = Read-CustomLocalFile (Join-Path $PackageRoot 'manifest.json') 128KB
  if ($ManifestSha256 -cnotmatch '^[0-9a-f]{64}\z' -or (Get-CustomHash $manifestBytes) -cne $ManifestSha256) { throw 'custom.manifestHashMismatch' }
  $manifest = Read-CustomManifest $manifestBytes
  $archiveBytes = Read-CustomLocalFile (Join-Path $PackageRoot 'package.zip') $script:MaxArchive
  if ($archiveBytes.Length -ne $manifest.ArchiveLength -or (Get-CustomHash $archiveBytes) -cne $manifest.ArchiveSha256) { throw 'custom.archiveMismatch' }
  $memory = [IO.MemoryStream]::new($archiveBytes, $false)
  $files = [Collections.Generic.Dictionary[string,byte[]]]::new([StringComparer]::Ordinal)
  try {
    $zip = [IO.Compression.ZipArchive]::new($memory, [IO.Compression.ZipArchiveMode]::Read)
    try {
      if ($zip.Entries.Count -ne $manifest.Files.Count) { throw 'custom.inventoryMismatch' }
      $inventory = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
      foreach ($file in $manifest.Files) { $inventory.Add($file.Path, $file) }
      foreach ($entry in $zip.Entries) {
        $type = ($entry.ExternalAttributes -shr 16) -band 0xf000
        if (-not $inventory.ContainsKey($entry.FullName) -or $files.ContainsKey($entry.FullName) -or
            $type -notin @(0,0x8000) -or ($entry.ExternalAttributes -band 0x410)) { throw 'custom.unsafeArchiveEntry' }
        $file = $inventory[$entry.FullName]
        if ($entry.Length -ne $file.Length) { throw 'custom.inventoryMismatch' }
        $stream = $entry.Open()
        try { $bytes = Read-CustomBytes $stream $file.Length }
        finally { $stream.Dispose() }
        if ($bytes.Length -ne $file.Length -or (Get-CustomHash $bytes) -cne $file.Sha256) { throw 'custom.inventoryMismatch' }
        $files.Add($file.Path, $bytes)
      }
    } finally { $zip.Dispose() }
  } finally { $memory.Dispose() }
  foreach ($file in $manifest.Files) {
    $ids = @(Get-CustomTestIds $file.Path $files[$file.Path])
    if (($ids -join ',') -cne ($file.TestIds -join ',')) { throw 'custom.testInventoryMismatch' }
  }
  [pscustomobject]@{ Manifest = $manifest; ManifestSha256 = $ManifestSha256; ManifestBytes = $manifestBytes; ArchiveBytes = $archiveBytes; Files = $files }
}

function New-MaesterCustomPackage {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$SourcePath, [Parameter(Mandatory)][string]$Destination,
    [Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)][string]$SourceRepository,
    [Parameter(Mandatory)][string]$SourceRevision, [Parameter(Mandatory)][guid]$TenantId,
    [Parameter(Mandatory)][guid]$SubscriptionId, [string[]]$PermissionRequirements = @(),
    [string[]]$PermissionGaps = @()
  )
  Assert-CustomLocalPath $SourcePath -Directory
  $source = (Get-Item -LiteralPath $SourcePath -Force).FullName
  $destinationFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
  Assert-CustomLocalPath ([IO.Path]::GetDirectoryName($destinationFull)) -Directory
  if ($destinationFull.StartsWith($source.TrimEnd('/') + '/', [StringComparison]::Ordinal) -or (Test-Path -LiteralPath $destinationFull)) {
    throw 'custom.destinationExistsOrInsideSource'
  }
  $files = [Collections.Generic.List[object]]::new()
  $paths = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
  $total = 0L
  $staging = [IO.Directory]::CreateTempSubdirectory('maester-package-').FullName
  try {
    $archivePath = Join-Path $staging 'package.zip'
    $zip = [IO.Compression.ZipFile]::Open($archivePath, [IO.Compression.ZipArchiveMode]::Create)
    try {
      foreach ($item in (Get-ChildItem -LiteralPath $source -Recurse -Force | Sort-Object FullName -CaseSensitive)) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'custom.invalidLocalPath' }
        if ($item.PSIsContainer) { continue }
        $path = [IO.Path]::GetRelativePath($source, $item.FullName)
        Assert-CustomPath $path $paths
        if ($files.Count -ge $script:MaxFiles) { throw 'custom.fileLimit' }
        $bytes = Read-CustomLocalFile $item.FullName $script:MaxFile
        $total += $bytes.Length
        if ($total -gt $script:MaxExpanded) { throw 'custom.sizeLimit' }
        $files.Add([ordered]@{ Path = $path; Length = $bytes.Length; Sha256 = Get-CustomHash $bytes; TestIds = @(Get-CustomTestIds $path $bytes) })
        $entry = $zip.CreateEntry($path, [IO.Compression.CompressionLevel]::Optimal)
        $entry.LastWriteTime = [datetimeoffset]'2000-01-01T00:00:00Z'
        $stream = $entry.Open()
        try { $stream.Write($bytes) }
        finally { $stream.Dispose() }
      }
    } finally { $zip.Dispose() }
    $archive = Read-CustomLocalFile $archivePath $script:MaxArchive
    $manifest = [ordered]@{
      SchemaVersion = 1; PackageId = $PackageId; SourceRepository = $SourceRepository; SourceRevision = $SourceRevision
      Host = 'azure-devops'; TenantId = $TenantId.ToString(); SubscriptionId = $SubscriptionId.ToString()
      Maester = '2.2.0'; Pester = '6.2.0'; PowerShellMinimum = '7.6'
      ArchiveSha256 = Get-CustomHash $archive; ArchiveLength = $archive.Length; Files = $files.ToArray()
      PermissionRequirements = $PermissionRequirements; PermissionGaps = $PermissionGaps
    }
    $bytes = $script:Utf8.GetBytes(($manifest | ConvertTo-Json -Depth 6))
    $hash = Get-CustomHash $bytes
    [IO.File]::WriteAllBytes((Join-Path $staging 'manifest.json'), $bytes)
    $null = Read-MaesterCustomPackage $staging $hash
    # Move atomically within the destination parent, including when /tmp is another filesystem.
    $parent = [IO.Path]::GetDirectoryName($destinationFull)
    $nearby = Join-Path $parent ('.maester-package-' + [guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($nearby, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute')
    try {
      [IO.File]::WriteAllBytes((Join-Path $nearby 'manifest.json'), $bytes)
      [IO.File]::WriteAllBytes((Join-Path $nearby 'package.zip'), $archive)
      [IO.Directory]::Move($nearby, $destinationFull)
    } finally {
      if ([IO.Directory]::Exists($nearby)) { [IO.Directory]::Delete($nearby, $true) }
    }
    [pscustomobject]@{ Path = $destinationFull; ManifestSha256 = $hash; ArchiveSha256 = $manifest.ArchiveSha256 }
  } finally { [IO.Directory]::Delete($staging, $true) }
}

function Get-CustomCompositeInventory {
  param([string]$TestsPath)
  Assert-CustomLocalPath $TestsPath -Directory
  $inventory = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  foreach ($item in Get-ChildItem -LiteralPath $TestsPath -Recurse -Force) {
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'custom.compositeChanged' }
    $path = [IO.Path]::GetRelativePath($TestsPath, $item.FullName)
    $value = if ($item.PSIsContainer) { 'directory' } else { (Get-FileHash -LiteralPath $item.FullName).Hash }
    $inventory.Add($path, $value)
  }
  ,$inventory
}

function Assert-CustomBuiltInPaths {
  param($Package, $BuiltInInventory)
  $lockedPaths = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($path in $BuiltInInventory.Keys) {
    # All package paths are ASCII. Normalize the locked names before comparing.
    if (-not $lockedPaths.TryAdd($path.Normalize(), $path)) { throw 'custom.builtInPathCollision' }
  }
  foreach ($file in $Package.Manifest.Files) {
    $path = "Custom/$($file.Path)"
    if ($lockedPaths.ContainsKey($path)) { throw 'custom.builtInPathCollision' }
    for ($parent = [IO.Path]::GetDirectoryName($path); $parent; $parent = [IO.Path]::GetDirectoryName($parent)) {
      if ($lockedPaths.ContainsKey($parent) -and
          ($lockedPaths[$parent] -cne $parent -or $BuiltInInventory[$parent] -cne 'directory')) {
        throw 'custom.builtInPathCollision'
      }
    }
  }
}

function Add-MaesterCustomTests {
  [CmdletBinding()]
  param([Parameter(Mandatory)]$Package, [Parameter(Mandatory)][string]$TestsPath)
  Assert-CustomLocalPath $TestsPath -Directory
  if ($Package.Manifest.PermissionGaps.Count) { throw 'custom.unresolvedPermissions' }
  $builtInInventory = Get-CustomCompositeInventory $TestsPath
  Assert-CustomBuiltInPaths $Package $builtInInventory
  $ids = @($Package.Manifest.Files | ForEach-Object { $_.TestIds })
  $pattern = '(?i)(?<![A-Za-z0-9.-])(?:' + (($ids | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?![A-Za-z0-9.-])'
  foreach ($path in $builtInInventory.Keys) {
    if ($builtInInventory[$path] -ne 'directory' -and $path -match '\.ps(?:1|m1)\z' -and
        [IO.File]::ReadAllText((Join-Path $TestsPath $path)) -match $pattern) { throw 'custom.builtInTestIdCollision' }
  }
  $customRoot = Join-Path $TestsPath 'Custom'
  foreach ($file in $Package.Manifest.Files) {
    $path = Join-Path $customRoot $file.Path
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try { $stream.Write($Package.Files[$file.Path]) }
    finally { $stream.Dispose() }
    [IO.File]::SetUnixFileMode($path, [IO.UnixFileMode]::UserRead)
  }
  $inventory = Get-CustomCompositeInventory $TestsPath
  foreach ($path in $builtInInventory.Keys) {
    if (-not $inventory.ContainsKey($path) -or $inventory[$path] -cne $builtInInventory[$path]) {
      throw 'custom.compositeChanged'
    }
  }
  foreach ($file in $Package.Manifest.Files) {
    if (-not $inventory.ContainsKey("Custom/$($file.Path)") -or $inventory["Custom/$($file.Path)"] -ine $file.Sha256) {
      throw 'custom.compositeChanged'
    }
  }
  ,$inventory
}

function Assert-MaesterCustomComposite {
  param([string]$TestsPath, $ExpectedInventory)
  $actual = Get-CustomCompositeInventory $TestsPath
  if ($actual.Count -ne $ExpectedInventory.Count) { throw 'custom.compositeChanged' }
  foreach ($path in $ExpectedInventory.Keys) {
    if (-not $actual.ContainsKey($path) -or $actual[$path] -cne $ExpectedInventory[$path]) { throw 'custom.compositeChanged' }
  }
}

function Assert-MaesterCustomTarget {
  param($Package, [string]$GraphTenantId, [string]$AzureTenantId, [string]$AzureSubscriptionId)
  if ($GraphTenantId -ine $Package.Manifest.TenantId -or $AzureTenantId -ine $GraphTenantId -or
      $AzureSubscriptionId -ine $Package.Manifest.SubscriptionId) { throw 'custom.targetMismatch' }
}

function Get-MaesterCustomEvidence {
  param($Package, [object[]]$Output, [string]$TestsPath)
  $results = @($Output | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Tests'] })
  if ($results.Count -ne 1) { throw 'custom.resultMissingOrAmbiguous' }
  $result = $results[0]
  $expected = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
  $packagePaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($file in $Package.Manifest.Files) {
    $path = Join-Path $TestsPath "Custom/$($file.Path)"
    $null = $packagePaths.Add($path)
    foreach ($id in $file.TestIds) { $expected.Add($id, $path) }
  }
  $cases = [ordered]@{}
  foreach ($test in $result.Tests) {
    $id = [string]$test.Id
    $path = if ($test.ScriptBlockFile) { [IO.Path]::GetFullPath($test.ScriptBlockFile) } else { '' }
    $fromPackage = $packagePaths.Contains($path)
    if (-not $fromPackage -and -not $expected.ContainsKey($id)) { continue }
    if (-not $expected.ContainsKey($id) -or $expected[$id] -cne $path -or $cases.Contains($id)) {
      throw 'custom.resultInventoryMismatch'
    }
    $cases.Add($test.Id, $test.Result)
  }
  if ($cases.Count -ne $expected.Count -or @($cases.Keys | Where-Object { $_ -cnotin $expected.Keys }).Count) {
    throw 'custom.resultInventoryMismatch'
  }
  $executed = @($cases.Keys | Where-Object { $cases[$_] -cnotin @('Skipped','NotRun') } | Sort-Object -CaseSensitive)
  if (-not $executed.Count) { throw 'custom.noTestsExecuted' }
  $manifest = $Package.Manifest
  [ordered]@{
    PackageId = $manifest.PackageId; SourceRepository = $manifest.SourceRepository; SourceRevision = $manifest.SourceRevision
    ManifestSha256 = $Package.ManifestSha256; ArchiveSha256 = $manifest.ArchiveSha256
    Host = $manifest.Host
    TargetSha256 = Get-CustomHash ($script:Utf8.GetBytes("$($manifest.TenantId.ToLowerInvariant())/$($manifest.SubscriptionId.ToLowerInvariant())"))
    Verified = $true; DiscoveredCount = $cases.Count; ExecutedCount = $executed.Count; ExecutedIds = $executed; Cases = $cases
  }
}

function Assert-AzureDevOpsCustomAssessment {
  param([object[]]$Output, [int]$PesterExitCode, [string]$JunitPath, [string]$ExpectedReportPath)
  if ($Output.Count -ne 1 -or $null -eq $Output[0] -or -not $Output[0].PSObject.Properties['Tests']) {
    throw 'custom.resultMissingOrAmbiguous'
  }
  $result = $Output[0]
  $tests = @($result.Tests)
  if ($result.CurrentVersion -isnot [version] -or $result.CurrentVersion -ne [version]'2.2.0' -or
      $result.EndOfJson -isnot [string] -or $result.EndOfJson -cne 'EndOfJson' -or
      $result.Result -isnot [string] -or $result.Result -cnotin @('Passed','Failed') -or
      $tests.Count -eq 0 -or $result.TotalCount -isnot [int] -or $result.TotalCount -ne $tests.Count -or
      $result.ErrorCount -isnot [int] -or $result.ErrorCount -ne 0) {
    throw 'custom.assessmentInvalid'
  }
  $assertions = 0
  $counts = @{ Passed = 0; Failed = 0; Skipped = 0; NotRun = 0; Investigate = 0 }
  foreach ($test in $tests) {
    if ($test.Result -isnot [string] -or $test.Result -cnotin @('Passed','Failed','Skipped','NotRun','Investigate')) { throw 'custom.assessmentInvalid' }
    $counts[$test.Result]++
    if ($test.Result -ceq 'Failed') { Assert-MaesterAuthorizationSensitiveFinding -Test $test }
    $records = @($test.ErrorRecord | Where-Object { $null -ne $_ })
    $allowed = switch -CaseSensitive ($test.Result) {
      'Failed' { 'PesterAssertionFailed' }
      'Skipped' { 'PesterTestSkipped' }
      'Investigate' { 'PesterAssertionFailed'; 'PesterTestSkipped'; 'PesterTestInconclusive' }
    }
    if (($test.Result -ceq 'Failed' -and -not $records.Count) -or
        @($records | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] -or $_.FullyQualifiedErrorId -cnotin $allowed }).Count) {
      throw 'custom.assessmentExecutionFailed'
    }
    if (@($records | Where-Object FullyQualifiedErrorId -CEQ 'PesterAssertionFailed').Count) {
      $assertions++
    }
  }
  if ($PesterExitCode -ne $assertions -or ($counts.Passed + $assertions) -eq 0 -or
      ($PesterExitCode -eq 0) -ne ($result.Result -ceq 'Passed')) {
    throw 'custom.assessmentExecutionFailed'
  }
  foreach ($status in $counts.Keys) {
    $reportedCount = $result.PSObject.Properties["${status}Count"]?.Value
    if ($reportedCount -isnot [int] -or $reportedCount -ne $counts[$status]) { throw 'custom.assessmentInvalid' }
  }

  $junit = Get-Item -LiteralPath $JunitPath -Force -ErrorAction SilentlyContinue
  if ($null -eq $junit -or $junit.PSIsContainer -or $junit.Length -le 0 -or ($junit.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'custom.assessmentInvalid'
  }
  $settings = [Xml.XmlReaderSettings]::new()
  $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
  $settings.XmlResolver = $null
  $settings.MaxCharactersInDocument = 16MB
  $reader = [Xml.XmlReader]::Create($JunitPath, $settings)
  try {
    $xml = [Xml.XmlDocument]::new()
    $xml.XmlResolver = $null
    $xml.Load($reader)
  } finally { $reader.Dispose() }
  if ($xml.DocumentElement.get_Name() -cne 'testsuites' -or $xml.DocumentElement.GetAttribute('errors') -cne '0' -or
      $xml.DocumentElement.GetAttribute('tests') -cne [string]$tests.Count -or
      $xml.DocumentElement.GetAttribute('failures') -cne [string]$assertions) { throw 'custom.assessmentInvalid' }

  if (-not [string]::Equals($result.OutputFiles.OutputHtmlFile, $ExpectedReportPath, [StringComparison]::Ordinal)) {
    throw 'custom.reportInvalid'
  }
  $report = Get-Item -LiteralPath $ExpectedReportPath -Force -ErrorAction SilentlyContinue
  if ($null -eq $report -or $report.PSIsContainer -or $report.Length -le 0 -or ($report.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'custom.reportInvalid'
  }
  [pscustomobject]@{ Path = $report.FullName; FailedCount = $counts.Failed }
}

function Invoke-MaesterAzureDevOpsCustomAssessment {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Package,
    [Parameter(Mandatory)][string]$BuiltInTestsPath,
    [Parameter(Mandatory)][hashtable]$InvokeParameters
  )
  $ErrorActionPreference = 'Stop'
  if ($env:MAESTER_FOLDER_DRIFT) { throw 'custom.ambientDriftNotAllowed' }
  if ($InvokeParameters['MailRecipient'] -or $InvokeParameters['TeamId'] -or $InvokeParameters['TeamChannelWebhookUri']) {
    throw 'custom.upstreamNotificationsNotAllowed'
  }
  $outputFolder = $InvokeParameters['OutputFolder']
  if ($outputFolder -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($outputFolder)) { throw 'custom.reportInvalid' }
  if (-not (Test-Path -LiteralPath $outputFolder)) {
    New-Item -Path $outputFolder -ItemType Directory -ErrorAction Stop | Out-Null
  }
  $outputDirectory = Get-Item -LiteralPath $outputFolder -Force -ErrorAction Stop
  if (-not $outputDirectory.PSIsContainer -or ($outputDirectory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      (Get-ChildItem -LiteralPath $outputDirectory.FullName -Force | Select-Object -First 1)) {
    throw 'custom.reportInvalid'
  }
  $workspace = [IO.Directory]::CreateTempSubdirectory('maester-ado-custom-').FullName
  try {
    $testsPath = Join-Path $workspace 'tests'
    $builtInInventory = Get-CustomCompositeInventory $BuiltInTestsPath
    Copy-Item -LiteralPath $BuiltInTestsPath -Destination $testsPath -Recurse -Force
    Assert-MaesterCustomComposite $testsPath $builtInInventory
    $inventory = Add-MaesterCustomTests $Package $testsPath
    $junit = Join-Path $workspace 'pester.xml'
    $parameters = $InvokeParameters.Clone()
    $parameters.Path = $testsPath
    $parameters.OutputFolder = $outputDirectory.FullName
    $parameters.OutputFolderFileName = 'assessment'
    $parameters.PassThru = $true
    $parameters.SkipVersionCheck = $true
    $parameters.DisableTelemetry = $true
    $configuration = $parameters.PesterConfiguration
    $configuration.Run.ExcludePath = @($configuration.Run.ExcludePath.Value) +
      (Join-Path $testsPath 'Maester/Drift/MT1060Drift.tests.ps1')
    $parameters.PesterConfiguration.TestResult.Enabled = $true
    $parameters.PesterConfiguration.TestResult.OutputFormat = 'JUnitXml'
    $parameters.PesterConfiguration.TestResult.OutputPath = $junit
    Assert-MaesterCustomComposite $testsPath $inventory
    $invocationErrors = @()
    $savedExitCode = Get-Variable LASTEXITCODE -Scope Global -ValueOnly -ErrorAction Ignore
    try {
      $global:LASTEXITCODE = -1
      $output = @(Invoke-Maester @parameters -ErrorAction Stop -ErrorVariable invocationErrors 2>&1)
      $pesterExitCode = $global:LASTEXITCODE
    }
    finally {
      if ($null -eq $savedExitCode) { Remove-Variable LASTEXITCODE -Scope Global }
      else { $global:LASTEXITCODE = $savedExitCode }
    }
    if ($output.Where({ $_ -is [Management.Automation.ErrorRecord] }, 'First').Count) {
      throw 'custom.assessmentExecutionFailed'
    }
    Assert-MaesterAssessmentRequests -TestsPath $testsPath -InvocationErrors $invocationErrors
    $report = Assert-AzureDevOpsCustomAssessment $output $pesterExitCode $junit (Join-Path $parameters.OutputFolder 'assessment.html')
    [pscustomobject]@{
      ReportPath = $report.Path
      FailedCount = $report.FailedCount
      Evidence = Get-MaesterCustomEvidence $Package $output $testsPath
    }
  } finally { [IO.Directory]::Delete($workspace, $true) }
}

Export-ModuleMember -Function New-MaesterCustomPackage, Read-MaesterCustomPackage, Add-MaesterCustomTests, Assert-MaesterCustomComposite, Assert-MaesterCustomTarget, Get-MaesterCustomEvidence, Invoke-MaesterAzureDevOpsCustomAssessment
