Describe 'Reviewed local custom packages' -Skip:(-not $IsLinux) {
  BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $repo 'scripts/Maester.CustomTests.psm1') -Force
    $tenant = [guid]'11111111-1111-4111-8111-111111111111'
    $subscription = [guid]'22222222-2222-4222-8222-222222222222'
    function New-FixturePackage {
      param([string[]]$Gaps = @())
      New-MaesterCustomPackage -SourcePath $source -Destination $destination -PackageId DEMO `
        -SourceRepository https://example.org/reviewed -SourceRevision ('a' * 40) `
        -TenantId $tenant -SubscriptionId $subscription -PermissionGaps $Gaps
    }

    function Update-FixtureManifest {
      param([scriptblock]$Change)
      $manifestPath = Join-Path $destination 'manifest.json'
      $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
      & $Change $manifest
      $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath
      (Get-FileHash -LiteralPath $manifestPath).Hash.ToLowerInvariant()
    }
  }

  BeforeEach {
    $root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $source = (New-Item -ItemType Directory -Path "$root/source").FullName
    $destination = "$root/package"
    $composite = (New-Item -ItemType Directory -Path "$root/tests").FullName
    @'
Describe 'Inert fixture' {
    It 'CUSTOM.DEMO.1: Synthetic arithmetic' { 42 | Should -Be 42 }
}
'@ | Set-Content "$source/Arithmetic.Tests.ps1"
  }

  It 'binds deterministic package bytes to the approved Azure DevOps manifest digest' {
    $built = New-FixturePackage
    $second = New-MaesterCustomPackage $source "$root/second" DEMO https://example.org/reviewed ('a' * 40) $tenant $subscription
    $second.ManifestSha256 | Should -BeExactly $built.ManifestSha256
    $verified = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $verified.Manifest.Host | Should -BeExactly 'azure-devops'
    $verified.Manifest.Maester | Should -BeExactly '2.2.0'
    $verified.Manifest.ArchiveSha256 | Should -BeExactly $built.ArchiveSha256
  }

  It 'rejects a wrong manifest pin and changed archive bytes' {
    $built = New-FixturePackage
    { Read-MaesterCustomPackage $destination ('b' * 64) } | Should -Throw '*custom.manifestHashMismatch*'
    Add-Content "$destination/package.zip" 'changed'
    { Read-MaesterCustomPackage $destination $built.ManifestSha256 } | Should -Throw '*custom.archiveMismatch*'
  }

  It 'rejects paths and ID collisions before returning any package' -ForEach @(
    @{ Path = '../Arithmetic.Tests.ps1'; Failure = 'invalidPath' },
    @{ Path = 'dir/%2e%2e/Arithmetic.Tests.ps1'; Failure = 'invalidPath' },
    @{ Path = 'C:/Arithmetic.Tests.ps1'; Failure = 'invalidPath' },
    @{ Path = 'arithmetic.Tests.ps1'; Failure = 'pathCollision' },
    @{ Path = 'Other.Tests.ps1'; Failure = 'invalidTestId' }
  ) {
    $null = New-FixturePackage
    $pin = Update-FixtureManifest {
      param($manifest)
      $original = $manifest.Files[0]
      $manifest.Files += @{ Path = $Path; Length = $original.Length; Sha256 = $original.Sha256; TestIds = $original.TestIds }
    }
    { Read-MaesterCustomPackage $destination $pin } | Should -Throw "*custom.$Failure*"
  }

  It 'rejects ZIP members with unexpected names, link attributes or claimed expansion' -ForEach @(
    @{ Entry = '../Arithmetic.Tests.ps1'; Attributes = 0; ExtraBytes = 0; Failure = 'unsafeArchiveEntry' },
    @{ Entry = 'Arithmetic.Tests.ps1'; Attributes = -1577058304; ExtraBytes = 0; Failure = 'unsafeArchiveEntry' },
    @{ Entry = 'Arithmetic.Tests.ps1'; Attributes = 0; ExtraBytes = 2MB; Failure = 'inventoryMismatch' }
  ) {
    $null = New-FixturePackage
    $zipPath = "$destination/package.zip"
    Remove-Item -LiteralPath $zipPath
    $zip = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
      $item = $zip.CreateEntry($Entry)
      $item.ExternalAttributes = $Attributes
      $inputBytes = [IO.File]::ReadAllBytes("$source/Arithmetic.Tests.ps1")
      $stream = $item.Open()
      try {
        $stream.Write($inputBytes)
        $stream.Write([byte[]]::new($ExtraBytes))
      } finally { $stream.Dispose() }
    } finally { $zip.Dispose() }
    $pin = Update-FixtureManifest {
      param($manifest)
      $manifest.ArchiveLength = (Get-Item -LiteralPath $zipPath).Length
      $manifest.ArchiveSha256 = (Get-FileHash -LiteralPath $zipPath).Hash.ToLowerInvariant()
    }
    { Read-MaesterCustomPackage $destination $pin } | Should -Throw "*custom.$Failure*"
  }

  It 'rejects incompatible runtime metadata and a foreign host before discovery' -ForEach @(
    @{ Key = 'Maester'; Value = '2.3.0' },
    @{ Key = 'Pester'; Value = '5.7.1' },
    @{ Key = 'PowerShellMinimum'; Value = '7.4' },
    @{ Key = 'Host'; Value = 'container-app-job' }
  ) {
    $null = New-FixturePackage
    $pin = Update-FixtureManifest { param($manifest) $manifest[$Key] = $Value }
    { Read-MaesterCustomPackage $destination $pin } | Should -Throw '*custom.invalidManifest*'
  }

  It 'rejects a linked input and leaves the destination absent' -ForEach @(
    @{ LinkType = 'SymbolicLink' }, @{ LinkType = 'HardLink' }
  ) {
    $null = New-Item -ItemType $LinkType -Path "$source/linked.ps1" -Target "$source/Arithmetic.Tests.ps1"
    { New-FixturePackage } | Should -Throw '*custom.invalidLocalPath*'
    Test-Path $destination | Should -BeFalse
  }

  It 'records unresolved permission metadata and refuses staging' {
    $built = New-FixturePackage -Gaps 'Graph Example.Read'
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $package.Manifest.PermissionGaps[0] | Should -BeExactly 'Graph Example.Read'
    { Add-MaesterCustomTests $package $composite } | Should -Throw '*custom.unresolvedPermissions*'
    Test-Path "$composite/Custom" | Should -BeFalse
  }

  It 'rejects built-in collisions and checks for changed bytes before invocation' {
    $built = New-FixturePackage
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $builtIn = "$composite/BuiltIn.Tests.ps1"
    'CUSTOM.DEMO.1: collision' | Set-Content $builtIn
    { Add-MaesterCustomTests $package $composite } | Should -Throw '*custom.builtInTestIdCollision*'
    'built-in fixture' | Set-Content $builtIn
    $null = New-Item -ItemType Directory "$composite/custom"
    { Add-MaesterCustomTests $package $composite } | Should -Throw '*custom.builtInPathCollision*'
    Remove-Item "$composite/custom"
    $inventory = Add-MaesterCustomTests $package $composite
    { Assert-MaesterCustomComposite $composite $inventory } | Should -Not -Throw
    'changed' | Set-Content $builtIn
    { Assert-MaesterCustomComposite $composite $inventory } | Should -Throw '*custom.compositeChanged*'
  }

  It 'adds package files beside locked Custom members and accounts only for the package' {
    $locked = (New-Item -ItemType Directory "$composite/Custom/nested" -Force).FullName
    $null = New-Item -ItemType Directory "$source/nested"
    'reviewed helper' | Set-Content "$source/nested/notes.md"
    'upstream readme' | Set-Content "$composite/Custom/README.md"
    "# Locked placeholder case" | Set-Content "$locked/Placeholder.Tests.ps1"
    $hash = (Get-FileHash "$composite/Custom/README.md").Hash
    $built = New-FixturePackage
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $inventory = Add-MaesterCustomTests $package $composite
    $inventory['Custom/README.md'] | Should -BeExactly $hash
    Test-Path "$locked/notes.md" | Should -BeTrue
    $packageCase = @{ ScriptBlockFile = "$composite/Custom/Arithmetic.Tests.ps1"; Id = 'CUSTOM.DEMO.1'; Result = 'Passed' }
    $lockedCase = @{ ScriptBlockFile = "$locked/Placeholder.Tests.ps1"; Id = 'LOCKED.1'; Result = 'Passed' }
    $output = [pscustomobject]@{ Tests = @($lockedCase, $packageCase) }
    (Get-MaesterCustomEvidence $package @($output) $composite).ExecutedIds | Should -BeExactly 'CUSTOM.DEMO.1'
    $lockedCase.Id = 'custom.demo.1'
    { Get-MaesterCustomEvidence $package @($output) $composite } | Should -Throw '*custom.resultInventoryMismatch*'
    $lockedCase.Id = 'CUSTOM.DEMO.EXTRA'
    $lockedCase.ScriptBlockFile = $packageCase.ScriptBlockFile
    { Get-MaesterCustomEvidence $package @($output) $composite } | Should -Throw '*custom.resultInventoryMismatch*'
  }

  It 'refuses a locked file or directory overlap before writing package files' -ForEach @(
    @{ LockedPath = 'README.md'; IsDirectory = $false; PackagePath = 'readme.md' },
    @{ LockedPath = 'nested.md'; IsDirectory = $false; PackagePath = 'nested.md/helper.ps1' },
    @{ LockedPath = 'NESTED'; IsDirectory = $true; PackagePath = 'nested/helper.ps1' },
    @{ LockedPath = 'helper.ps1'; IsDirectory = $true; PackagePath = 'helper.ps1' }
  ) {
    $null = New-Item -ItemType Directory "$composite/Custom"
    if ($IsDirectory) { $null = New-Item -ItemType Directory "$composite/Custom/$LockedPath" }
    else { '# locked' | Set-Content "$composite/Custom/$LockedPath" }
    $null = New-Item -ItemType Directory (Split-Path "$source/$PackagePath" -Parent) -Force
    '# package' | Set-Content "$source/$PackagePath"
    $built = New-FixturePackage
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    { Add-MaesterCustomTests $package $composite } | Should -Throw '*custom.builtInPathCollision*'
    Test-Path "$composite/Custom/Arithmetic.Tests.ps1" | Should -BeFalse
  }

  It 'requires the exact Graph and Azure tenant and subscription' {
    $built = New-FixturePackage
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $foreign = '33333333-3333-4333-8333-333333333333'
    { Assert-MaesterCustomTarget $package $tenant $tenant $subscription } | Should -Not -Throw
    { Assert-MaesterCustomTarget $package $foreign $tenant $subscription } | Should -Throw '*custom.targetMismatch*'
    { Assert-MaesterCustomTarget $package $tenant $foreign $subscription } | Should -Throw '*custom.targetMismatch*'
    { Assert-MaesterCustomTarget $package $tenant $tenant $foreign } | Should -Throw '*custom.targetMismatch*'
  }

}

Describe 'Approved custom assessment artifacts' {
  BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    $customModule = Import-Module (Join-Path $root 'scripts/Maester.CustomTests.psm1') -Force -PassThru
  }

  It 'requires current, exact artifacts and reconciles structured counts' {
    & $customModule {
      param($OutputFolder)
      $report = Join-Path $OutputFolder 'assessment.html'
      $junit = Join-Path $OutputFolder 'pester.xml'
      $foreign = Join-Path $OutputFolder 'foreign.html'
      $result = [pscustomobject]@{
        CurrentVersion = [version]'2.2.0'; EndOfJson = 'EndOfJson'; Result = 'Passed'; ErrorCount = 0
        PassedCount = 1; FailedCount = 0; InvestigateCount = 0; SkippedCount = 0; NotRunCount = 0; TotalCount = 1
        Tests = @([pscustomobject]@{ Result = 'Passed'; ErrorRecord = @() })
        OutputFiles = [pscustomobject]@{ OutputHtmlFile = $report }
      }

      { Assert-AzureDevOpsCustomAssessment @($result) 0 $junit $report } | Should -Throw '*custom.assessmentInvalid*'
      '<testsuites tests="1" failures="0" errors="0" />' | Set-Content -LiteralPath $junit
      '<html>Foreign output</html>' | Set-Content -LiteralPath $foreign
      $result.OutputFiles.OutputHtmlFile = $foreign
      { Assert-AzureDevOpsCustomAssessment @($result) 0 $junit $report } | Should -Throw '*custom.reportInvalid*'
      $result.OutputFiles.OutputHtmlFile = $report
      { Assert-AzureDevOpsCustomAssessment @($result) 0 $junit $report } | Should -Throw '*custom.reportInvalid*'
      '<html>Exact output</html>' | Set-Content -LiteralPath $report

      $accepted = Assert-AzureDevOpsCustomAssessment @($result) 0 $junit $report
      $accepted.Path | Should -BeExactly $report
      $accepted.FailedCount | Should -Be 0
      $result.PassedCount = 0
      { Assert-AzureDevOpsCustomAssessment @($result) 0 $junit $report } | Should -Throw '*custom.assessmentInvalid*'
    } $TestDrive
  }

  It 'rejects an authorization-sensitive failed row without completion evidence in the custom lane' {
    & $customModule {
      $assertion = [Management.Automation.ErrorRecord]::new(
        [Exception]::new('synthetic assertion'), 'PesterAssertionFailed', [Management.Automation.ErrorCategory]::InvalidResult, $null)
      $assessment = [pscustomobject]@{
        CurrentVersion = [version]'2.2.0'; EndOfJson = 'EndOfJson'; Result = 'Failed'; ErrorCount = 0
        PassedCount = 0; FailedCount = 1; InvestigateCount = 0; SkippedCount = 0; NotRunCount = 0; TotalCount = 1
        Tests = @([pscustomobject]@{ Id = 'MT.1070'; Result = 'Failed'; ErrorRecord = @($assertion); ResultDetail = @{} })
      }
      { Assert-AzureDevOpsCustomAssessment @($assessment) 1 'unused.xml' 'unused.html' } |
        Should -Throw '*lacked completed policy evidence*'
    }
  }
}
