#Requires -Version 7.6
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-ReversionGit {
  param(
    [string]$Workspace,
    [string[]]$Arguments,
    [hashtable]$Environment = @{},
    [int[]]$AcceptedExitCodes = @(0),
    [switch]$Network
  )
  $git = Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1
  $start = [Diagnostics.ProcessStartInfo]::new($git.Source)
  $start.WorkingDirectory = $Workspace
  $start.RedirectStandardOutput = $true
  $start.RedirectStandardError = $true
  foreach ($key in @($start.Environment.Keys)) {
    if ($key.StartsWith('GIT_', [StringComparison]::OrdinalIgnoreCase)) {
      [void]$start.Environment.Remove($key)
    }
  }
  $start.Environment['GIT_CONFIG_NOSYSTEM'] = '1'
  $start.Environment['GIT_CONFIG_GLOBAL'] = Join-Path $Workspace 'empty.config'
  $start.Environment['GIT_TERMINAL_PROMPT'] = '0'
  $start.Environment['GIT_NO_REPLACE_OBJECTS'] = '1'
  foreach ($key in $Environment.Keys) { $start.Environment[$key] = [string]$Environment[$key] }
  foreach ($arg in $Arguments) { $start.ArgumentList.Add($arg) }

  $process = [Diagnostics.Process]::Start($start)
  try {
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
    if (-not $process.WaitForExit(60000)) {
      if (-not $process.HasExited) { $process.Kill($true) }
      throw 'Git operation timed out. Reconcile an uncertain publication before retrying.'
    }
    [void]$stderr.GetAwaiter().GetResult()
    if ($process.ExitCode -notin $AcceptedExitCodes) {
      if ($Network) { throw 'Git transport failed. Reconcile the exact approved ref before retrying.' }
      throw "Git verification failed during '$($Arguments[0])'."
    }
    [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout.GetAwaiter().GetResult() }
  }
  finally { $process.Dispose() }
}

function Get-ReversionHash {
  param($Value)
  $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 10 -Compress))
  [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes))
}

function Assert-ReversionCommit {
  param([AllowEmptyString()][string]$Value)
  if ($Value -cnotmatch '\A[0-9a-f]{40}\z' -or $Value -ceq ('0' * 40)) {
    throw 'An exact SHA-1 Git commit is required.'
  }
}

function Get-ReversionFile {
  param([string]$Workspace, [string]$Commit, [string]$Path)
  if (-not $Commit) { return $null }
  $entry = (Invoke-ReversionGit $Workspace @('--literal-pathspecs', 'ls-tree', '-z', $Commit, '--', $Path)).Output
  if (-not $entry) { return $null }
  if ($entry -cnotmatch '\A(100644|100755) blob ([a-f0-9]{40})\t([^\x00]+)\x00\z' -or $Matches[3] -cne $Path) {
    throw 'A publication path is no longer an exact regular file.'
  }
  [ordered]@{ mode = $Matches[1]; blob = $Matches[2] }
}

function Test-ReversionPathsTouched {
  param([string]$Workspace, [string]$From, [string]$To, [string[]]$Paths)
  if ($From -ceq $To) { return $false }
  $range = "$From..$To"
  # Path-limited history can simplify merge commits. Inspect every parent
  # of each merge found by a separate, unfiltered walk.
  $mergeLimit = 32
  $output = (Invoke-ReversionGit $Workspace @('rev-list','--min-parents=2',"--max-count=$($mergeLimit + 1)",$range)).Output.Trim()
  if ($output) {
    $merges = $output -split '\r?\n'
    if ($merges.Count -gt $mergeLimit) {
      throw 'Merge history exceeds the publication review limit. Leave the receipt unresolved and review a targeted recovery plan.'
    }
    foreach ($merge in $merges) {
      Assert-ReversionCommit $merge
      $diff = (Invoke-ReversionGit $Workspace (@('--literal-pathspecs','diff-tree','--no-commit-id','--name-only','--no-renames','-r','-m',$merge,'--') + $Paths)).Output
      if ($diff) { return $true }
    }
  }
  $ordinary = (Invoke-ReversionGit $Workspace (@('--literal-pathspecs','rev-list','--full-history','--max-count=1',$range,'--') + $Paths)).Output
  [bool]$ordinary
}

function Write-ReversionPushGuard {
  param([string]$Workspace)
  $hooks = Join-Path $Workspace 'hooks'
  [void][IO.Directory]::CreateDirectory($hooks)
  $script = @'
#!/bin/sh
set -eu
IFS=' ' read -r local_ref local_oid remote_ref remote_oid || exit 1
test "$local_oid" = "$MAESTER_REVERT_COMMIT"
test "$remote_ref" = "$MAESTER_REVERT_REF"
test "$remote_oid" = "$MAESTER_REVERT_TIP"
! IFS= read -r extra
'@
  $hook = Join-Path $hooks 'pre-push'
  [IO.File]::WriteAllText($hook, (($script -replace "`r`n", "`n") + "`n"), [Text.UTF8Encoding]::new($false))
  if (-not $IsWindows) {
    [IO.File]::SetUnixFileMode($hook, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
  }
  $hooks
}

function Read-ReversionCheckpoint {
  param([string]$Path)
  $info = [IO.FileInfo]::new($Path)
  if ($info.Attributes -band [IO.FileAttributes]::ReparsePoint -and $info.Exists) {
    throw 'The reversion checkpoint cannot be a symbolic link.'
  }
  if ($null -ne $info.LinkTarget) { throw 'The reversion checkpoint cannot be a symbolic link.' }
  if (-not $info.Exists) { return $null }
  if ($info.Length -le 0 -or $info.Length -gt 1024) { throw 'The reversion checkpoint has an invalid size.' }
  [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false, $true))
}

function Write-ReversionCheckpoint {
  param([string]$Path, [string]$Body)
  $staging = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
  try {
    $options = [IO.FileStreamOptions]::new()
    $options.Mode = [IO.FileMode]::CreateNew
    $options.Access = [IO.FileAccess]::Write
    if (-not $IsWindows) {
      $options.UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
    }
    $stream = [IO.FileStream]::new($staging, $options)
    try {
      $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
      $stream.Write($bytes, 0, $bytes.Length)
      $stream.Flush($true)
    }
    finally { $stream.Dispose() }
    [IO.File]::Move($staging, $Path)
  }
  finally { [IO.File]::Delete($staging) }
}

function Get-PublicationTransport {
  param($Journal, $Target, $Remote, $BearerToken, $AssertProviderTarget, [switch]$OfflineFixture)
  $network = @{}
  if ($OfflineFixture) {
    if (-not [IO.Path]::IsPathFullyQualified($Remote) -or $BearerToken) { throw 'An offline fixture must use a local repository without credentials.' }
    $network.GIT_ALLOW_PROTOCOL = 'file'
  }
  else {
    $organization = [string]$journal.binding.adoOrganizationUrl
    if ($organization -cnotmatch '\Ahttps://dev\.azure\.com/[A-Za-z0-9][A-Za-z0-9-]{0,63}/?\z') {
      throw 'The journal does not bind an exact Azure DevOps organization.'
    }
    $expectedRemote = "$($organization.TrimEnd('/'))/$($target.projectId)/_git/$($target.repositoryId)"
    if (-not $AssertProviderTarget -or $BearerToken -cnotmatch '\A[A-Za-z0-9._~-]+\z' -or ![string]::Equals($Remote, $expectedRemote, [StringComparison]::Ordinal)) {
      throw 'Reversion requires the verified Azure DevOps destination and tenant-bound credential.'
    }
    $network.GIT_ALLOW_PROTOCOL = 'https'
    $network.GIT_CONFIG_COUNT = 3
    $network.GIT_CONFIG_KEY_0 = 'http.extraHeader'
    $network.GIT_CONFIG_VALUE_0 = "Authorization: Bearer $BearerToken"
    $network.GIT_CONFIG_KEY_1 = 'http.followRedirects'
    $network.GIT_CONFIG_VALUE_1 = 'false'
    $network.GIT_CONFIG_KEY_2 = 'credential.helper'
    $network.GIT_CONFIG_VALUE_2 = ''
  }

  $network
}

# A new receipt records all reviewed paths, including unchanged files. The
# original path-only receipts remain usable for already acknowledged inverses.
function Get-PublicationChanges {
  param($Workspace, $Record, [switch]$PriorOnly, [switch]$RequireBlobs)

  $before = [string]$Record.before.commitId
  $published = [string]$Record.after.commitId
  Assert-ReversionCommit $published
  if ($before) { Assert-ReversionCommit $before }
  if ($before -ceq $published -or $Record.before.commitId -isnot [string]) {
    throw [IO.InvalidDataException]::new('Invalid publication parent.')
  }
  $original = @($Record.before.files)
  $intended = @($Record.after.files)
  if (!$original.Count -or $original.Count -ne $intended.Count) {
    throw [IO.InvalidDataException]::new('Publication before and after manifests differ.')
  }

  $legacy = $original[0] -is [string]
  if ($legacy -and $RequireBlobs) { throw 'The original path-only receipt cannot attest reviewed blobs.' }
  if (!$PriorOnly) {
    $line = (Invoke-ReversionGit $Workspace @('rev-list','--parents','--max-count=1',$published)).Output.Trim()
    $expected = if ($before) { "$published $before" } else { $published }
    if ($line -cne $expected) { throw [IO.InvalidDataException]::new('Publication parent does not match the exact before-state.') }
  }
  $allowed = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  for ($i = 0; $i -lt $original.Count; $i++) {
    $left = $original[$i]
    $right = $intended[$i]
    if ($legacy) {
      if ($left -isnot [string] -or $right -isnot [string]) { throw [IO.InvalidDataException]::new('Mixed publication metadata.') }
      $path = $left
      $afterPath = $right
    } else {
      if ($left -isnot [Collections.IDictionary] -or $right -isnot [Collections.IDictionary]) {
        throw [IO.InvalidDataException]::new('Incomplete publication metadata.')
      }
      $path = $left.path
      $afterPath = $right.path
    }
    if ($path -cnotmatch '\A[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*\z' -or
        ($path.Split('/') | Where-Object { $_ -in '.', '..', '.git' }) -or !$allowed.Add($path) -or
        ![string]::Equals($path, $afterPath, [StringComparison]::Ordinal)) {
      throw [IO.InvalidDataException]::new('Invalid file manifest in the publication receipt.')
    }
    if ($legacy) { continue }
    Assert-ReversionCommit $right.blobId
    if ($null -ne $left.blobId) { Assert-ReversionCommit $left.blobId }
    $priorFile = Get-ReversionFile $Workspace $before $path
    if (($null -eq $priorFile) -ne ($null -eq $left.blobId) -or ($priorFile -and $priorFile.blob -cne $left.blobId)) {
      throw [IO.InvalidDataException]::new('Prior blob differs from the publication manifest.')
    }
    if (!$PriorOnly) {
      $file = Get-ReversionFile $Workspace $published $path
      if (!$file -or $file.blob -cne $right.blobId) {
        throw [IO.InvalidDataException]::new('Published blob differs from the publication manifest.')
      }
    }
  }
  if ($PriorOnly) { return }
  $diff = (Invoke-ReversionGit $Workspace @('diff-tree','--no-commit-id','--name-only','-z','--root','--no-renames','-r',$published)).Output
  $paths = @($diff.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries) | Sort-Object -CaseSensitive)
  if (!$paths.Count) { throw [IO.InvalidDataException]::new('The publication receipt does not describe a changed tree.') }
  foreach ($path in $paths) {
    if (!$allowed.Contains($path)) { throw [IO.InvalidDataException]::new('The publication changed a path outside its acknowledged manifest.') }
  }
  $paths
}

function Get-ObservedPublicationRef {
  param($Workspace, $Remote, $Branch, $Network)
  $result = Invoke-ReversionGit $Workspace @('ls-remote','--refs','--exit-code','--',$Remote,$Branch) $Network -Network -AcceptedExitCodes @(0,2)
  if ($result.ExitCode -eq 2 -and !$result.Output) { return '' }
  if ($result.ExitCode -ne 0 -or $result.Output -cnotmatch '\A([a-f0-9]{40})\t([^\r\n]+)\r?\n\z' -or
      ![string]::Equals($Matches[2], $Branch, [StringComparison]::Ordinal)) { throw 'Ambiguous ref readback.' }
  Assert-ReversionCommit $Matches[1]
  $Matches[1]
}

function Get-MaesterAdoPublicationObservation {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Session,
    [Parameter(Mandatory)][guid]$OperationId,
    [Parameter(Mandatory)][string]$Remote,
    [string]$BearerToken,
    [scriptblock]$AssertProviderTarget,
    [switch]$OfflineFixture
  )

  $journal = Get-MaesterOwnershipJournal -Session $Session
  $matchesById = @($journal.records | Where-Object operationId -CEQ $OperationId.ToString('D'))
  if ($matchesById.Count -ne 1 -or $matchesById[0].kind -cne 'AdoRepositoryPublication' -or
      $matchesById[0].ownership -cne 'Mutation' -or $matchesById[0].state -cne 'pending') {
    throw 'Select one exact pending original publication.'
  }
  $record = $matchesById[0]
  $target = $record.expected
  if ($target.organizationId -cne $journal.binding.organizationId -or $target.projectId -cne $journal.binding.projectId -or
      $target.projectId -cne $journal.binding.adoProjectId -or !$target.branch.StartsWith('refs/heads/', [StringComparison]::Ordinal)) {
    throw 'The publication receipt does not match the exact project or branch.'
  }
  $network = Get-PublicationTransport $journal $target $Remote $BearerToken $AssertProviderTarget -OfflineFixture:$OfflineFixture
  $report = [ordered]@{
    operationId = $record.operationId; journalState = $record.state; planHash = $record.planHash
    organizationId = $target.organizationId; projectId = $target.projectId; repositoryId = $target.repositoryId
    ref = $target.branch; priorTip = $record.before.commitId; intendedTip = $record.after.commitId
    manifestSha256 = Get-ReversionHash @($record.before, $record.after)
    observedTip = $null; state = 'Unknown'; reason = 'ReadOrEvidenceUnavailable'
  }
  $workspace = [IO.Directory]::CreateTempSubdirectory('maester-ado-observe-').FullName
  try {
    [IO.File]::WriteAllText((Join-Path $workspace 'empty.config'), '')
    $null = Invoke-ReversionGit $workspace @('init','--bare','--quiet','--template=','--object-format=sha1','.')
    $null = Invoke-ReversionGit $workspace @('check-ref-format',$target.branch)
    if ($AssertProviderTarget) { & $AssertProviderTarget | Out-Null }
    $tip = Get-ObservedPublicationRef $workspace $Remote $target.branch $network
    $report.observedTip = $tip
    if ($tip -cne $report.intendedTip -and $tip -cne $report.priorTip) {
      $report.state = 'Conflict'
      $report.reason = 'UnexpectedRef'
      return [pscustomobject]$report
    }
    if ($tip) {
      $null = Invoke-ReversionGit $workspace @('fetch','--no-tags','--no-recurse-submodules','--quiet','--',$Remote,$target.branch) $network -Network
      $fetched = (Invoke-ReversionGit $workspace @('rev-parse','--verify','FETCH_HEAD^{commit}')).Output.Trim()
      if ($fetched -cne $tip) { throw [IO.InvalidDataException]::new('Ref moved during fetch.') }
    }
    $priorOnly = $tip -ceq $report.priorTip
    $null = Get-PublicationChanges $workspace $record -PriorOnly:$priorOnly -RequireBlobs
    if ($AssertProviderTarget) { & $AssertProviderTarget | Out-Null }
    if ((Get-ObservedPublicationRef $workspace $Remote $target.branch $network) -cne $tip) {
      throw [IO.InvalidDataException]::new('Ref moved during verification.')
    }
    $report.state = if ($priorOnly) { 'ObservedPriorState' } else { 'VerifiedIntendedTip' }
    $report.reason = if ($priorOnly) { 'PriorStateOnly' } else { 'ExactParentAndManifest' }
  } catch [IO.InvalidDataException] {
    $report.state = 'Conflict'
    $report.reason = 'TargetRefOrEvidenceMismatch'
  } catch {
    # Never disclose credential-bearing transport errors or infer absence.
    $report.state = 'Unknown'
  } finally { [IO.Directory]::Delete($workspace, $true) }
  [pscustomobject]$report
}

function Invoke-MaesterAdoPublicationReversion {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Session,
    [Parameter(Mandatory)][guid]$OperationId,
    [Parameter(Mandatory)][string]$Remote,
    [string]$BearerToken,
    [string]$ExpectedTip,
    [string]$ApprovedPlanHash,
    [scriptblock]$AssertProviderTarget,
    [switch]$Apply,
    [switch]$OfflineFixture
  )

  $journal = Get-MaesterOwnershipJournal -Session $Session
  $receipts = @($journal.records | Where-Object operationId -CEQ $OperationId.ToString('D'))
  if ($receipts.Count -ne 1) { throw 'The exact publication receipt was not found.' }
  $record = $receipts[0]
  if ($record.kind -cne 'AdoRepositoryPublication' -or $record.ownership -cne 'Mutation' -or
      $record.coveredByOperationId -or $record['supersedesOperationId'] -or $record.state -cnotin @('applied','deleting','deleted')) {
    throw 'Reversion requires an acknowledged, uncovered publication. Resolve pending or conflicting operations separately.'
  }
  $target = $record.expected
  if ($target.organizationId -cne $journal.binding.organizationId -or $target.projectId -cne $journal.binding.projectId -or
      $target.projectId -cne $journal.binding.adoProjectId -or $target.repositoryId -cne $record.exactIds.repositoryId) {
    throw 'Publication receipt does not match the bound repository identity.'
  }
  if (@($journal.records | Where-Object {
    $_.operationId -cne $record.operationId -and $_.kind -ceq 'AdoRepositoryPublication' -and
    $_.expected.repositoryId -ceq $target.repositoryId -and $_.expected.branch -ceq $target.branch -and $_.state -cne 'deleted'
  }).Count) { throw 'Multiple active generations require a reviewed recovery plan.' }

  $branch = [string]$target.branch
  if (-not $branch.StartsWith('refs/heads/', [StringComparison]::Ordinal)) {
    throw 'Reversion requires a refs/heads/ branch.'
  }
  $checkpointPath = "$($Session.JournalPath).reversion-$($record.operationId).json"
  $storedCheckpoint = Read-ReversionCheckpoint $checkpointPath
  if (-not $storedCheckpoint -and $record.state -cne 'applied') {
    throw 'The original durable reversion checkpoint is missing. Review the exact branch before proceeding.'
  }
  if ($storedCheckpoint -and -not $Apply) {
    throw 'An approved reversion is already recorded. Use the original reviewed tip and plan hash.'
  }
  $published = [string]$record.after.commitId
  $before = [string]$record.before.commitId
  Assert-ReversionCommit $published
  if ($before) { Assert-ReversionCommit $before }
  if ($published -cne $record.exactIds.commitId) { throw 'Publication commit lacks exact provider acknowledgement.' }
  if ($Apply -and (-not $ExpectedTip -or $ApprovedPlanHash -cnotmatch '\A[0-9a-f]{64}\z')) {
    throw 'Apply requires the exact observed tip and approved plan hash.'
  }

  $network = Get-PublicationTransport $journal $target $Remote $BearerToken $AssertProviderTarget -OfflineFixture:$OfflineFixture
  $workspace = [IO.Directory]::CreateTempSubdirectory('maester-ado-reversion-').FullName
  try {
    [IO.File]::WriteAllText((Join-Path $workspace 'empty.config'), '')
    $null = Invoke-ReversionGit $workspace @('init', '--bare', '--quiet', '--template=', '--object-format=sha1', '.')
    $null = Invoke-ReversionGit $workspace @('check-ref-format', $branch)
    $fetch = @('fetch','--no-tags','--no-recurse-submodules','--quiet','--',$Remote,$branch)
    $null = Invoke-ReversionGit $workspace $fetch $network -Network
    $current = (Invoke-ReversionGit $workspace @('rev-parse','--verify','FETCH_HEAD')).Output.Trim()
    Assert-ReversionCommit $current
    if (-not $ExpectedTip) {
      if ($record.state -cne 'applied') { throw 'Retry requires the original reviewed tip and plan hash.' }
      $ExpectedTip = $current
    }
    Assert-ReversionCommit $ExpectedTip
    if ((Invoke-ReversionGit $workspace @('merge-base','--is-ancestor',$published,$ExpectedTip) -AcceptedExitCodes @(0,1)).ExitCode -ne 0) {
      throw 'The publication is not an ancestor of the approved tip. Review repository history before retrying.'
    }
    $paths = @(Get-PublicationChanges $workspace $record)
    if (Test-ReversionPathsTouched $workspace $published $ExpectedTip $paths) {
      throw 'A later commit touched a publication path. Preserve it and review a targeted recovery plan.'
    }

    $changes = @(foreach ($file in $paths) {
      $original = Get-ReversionFile $workspace $before $file
      $publishedFile = Get-ReversionFile $workspace $published $file
      $now = Get-ReversionFile $workspace $ExpectedTip $file
      if ((Get-ReversionHash $now) -cne (Get-ReversionHash $publishedFile)) {
        throw 'A later commit touched a publication path. Preserve it and review a targeted recovery plan.'
      }
      [ordered]@{ path = $file; original = $original; published = $publishedFile }
    })

    $plan = [ordered]@{
      schemaVersion = '1.0'; operationId = $record.operationId
      organizationUrl = $journal.binding.adoOrganizationUrl; organizationId = $target.organizationId
      projectId = $target.projectId; repositoryId = $target.repositoryId; ref = $branch
      beforeCommit = $before; publicationCommit = $published; expectedTip = $ExpectedTip; changes = $changes
    }
    $hash = Get-ReversionHash $plan
    if (-not $Apply) {
      if ($current -cne $ExpectedTip) { throw 'The branch moved. Review a fresh plan.' }
      return [pscustomobject]@{ state = 'PlanOnly'; planHash = $hash; plan = $plan }
    }
    if ($hash -cne $ApprovedPlanHash) { throw 'Reversion plan did not match the approved hash.' }

    $index = @{ GIT_INDEX_FILE = (Join-Path $workspace 'rollback.index') }
    $null = Invoke-ReversionGit $workspace @('read-tree',$ExpectedTip) $index
    foreach ($change in $changes) {
      if ($change.original) {
        $null = Invoke-ReversionGit $workspace @('update-index','--add','--cacheinfo',
          "$($change.original.mode),$($change.original.blob),$($change.path)") $index
      }
      else {
        $null = Invoke-ReversionGit $workspace @("--work-tree=$workspace",'update-index','--force-remove','--',$change.path) $index
      }
    }
    $tree = (Invoke-ReversionGit $workspace @('write-tree') $index).Output.Trim()
    # Verify the staged tree cannot silently replace an unrelated parent or child path.
    $out = (Invoke-ReversionGit $workspace @('diff-tree','--no-commit-id','--name-only','-z','--no-renames','-r',$ExpectedTip,$tree)).Output
    $actualPaths = @($out.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries) | Sort-Object -CaseSensitive)
    if ((Get-ReversionHash $actualPaths) -cne (Get-ReversionHash $paths)) {
      throw 'The inverse tree would change other paths. Preserve the repository and review a recovery plan.'
    }
    $date = (Invoke-ReversionGit $workspace @('show','-s','--format=%cI',$ExpectedTip)).Output.Trim()
    $author = @{
      GIT_AUTHOR_NAME = 'maester-reversion'; GIT_AUTHOR_EMAIL = 'maester-reversion@local'
      GIT_COMMITTER_NAME = 'maester-reversion'; GIT_COMMITTER_EMAIL = 'maester-reversion@local'
      GIT_AUTHOR_DATE = $date; GIT_COMMITTER_DATE = $date
    }
    $commit = (Invoke-ReversionGit $workspace @('commit-tree',$tree,'-p',$ExpectedTip,'-m',"Revert Maester publication $($record.operationId) [$hash]") $author).Output.Trim()
    Assert-ReversionCommit $commit

    $expectedCheckpoint = ConvertTo-Json -Compress -InputObject ([ordered]@{
      operationId = $record.operationId; expectedTip = $ExpectedTip; planHash = $hash; inverseCommit = $commit
    })
    if ($storedCheckpoint -and $storedCheckpoint -cne $expectedCheckpoint) {
      throw 'Reversion retry differs from the original durable approved checkpoint.'
    }

    if ($current -cne $ExpectedTip) {
      if ($record.state -ceq 'applied' -or
          (Invoke-ReversionGit $workspace @('merge-base','--is-ancestor',$commit,$current) -AcceptedExitCodes @(0,1)).ExitCode -ne 0) {
        throw 'The current ref changed and no exact previously attempted revert could be verified.'
      }
    }
    else {
      if ($record.state -ceq 'deleted') { throw 'The verified reversion is no longer in branch history. Stop for review.' }
      if ($AssertProviderTarget) { & $AssertProviderTarget | Out-Null }
      $hooks = Write-ReversionPushGuard $workspace
      $network.MAESTER_REVERT_COMMIT = $commit
      $network.MAESTER_REVERT_REF = $branch
      $network.MAESTER_REVERT_TIP = $ExpectedTip
      if (-not $storedCheckpoint) { Write-ReversionCheckpoint $checkpointPath $expectedCheckpoint }
      $null = Set-MaesterOwnedOperationState -Session $Session -OperationId $OperationId.ToString('D') -State deleting
      # Normal fast-forward only. The hook binds the server-advertised old ref;
      # Git's ref update rejects changes between negotiation and the server write.
      $null = Invoke-ReversionGit $workspace @('-c',"core.hooksPath=$hooks",'push','--no-signed','--',$Remote,"${commit}:$branch") $network -Network
      $null = Invoke-ReversionGit $workspace $fetch $network -Network
      $current = (Invoke-ReversionGit $workspace @('rev-parse','--verify','FETCH_HEAD')).Output.Trim()
      if ((Invoke-ReversionGit $workspace @('merge-base','--is-ancestor',$commit,$current) -AcceptedExitCodes @(0,1)).ExitCode -ne 0) {
        throw 'The exact revert was not verified in current history; leave the operation unresolved.'
      }
    }

    # An inverse in the graph is insufficient: subsequent work may have
    # reinstated a published path before the first terminal checkpoint.
    if ($record.state -cne 'deleted' -and $current -cne $commit) {
      $conflict = 'The current ref changed a publication path after the recorded inverse. Leave the receipt unresolved and review a targeted recovery plan.'
      if (Test-ReversionPathsTouched $workspace $commit $current $paths) { throw $conflict }
      foreach ($change in $changes) {
        $observed = Get-ReversionFile $workspace $current $change.path
        if ((Get-ReversionHash $observed) -cne (Get-ReversionHash $change.original)) { throw $conflict }
      }
    }

    $null = Set-MaesterOwnedOperationState -Session $Session -OperationId $OperationId.ToString('D') -State deleted
    [pscustomobject]@{ state = 'Reverted'; operationId = $record.operationId; revertedCommit = $commit; currentTip = $current; planHash = $hash }
  }
  finally { [IO.Directory]::Delete($workspace, $true) }
}

Export-ModuleMember -Function Invoke-MaesterAdoPublicationReversion, Get-MaesterAdoPublicationObservation
