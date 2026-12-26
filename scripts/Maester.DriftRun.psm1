#Requires -Version 7.6
Set-StrictMode -Version Latest

function New-DriftSafeError {
    param([Parameter(Mandatory)][string]$Code)
    [InvalidOperationException]::new($Code)
}

function Get-DriftFullPath {
    param([Parameter(Mandatory)][string]$Path)
    [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Path))
}

function Test-DriftOwnedChildPath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Parent,
        [Parameter(Mandatory)][string]$LeafPattern
    )
    $fullPath = Get-DriftFullPath $Path
    $fullParent = Get-DriftFullPath $Parent
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if (-not [string]::Equals([IO.Path]::GetDirectoryName($fullPath), $fullParent, $comparison)) { return $false }
    [IO.Path]::GetFileName($fullPath) -cmatch $LeafPattern
}

function Remove-DriftOwnedDirectory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Parent,
        [Parameter(Mandatory)][string]$LeafPattern
    )
    $fullPath = Get-DriftFullPath $Path
    if (-not (Test-DriftOwnedChildPath -Path $fullPath -Parent $Parent -LeafPattern $LeafPattern)) {
        throw (New-DriftSafeError 'drift.unsafeCleanupPath')
    }
    if ([IO.Directory]::Exists($fullPath)) {
        Remove-Item -LiteralPath $fullPath -Recurse -Force -ErrorAction Stop
    }
    if ([IO.Directory]::Exists($fullPath) -or [IO.File]::Exists($fullPath)) {
        throw (New-DriftSafeError 'drift.cleanupIncomplete')
    }
}

function Set-DriftPrivateDirectory {
    param([Parameter(Mandatory)][string]$Path)
    if ($IsWindows) {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetOwner($sid)
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    }
    else {
        [IO.File]::SetUnixFileMode($Path, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
        if ([IO.File]::GetUnixFileMode($Path) -ne ([IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)) {
            throw (New-DriftSafeError 'drift.privateOutputNotProtected')
        }
    }
}

function New-MaesterDriftRunRoot {
    [CmdletBinding()]
    param()
    # Native exclusive creation retries collisions and returns only a fresh child.
    $directory = [IO.Directory]::CreateTempSubdirectory('maester-approved-drift-')
    try {
        $root = Get-DriftFullPath $directory.FullName
        $parent = Get-DriftFullPath $directory.Parent.FullName
        $leaf = $directory.Name
        $leafPattern = '^' + [regex]::Escape($leaf) + '\z'
        if (-not $leaf.StartsWith('maester-approved-drift-', [StringComparison]::Ordinal) -or -not (Test-DriftOwnedChildPath -Path $root -Parent $parent -LeafPattern $leafPattern)) { throw (New-DriftSafeError 'drift.runAllocationInvalid') }
        Set-DriftPrivateDirectory -Path $root
        $staging = Join-Path $root 'staging'
        $output = Join-Path $root 'output'
        [IO.Directory]::CreateDirectory($staging) | Out-Null
        [IO.Directory]::CreateDirectory($output) | Out-Null
        Set-DriftPrivateDirectory -Path $staging
        Set-DriftPrivateDirectory -Path $output
        [pscustomobject]@{ Root=$root; StagingParent=$staging; OutputParent=$output; Parent=$parent; Leaf=$leaf }
    }
    catch {
        $setupException = $_.Exception
        # Bind recovery directly to the exclusive allocator receipt, including
        # failures before path normalization or privacy setup completed.
        $root = $directory.FullName
        $parent = $directory.Parent.FullName
        $leafPattern = '^' + [regex]::Escape($directory.Name) + '\z'
        try { Remove-DriftOwnedDirectory -Path $root -Parent $parent -LeafPattern $leafPattern }
        catch {
            $cleanup = New-DriftSafeError 'drift.runCleanupFailed'
            $cleanup.Data['RunRoot'] = [IO.Path]::GetFullPath($root)
            $cleanup.Data['SetupException'] = $setupException
            $cleanup.Data['CleanupException'] = $_.Exception
            throw $cleanup
        }
        $failure = New-DriftSafeError 'drift.privateOutputSetupFailed'
        $failure.Data['RunRoot'] = [IO.Path]::GetFullPath($root)
        $failure.Data['SetupException'] = $setupException
        throw $failure
    }
}

function Assert-MaesterDriftTenantContext {
    param([Parameter(Mandatory)][string]$ExpectedTenantId)
    $expected = [guid]::Empty
    if (-not [guid]::TryParse($ExpectedTenantId, [ref]$expected) -or $expected -eq [guid]::Empty) {
        throw (New-DriftSafeError 'drift.tenantConfigurationInvalid')
    }
    $mgTenant = $null
    $azTenant = $null
    try { $mgTenant = [guid]::Parse([string](Get-MgContext).TenantId) } catch { $mgTenant = $null }
    try { $azTenant = [guid]::Parse([string](Get-AzContext).Tenant.Id) } catch { $azTenant = $null }
    if ($null -eq $mgTenant -or $null -eq $azTenant -or $mgTenant -ne $expected -or $azTenant -ne $expected) {
        throw (New-DriftSafeError 'drift.tenantMismatch')
    }
}

function Assert-MaesterDriftResults {
    param(
        [Parameter(Mandatory)]$MaesterResult,
        [Parameter(Mandatory)]$Receipt
    )
    $tests = @($MaesterResult.Tests)
    if ([string]$MaesterResult.CurrentVersion -cne '3.0.0' -or $MaesterResult.CatalogVersion -cne '3.0.0' -or
        $MaesterResult.SchemaVersion -cne '2.1' -or $MaesterResult.EndOfJson -cne 'EndOfJson' -or
        $MaesterResult.Selection.DryRun -ne $false -or @($MaesterResult.Selection.UnknownIds).Count -or
        $MaesterResult.ErrorCount -ne 0 -or $MaesterResult.TotalCount -ne $tests.Count) {
        throw (New-DriftSafeError 'drift.assessmentOutputInvalid')
    }
    $expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($caseId in $Receipt.CaseIds) {
        foreach ($suffix in 1..4) { [void]$expected.Add("MT.1060.$caseId.$suffix") }
    }
    if ($Receipt.CaseCount -lt 1 -or $expected.Count -ne 4 * $Receipt.CaseCount) {
        throw (New-DriftSafeError 'drift.resultAccounting')
    }
    $passed = 0
    $failed = 0
    $notRun = 0
    foreach ($test in $tests) {
        if ($test.Format -ceq 'Pester') { throw (New-DriftSafeError 'drift.resultAccounting') }
        if ($test.Result -ceq 'NotRun') {
            if ($test.ParentId -ceq 'MT.1060' -or $test.Id -clike 'MT.1060.*') {
                throw (New-DriftSafeError 'drift.resultAccounting')
            }
            $notRun++
            continue
        }
        if ($test.Format -cne 'Native' -or $test.Source -cne 'Maester' -or
            $test.ParentId -cne 'MT.1060' -or $test.InstanceId -cne $test.Id -or
            $test.ScriptBlockFile -cne 'tests/maester/drift/Test.MT.1060.ps1' -or
            -not $expected.Remove($test.Id) -or @($test.ErrorRecord | Where-Object { $null -ne $_ }).Count) {
            throw (New-DriftSafeError 'drift.resultAccounting')
        }
        $detail = $test.ResultDetail
        if ($null -eq $detail -or $detail.TestResult -isnot [string] -or
            [string]::IsNullOrWhiteSpace($detail.TestResult) -or $detail.TestSkipped -or $detail.SkippedReason) {
            throw (New-DriftSafeError 'drift.resultAccounting')
        }
        if ($test.Result -ceq 'Passed') { $passed++ }
        elseif ($test.Result -ceq 'Failed' -and $test.Id -cmatch '\.[34]\z') {
            # The native comparator represents a caught exception as a failed
            # .4 comparison. Its reason column distinguishes it from policy drift.
            if ($detail.TestResult -cmatch '(?m)^\| `` \| ComparisonError \| `N/A` \| `N/A` \|') {
                throw (New-DriftSafeError 'drift.comparisonExecutionError')
            }
            $failed++
        }
        else { throw (New-DriftSafeError 'drift.resultAccounting') }
    }
    if ($expected.Count -or $passed -ne $MaesterResult.PassedCount -or $failed -ne $MaesterResult.FailedCount -or
        $notRun -ne $MaesterResult.NotRunCount -or $MaesterResult.SkippedCount -ne 0 -or $MaesterResult.InvestigateCount -ne 0) {
        throw (New-DriftSafeError 'drift.resultAccounting')
    }
}

function Invoke-MaesterApprovedDrift {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Receipt,
        [Parameter(Mandatory)][string]$RunRoot,
        [Parameter(Mandatory)][string]$OutputParent
    )
    $expectedStageParent = Join-Path (Get-DriftFullPath $RunRoot) 'staging'
    $stagePattern = '^maester-drift-[0-9a-f]{32}\z'
    if (-not (Test-DriftOwnedChildPath -Path $Receipt.StageRoot -Parent $expectedStageParent -LeafPattern $stagePattern)) {
        throw (New-DriftSafeError 'drift.stageScope')
    }
    $junitPath = Join-Path $OutputParent 'native-junit.xml'
    $rawPath = Join-Path $OutputParent 'pester-engine.nunit3.xml'
    $previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
    $invokeError = $null
    try {
        if (-not (Test-DriftOwnedChildPath -Path $OutputParent -Parent $RunRoot -LeafPattern '^output\z')) {
            throw (New-DriftSafeError 'drift.outputScope')
        }
        $outputDirectory = Get-Item -LiteralPath $OutputParent -Force -ErrorAction Stop
        if ($outputDirectory -isnot [IO.DirectoryInfo] -or $outputDirectory.LinkType -or
            (Get-ChildItem -LiteralPath $outputDirectory.FullName -Force | Select-Object -First 1)) {
            throw (New-DriftSafeError 'drift.outputNotFresh')
        }
        $stage = Get-Item -LiteralPath $Receipt.StageRoot -Force -ErrorAction Stop
        if ($stage -isnot [IO.DirectoryInfo] -or $stage.LinkType) { throw (New-DriftSafeError 'drift.stageScope') }
        if ([datetimeoffset]::UtcNow -gt $Receipt.ExpiresAt) { throw (New-DriftSafeError 'drift.inputFreshness') }
        $maester = (Get-Command Maester\Invoke-Maester -ErrorAction Stop).Module
        if ($maester.Version -ne [version]'3.0.0') { throw (New-DriftSafeError 'drift.runtimeMismatch') }
        $emptySuite = (New-Item -ItemType Directory -Path (Join-Path $OutputParent 'no-custom-tests')).FullName
        $parameters = @{
            Path = $emptySuite; Config = @{}; TestId = 'MT.1060'; DriftRoot = $stage.FullName
            OutputFolder = $outputDirectory.FullName; OutputFolderFileName = 'approved-drift'
            SkipPack = $true; NonInteractive = $true; SkipGraphConnect = $true
            DisableTelemetry = $true; SkipVersionCheck = $true; PassThru = $true
            PesterConfiguration = @{ TestResult = @{ Enabled = $true; OutputFormat = 'NUnit3'; OutputPath = $rawPath } }
            ErrorAction = 'Continue'
        }
        $output = @(Maester\Invoke-Maester @parameters 2>&1)
        if ($output.Count -ne 1 -or $null -eq $output[0] -or $output[0] -is [Management.Automation.ErrorRecord] -or
            (Test-Path -LiteralPath $rawPath)) {
            # Native drift should never start Pester. Any raw evidence is an unexpected execution.
            throw (New-DriftSafeError 'drift.assessmentOutputInvalid')
        }
        $result = $output[0]
        Assert-MaesterDriftResults -MaesterResult $result -Receipt $Receipt
        & $maester {
            param($Result, $Path)
            Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
        } $result $junitPath
        $reports = [ordered]@{
            OutputHtmlPath = 'approved-drift.html'
            OutputJsonPath = 'approved-drift.json'
            OutputMarkdownPath = 'approved-drift.md'
            OutputSummaryPath = 'approved-drift-summary.md'
            JunitPath = 'native-junit.xml'
        }
        foreach ($key in @($reports.Keys)) {
            $report = Get-Item -LiteralPath (Join-Path $OutputParent $reports[$key]) -Force -ErrorAction Stop
            if ($report -isnot [IO.FileInfo] -or $report.LinkType -or !$report.Length) {
                throw (New-DriftSafeError 'drift.reportInvalid')
            }
            $reports[$key] = $report.FullName
        }
        $reports.Result = $result
    }
    catch {
        $invokeError = $_.Exception
    }
    finally {
        $restore = if ($null -eq $previousDriftRoot) { [Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restore, 'Process')
        try { Remove-DriftOwnedDirectory -Path $Receipt.StageRoot -Parent $expectedStageParent -LeafPattern $stagePattern }
        catch {
            $cleanup = New-DriftSafeError 'drift.stagingCleanupFailed'
            $cleanup.Data['StageRoot'] = [IO.Path]::GetFullPath($Receipt.StageRoot)
            if ($null -ne $invokeError) { $cleanup.Data['InvocationException'] = $invokeError }
            throw $cleanup
        }
    }
    if ($null -ne $invokeError) {
        $failure = New-DriftSafeError 'drift.runFailed'
        $failure.Data['InvocationException'] = $invokeError
        throw $failure
    }
    [pscustomobject]$reports
}

Export-ModuleMember -Function New-MaesterDriftRunRoot, Assert-MaesterDriftTenantContext, Assert-MaesterDriftResults, Invoke-MaesterApprovedDrift, Remove-DriftOwnedDirectory
