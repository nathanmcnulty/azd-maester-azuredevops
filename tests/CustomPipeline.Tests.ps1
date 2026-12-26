Describe 'Approved Azure DevOps package selection' -Skip:(-not $IsLinux) {
  BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    $runner = Join-Path $root 'scripts/Invoke-MaesterAzureDevOpsRun.ps1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($runner, [ref]$null, [ref]$null)
    foreach ($name in 'Get-ApprovedAdoCustomPackage','Assert-ApprovedAdoArmSubscription','Publish-ApprovedAdoCustomReport','Compress-FileToGzip') {
      $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    $testRepo = Join-Path $TestDrive 'checkout'
    $null = New-Item -ItemType Directory -Path (Join-Path $testRepo 'scripts') -Force
    Copy-Item -LiteralPath (Join-Path $root 'scripts/Maester.CustomTests.psm1') -Destination (Join-Path $testRepo 'scripts')
    Copy-Item -LiteralPath (Join-Path $root 'scripts/Maester.AssessmentAuthorization.psm1') -Destination (Join-Path $testRepo 'scripts')
    Import-Module (Join-Path $testRepo 'scripts/Maester.CustomTests.psm1') -Force
    $fixtureSource = Join-Path $TestDrive 'reviewed-source'
    $null = New-Item -ItemType Directory -Path $fixtureSource
    "Describe 'Offline' { It 'CUSTOM.FIXTURE.1: Sample' { 1 | Should -Be 1 } }" | Set-Content (Join-Path $fixtureSource 'Suite.Tests.ps1')
    $tenant = '11111111-1111-4111-8111-111111111111'
    $subscription = '22222222-2222-4222-8222-222222222222'
    $built = New-MaesterCustomPackage $fixtureSource (Join-Path $testRepo '_maester-custom') FIXTURE https://example.org/synthetic ('a' * 40) $tenant $subscription
    git -C $testRepo init --quiet
    git -C $testRepo add --all
    git -C $testRepo -c user.name=Fixture -c user.email=fixture@example.org commit --quiet -m Fixture
    $revision = git -C $testRepo rev-parse HEAD
    $variables = 'BUILD_REASON','BUILD_SOURCEVERSION','MAESTER_APPROVED_CHECKOUT','MAESTER_APPROVED_MANIFEST','MAESTER_APPROVED_ARCHIVE_ID'
    $savedEnvironment = @{}
    foreach ($variable in $variables) { $savedEnvironment[$variable] = [Environment]::GetEnvironmentVariable($variable, 'Process') }
    $report = Join-Path $TestDrive 'approved.html'
    '<html>fixture report</html>' | Set-Content -LiteralPath $report
    $assessment = @{
      ReportPath = $report
      Evidence = @{ ManifestSha256 = ('a' * 64); ArchiveSha256 = ('b' * 64); SourceRevision = ('c' * 40); Maester = '3.0.0'; ResultSchema = '2.1' }
    }
    function Get-AzAccessTokenPlainText { 'synthetic-token' }
  }

  BeforeEach {
    $env:BUILD_REASON = 'Manual'
    $env:BUILD_SOURCEVERSION = $revision
    $env:MAESTER_APPROVED_CHECKOUT = $revision
    $env:MAESTER_APPROVED_MANIFEST = $built.ManifestSha256
    $env:MAESTER_APPROVED_ARCHIVE_ID = "/subscriptions/$subscription/resourceGroups/fixture/providers/Microsoft.Storage/storageAccounts/fixturestorage"
  }

  AfterAll {
    foreach ($variable in $variables) {
      $value = $savedEnvironment[$variable]
      if ($null -eq $value) { $value = [Management.Automation.Language.NullString]::Value }
      [Environment]::SetEnvironmentVariable($variable, $value, 'Process')
    }
  }

  It 'ignores ambient inputs and the checked-in package without explicit selection' {
    Get-ApprovedAdoCustomPackage $testRepo $tenant $subscription fixturestorage | Should -BeNullOrEmpty
  }

  It 'verifies the reviewed package on the selected checkout and target' {
    $package = Get-ApprovedAdoCustomPackage $testRepo $tenant $subscription fixturestorage -Enabled
    $package.ManifestSha256 | Should -Be $built.ManifestSha256
    $package.Manifest.Host | Should -Be 'azure-devops'
  }

  It 'rejects a scheduled attempt and a wrong immutable checkout' {
    $env:BUILD_REASON = 'Schedule'
    { Get-ApprovedAdoCustomPackage $testRepo $tenant $subscription fixturestorage -Enabled } | Should -Throw '*manual run*'
    $env:BUILD_REASON = 'Manual'
    $env:MAESTER_APPROVED_CHECKOUT = 'f' * 40
    { Get-ApprovedAdoCustomPackage $testRepo $tenant $subscription fixturestorage -Enabled } | Should -Throw '*approved pipeline revision*'
  }

  It 'rejects a different expected target or approval digest' {
    { Get-ApprovedAdoCustomPackage $testRepo $tenant '33333333-3333-4333-8333-333333333333' fixturestorage -Enabled } |
      Should -Throw '*custom.targetMismatch*'
    $env:MAESTER_APPROVED_MANIFEST = 'f' * 64
    { Get-ApprovedAdoCustomPackage $testRepo $tenant $subscription fixturestorage -Enabled } | Should -Throw '*custom.manifestHashMismatch*'
  }

  It 'publishes only after a matching Enabled ARM response, to a create-only archive with approval hashes' {
    Mock Invoke-RestMethod {
      if ($Uri -like '*/providers/Microsoft.Storage/*') {
        return @{ id = $env:MAESTER_APPROVED_ARCHIVE_ID; properties = @{ allowBlobPublicAccess = $false } }
      }
      if ($Method -eq 'Get') {
        return @{ subscriptionId = $subscription; tenantId = $tenant; state = 'Enabled' }
      }
      $Uri | Should -Match '^https://fixturestorage\.blob\.core\.windows\.net/archive/maester-custom-[0-9a-f]{64}-[0-9a-f]{32}\.html\.gz$'
      $Headers['If-None-Match'] | Should -Be '*'
      $sentAt = [datetimeoffset]::ParseExact($Headers['x-ms-date'], 'R', [Globalization.CultureInfo]::InvariantCulture)
      [math]::Abs(([datetimeoffset]::UtcNow - $sentAt).TotalSeconds) | Should -BeLessThan 30
      $Headers['x-ms-meta-manifestsha256'] | Should -Be ('a' * 64)
      $Headers['x-ms-meta-archivesha256'] | Should -Be ('b' * 64)
      $Headers['x-ms-meta-sourcerevision'] | Should -Be ('c' * 40)
      $Headers['x-ms-meta-maesterversion'] | Should -BeExactly '3.0.0'
      $Headers['x-ms-meta-resultschema'] | Should -BeExactly '2.1'
      Test-Path -LiteralPath $InFile | Should -BeTrue
    }
    Publish-ApprovedAdoCustomReport $assessment $TestDrive $tenant $subscription fixturestorage
    Should -Invoke Invoke-RestMethod -Exactly 2 -ParameterFilter { $Method -eq 'Get' }
    Should -Invoke Invoke-RestMethod -Exactly 1 -ParameterFilter { $Method -eq 'Put' }
  }

  It 'rejects archive creation when the storage account allows public access' {
    Mock Invoke-RestMethod {
      if ($Uri -like '*/providers/Microsoft.Storage/*') {
        return @{ id = $env:MAESTER_APPROVED_ARCHIVE_ID; properties = @{ allowBlobPublicAccess = $true } }
      }
      return @{ subscriptionId = $subscription; tenantId = $tenant; state = 'Enabled' }
    }
    { Publish-ApprovedAdoCustomReport $assessment $TestDrive $tenant $subscription fixturestorage } |
      Should -Throw '*expected private storage account*'
    Should -Invoke Invoke-RestMethod -Exactly 0 -ParameterFilter { $Method -eq 'Put' }
  }

  It 'rejects archive creation when ARM supplies a disabled subscription' {
    Mock Invoke-RestMethod { @{ subscriptionId = $subscription; tenantId = $tenant; state = 'Disabled' } }
    { Publish-ApprovedAdoCustomReport $assessment $TestDrive $tenant $subscription fixturestorage } |
      Should -Throw '*exact enabled subscription*'
    Should -Invoke Invoke-RestMethod -Exactly 0 -ParameterFilter { $Method -eq 'Put' }
  }
}
