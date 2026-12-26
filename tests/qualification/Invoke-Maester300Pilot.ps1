#Requires -Version 7.6
[CmdletBinding(DefaultParameterSetName = 'Pilot')]
param(
    [Parameter(Mandatory)]
    [string]$PackageDirectory,

    [Parameter(Mandatory, ParameterSetName = 'Pilot')]
    [string]$OutputDirectory,

    [Parameter(Mandatory, ParameterSetName = 'Rollback')]
    [switch]$VerifyRollback
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-TypedResult {
    param([object[]]$Output)
    $matches = @($Output | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Tests'] })
    if ($matches.Count -ne 1) { throw 'Expected exactly one Maester result object.' }
    $result = $matches[0]
    if ($result.EndOfJson -cne 'EndOfJson' -or [string]$result.CurrentVersion -cne '3.0.0') {
        throw 'Unexpected Maester result version or completion marker.'
    }
    $counts = [ordered]@{}
    foreach ($state in 'Passed','Failed','Error','Investigate','Skipped','NotRun') {
        $counts[$state] = @($result.Tests | Where-Object Result -CEQ $state).Count
        $reportedCount = $result.($state + 'Count')
        if ($reportedCount -isnot [int] -or $reportedCount -ne $counts[$state]) {
            throw "Typed result count mismatch for $state."
        }
    }
    $sum = ($counts.Values | Measure-Object -Sum).Sum
    if ($sum -le 0 -or $sum -ne $result.TotalCount -or $sum -ne @($result.Tests).Count) {
        throw 'Missing or unclassified Maester outcomes.'
    }
    return $result
}

function Assert-TestOutcome {
    param($Result, [string]$Id, [string]$Outcome)
    $row = @($Result.Tests | Where-Object Id -CEQ $Id)
    if ($row.Count -ne 1 -or $row[0].Result -cne $Outcome) {
        throw "Expected exactly one $Outcome row for $Id."
    }
    return $row[0]
}

if (Get-Module Maester, Pester, Microsoft.Graph.Authentication) {
    throw 'Use a fresh pwsh -NoProfile process for each qualification mode.'
}

$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$lock = Get-Content -LiteralPath (Join-Path $repo 'runtime-packages.lock.json') -Raw | ConvertFrom-Json
$maesterPin = if ($VerifyRollback) {
    @{ name = 'Maester'; version = '2.2.0'; sha256 = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C' }
} else {
    $lock.packages | Where-Object name -CEQ 'Maester'
}
if (-not $VerifyRollback -and $maesterPin.version -cne '3.0.0') { throw 'Expected the deployable Maester 3.0.0 pin.' }
$dependencies = @($lock.packages | Where-Object name -In 'Microsoft.Graph.Authentication','Pester')
$packages = $dependencies + @($maesterPin)
$temp = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) "maester-ado-pilot-$([guid]::NewGuid())")
$oldDrift = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT')
try {
    $lockPath = Join-Path $temp.FullName 'packages.json'
    @{ schemaVersion = 1; packages = $packages } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $lockPath
    & (Join-Path $repo 'scripts/Install-LockedModules.ps1') -LockPath $lockPath -DestinationRoot $temp.FullName -PackageDirectory $PackageDirectory
    foreach ($pin in $packages) {
        $manifest = Join-Path $temp.FullName "$($pin.name)/$($pin.version)/$($pin.name).psd1"
        Import-Module -Name $manifest | Out-Null
        $loaded = Get-Module -Name $pin.name
        if ([string]$loaded.Version -cne $pin.version -or $loaded.Path -notlike "$($temp.FullName)*") {
            throw "Expected isolated $($pin.name) $($pin.version)."
        }
    }
    if (Get-MgContext) { throw 'Offline qualification requires an empty Graph context.' }
    $module = Get-Module Maester
    if ($VerifyRollback) {
        $legacyTests = @(Get-ChildItem -LiteralPath (Join-Path $module.ModuleBase 'maester-tests') -Recurse -File -Filter '*.Tests.ps1')
        if (-not $legacyTests.Count) { throw 'Rollback package has no embedded Pester tests.' }
        [ordered]@{ Mode = 'RollbackImport'; Version = [string]$module.Version; SHA256 = $maesterPin.sha256; EmbeddedTestFiles = $legacyTests.Count } | ConvertTo-Json
        return
    }

    # These tripwires detect unexpected command-based transport. Run in an
    # environment with network access disabled as an independent boundary.
    $transport = [Collections.Generic.List[string]]::new()
    $commands = 'Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph',
        'Connect-MtMaester','Connect-AzAccount','Connect-ExchangeOnline','Connect-IPPSSession',
        'Connect-MicrosoftTeams','Install-Module','Send-MtMail','Send-MtTeamsMessage'
    & $module {
        param($Commands, $Transport)
        foreach ($command in $Commands) {
            $guard = {
                $Transport.Add($MyInvocation.MyCommand.Name)
                throw 'Offline transport forbidden.'
            }.GetNewClosure()
            Set-Item -Path "Function:script:$command" -Value $guard
        }
    } $commands $transport

    $env:MAESTER_FOLDER_DRIFT = $null
    $output = (New-Item -ItemType Directory -Path $OutputDirectory).FullName
    $fixturePath = Join-Path $temp.FullName 'fixtures'
    $custom = New-Item -ItemType Directory -Path (Join-Path $fixturePath 'Custom')
    Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'fixtures') -File -Filter 'Test.*' |
        Copy-Item -Destination $fixturePath
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/Compatibility.ps1') -Destination (Join-Path $custom.FullName 'Compatibility.Tests.ps1')
    $common = @{
        NonInteractive = $true; SkipGraphConnect = $true; DisableTelemetry = $true
        SkipVersionCheck = $true; PassThru = $true; SkipPack = $true
        NoLogo = $true; OutputMode = 'Plain'; Config = @{}
    }

    # Discover the bundled assessment without executing tenant checks.
    $emptyPath = (New-Item -ItemType Directory -Path (Join-Path $temp.FullName 'catalog')).FullName
    $catalogOutput = (New-Item -ItemType Directory -Path (Join-Path $temp.FullName 'catalog-output')).FullName
    $catalog = Get-TypedResult @(Invoke-Maester @common -DryRun -Path $emptyPath -OutputFolder $catalogOutput)
    if ($catalog.Selection.DryRun -isnot [bool] -or -not $catalog.Selection.DryRun) {
        throw 'Expected catalog Selection.DryRun to be Boolean true.'
    }
    if (($catalog.PassedCount + $catalog.FailedCount + $catalog.ErrorCount + $catalog.InvestigateCount) -ne 0) {
        throw 'Catalog dry run reported executed checks.'
    }
    if ($catalog.TotalCount -ne 914) { throw 'Unexpected bundled catalog inventory.' }
    foreach ($tag in 'Preview','LongRunning','AD') {
        if ($tag -cnotin $catalog.Selection.ExcludeTag) { throw "Missing default exclusion for $tag." }
    }
    foreach ($id in 'MT.1068','MT.1069') {
        $row = Assert-TestOutcome $catalog $id 'Skipped'
        if ($row.ReasonCode -cne 'ServiceNotConnected') { throw "Unexpected dry-run reason for $id." }
    }

    $checks = foreach ($mode in 'policy','runtime-error','permission-error') {
        $folder = (New-Item -ItemType Directory -Path (Join-Path $output $mode)).FullName
        $junit = Join-Path $folder 'test-results.xml'
        $html = Join-Path $folder 'latest.html'
        $pester = New-PesterConfiguration
        $pester.TestResult.Enabled = $true
        $pester.TestResult.OutputFormat = 'JUnitXml'
        $pester.TestResult.OutputPath = $junit
        $exclude = switch ($mode) {
            'policy' { 'ADO.9003'; 'ADO.9004' }
            'runtime-error' { 'ADO.9004' }
            'permission-error' { 'ADO.9003' }
        }
        $result = Get-TypedResult @(Invoke-Maester @common -SkipBuiltIn -Path $fixturePath `
            -ExcludeTestId $exclude -PesterConfiguration $pester -OutputHtmlFile $html)
        if ($result.TotalCount -ne 6) { throw "Unexpected number of fixture outcomes for $mode." }
        foreach ($id in $exclude) {
            $row = Assert-TestOutcome $result $id 'NotRun'
            if ($row.ReasonCode -cne 'ExcludedById') { throw "Unexpected exclusion reason for $id." }
        }
        $null = Assert-TestOutcome $result 'ADO.9001' 'Passed'
        $null = Assert-TestOutcome $result 'ADO.9002' 'Failed'
        $null = Assert-TestOutcome $result 'ADO.9005' 'Passed'
        $null = Assert-TestOutcome $result 'ADO.9006' 'Skipped'

        [xml]$xml = Get-Content -LiteralPath $junit -Raw
        $xmlRoot = $xml.DocumentElement
        if ($xmlRoot.get_Name() -cne 'testsuites' -or [int]$xmlRoot.tests -ne ($result.TotalCount - $result.NotRunCount) -or
            [int]$xmlRoot.failures -ne 1 -or (Get-Item -LiteralPath $html).Length -eq 0) {
            throw "Unexpected JUnit or HTML for $mode."
        }
        $failedCases = $xmlRoot.SelectNodes('testsuite/testcase[failure]')
        if ($failedCases.Count -ne 1 -or $failedCases[0].GetAttribute('name') -cnotlike 'Custom.ADO.9002:*') {
            throw "Expected ADO.9002 to be the sole JUnit failure for $mode."
        }
        # JUnit projects both native exceptions as skipped. Classify from the
        # typed rows and retain JUnit only as a publisher compatibility check.
        $outcome = if ($result.ErrorCount -gt 0) { 'RuntimeError' } else { 'PolicyFindings' }
        if ($mode -eq 'policy') {
            if ($outcome -ne 'PolicyFindings' -or $result.FailedCount -ne 1 -or [int]$xmlRoot.skipped -ne 1) {
                throw 'Expected a healthy policy run with a visible finding and one skip.'
            }
        } else {
            $id = if ($mode -eq 'runtime-error') { 'ADO.9003' } else { 'ADO.9004' }
            $row = Assert-TestOutcome $result $id 'Error'
            $xmlCase = @($xmlRoot.SelectNodes('testsuite/testcase') | Where-Object {
                $_.GetAttribute('name') -like "Custom.${id}:*"
            })
            if ($row.ReasonCode -cne 'TestError' -or $xmlCase.Count -ne 1 -or
                $null -eq $xmlCase[0].SelectSingleNode('skipped')) {
                throw "Expected $id to be a typed test error and a JUnit skip."
            }
            if ($outcome -ne 'RuntimeError' -or $result.ErrorCount -ne 1 -or [int]$xmlRoot.skipped -ne 2) {
                throw "Expected one typed error projected as a JUnit skip for $mode."
            }
        }
        [ordered]@{
            Mode = $mode; Outcome = $outcome; Rows = @($result.Tests | Select-Object Id, Result, ReasonCode)
            JUnitFailures = [int]$xmlRoot.failures; JUnitSkipped = [int]$xmlRoot.skipped
            HtmlSHA256 = (Get-FileHash -LiteralPath $html).Hash
            JUnitSHA256 = (Get-FileHash -LiteralPath $junit).Hash
        }
    }
    # A failed discovery container can disappear from both the typed result and
    # Maester's converted JUnit while a genuine policy assertion still runs.
    $mixedFixtures = (New-Item -ItemType Directory -Path (Join-Path $temp.FullName 'mixed-fixtures')).FullName
    $mixedCustom = (New-Item -ItemType Directory -Path (Join-Path $mixedFixtures 'Custom')).FullName
    @'
Describe 'Mixed discovery qualification' {
    It 'ADO.9010: Genuine policy finding' { $false | Should -BeTrue }
}
'@ | Set-Content -LiteralPath (Join-Path $mixedCustom 'Finding.Tests.ps1')
    @'
throw [IO.IOException]::new('Synthetic fixture discovery failure.')
Describe 'Undiscovered fixture' {
    It 'ADO.9011: Missing discovery row' { $true | Should -BeTrue }
}
'@ | Set-Content -LiteralPath (Join-Path $mixedCustom 'Incomplete.Tests.ps1')

    $mixedOutput = (New-Item -ItemType Directory -Path (Join-Path $output 'mixed-discovery')).FullName
    $enginePath = Join-Path $mixedOutput 'pester-engine.xml'
    $pester = New-PesterConfiguration
    $pester.TestResult.Enabled = $true
    $pester.TestResult.OutputFormat = 'NUnit3'
    $pester.TestResult.OutputPath = $enginePath
    $mixed = Get-TypedResult @(Invoke-Maester @common -SkipBuiltIn -Path $mixedFixtures `
        -PesterConfiguration $pester -OutputFolder $mixedOutput -OutputFolderFileName 'assessment')
    $null = Assert-TestOutcome $mixed 'ADO.9010' 'Failed'
    if ($mixed.TotalCount -ne 1 -or $mixed.ErrorCount -ne 0 -or
        (Get-Item -LiteralPath (Join-Path $mixedOutput 'assessment.html')).Length -eq 0) {
        throw 'Mixed discovery fixture no longer demonstrates an incomplete run with a healthy-looking report.'
    }

    $mixedJunitPath = Join-Path $mixedOutput 'assessment-junit.xml'
    & $module {
        param($Result, $Path)
        Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml
    } $mixed $mixedJunitPath
    [xml]$mixedJunit = Get-Content -LiteralPath $mixedJunitPath -Raw
    $mixedCases = $mixedJunit.DocumentElement.SelectNodes('testsuite/testcase')
    if ($mixedCases.Count -ne 1 -or $mixedCases[0].GetAttribute('name') -cnotlike '*ADO.9010:*' -or
        -not $mixedCases[0].SelectSingleNode('failure') -or $mixedJunit.DocumentElement.SelectSingleNode('.//error')) {
        throw 'Expected converted JUnit to contain the policy finding and omit the discovery error.'
    }
    [xml]$engine = Get-Content -LiteralPath $enginePath -Raw
    $discovery = $engine.DocumentElement.SelectNodes("test-suite[@type='Assembly' and @name='Incomplete.Tests.ps1']")
    if ($engine.DocumentElement.get_Name() -cne 'test-run' -or $discovery.Count -ne 1 -or
        $discovery[0].GetAttribute('runstate') -cne 'NotRunnable' -or
        $discovery[0].GetAttribute('result') -cne 'Failed' -or
        -not $discovery[0].SelectSingleNode('failure') -or $discovery[0].SelectSingleNode('.//test-case')) {
        throw 'Expected raw NUnit3 to identify the failed Pester discovery suite.'
    }

    Import-Module (Join-Path $repo 'scripts/Maester.AssessmentAuthorization.psm1') -Force
    $catalogPath = Join-Path $module.ModuleBase 'Maester.TestCatalog.json'
    $hostedExclusions = @(Get-MaesterHostedExclusions -CatalogPath $catalogPath -IncludeAzure $true -IncludeExchange $true -IncludeTeams $true)
    $hostedOutput = (New-Item -ItemType Directory -Path (Join-Path $output 'hosted-selection')).FullName
    $hostedPlan = Get-TypedResult @(Invoke-Maester @common -DryRun -Path $emptyPath -OutputFolder $hostedOutput `
        -ExcludeTestId $hostedExclusions)
    $excludedRows = @($hostedPlan.Tests | Where-Object ReasonCode -CEQ 'ExcludedById')
    if ($hostedPlan.TotalCount -lt 800 -or $excludedRows.Count -ne $hostedExclusions.Count -or
        @($excludedRows | Where-Object Id -CNotIn $hostedExclusions).Count -or
        'CIS.M365.5.3.2' -cnotin $excludedRows.Id -or 'MT.1238' -cnotin $excludedRows.Id) {
        throw 'The hosted plan lost built-in coverage or excluded checks outside the reviewed list.'
    }
    foreach ($service in 'Graph', 'ExchangeOnline', 'SecurityCompliance', 'Teams', 'Azure') {
        if (-not @($hostedPlan.Tests | Where-Object { $service -cin $_.Service -and $_.ReasonCode -cne 'ExcludedById' }).Count) {
            throw "The enabled $service catalog lost coverage."
        }
    }

    $rejectedDiscovery = $false
    try {
        Assert-MaesterPesterSuiteHealth -Result $engine.DocumentElement
    } catch {
        if ($_.Exception.Message -cne 'Pester reported a discovery or suite execution error.') { throw }
        $rejectedDiscovery = $true
    }
    if (-not $rejectedDiscovery) { throw 'The report gate accepted an assessment with a failed discovery suite.' }

    if ($transport.Count) { throw "Offline transport attempted: $($transport -join ', ')" }
    [ordered]@{
        Mode = 'OfflinePilot'; Version = [string]$module.Version; SHA256 = $maesterPin.sha256
        CatalogDryRun = [ordered]@{
            Total = $catalog.TotalCount; Skipped = $catalog.SkippedCount; NotRun = $catalog.NotRunCount
            ExcludedTags = $catalog.Selection.ExcludeTag
        }
        TransportAttempts = $transport.Count; Checks = @($checks)
        HostedBuiltInSelection = [ordered]@{ CatalogRows = $hostedPlan.TotalCount; Excluded = @($excludedRows.Id) }
        MixedDiscovery = [ordered]@{
            StructuredFailures = $mixed.FailedCount; StructuredErrors = $mixed.ErrorCount
            RawNUnit3SuiteFailure = $true; ReportGateRejectedRun = $rejectedDiscovery
            RawNUnit3SHA256 = (Get-FileHash -LiteralPath $enginePath).Hash
        }
    } | ConvertTo-Json -Depth 8
} finally {
    $env:MAESTER_FOLDER_DRIFT = $oldDrift
    Remove-Module Maester, Pester, Microsoft.Graph.Authentication -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $temp.FullName -Recurse -Force
}
