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
    if (-not $AssertProviderTarget -or $BearerToken -cnotmatch '\A[A-Za-z0-9._~-]+\z' -or $Remote -cne $expectedRemote) {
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
    $parentLine = (Invoke-ReversionGit $workspace @('rev-list','--parents','--max-count=1',$published)).Output.Trim()
    $expectedParentLine = if ($before) { "$published $before" } else { $published }
    if ($parentLine -cne $expectedParentLine) { throw 'Publication parent does not match the exact before-state.' }

    $allowed = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in @($record.before.files)) {
      if ($file -cnotmatch '\A[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*\z' -or
          ($file.Split('/') | Where-Object { $_ -in '.', '..', '.git' }) -or -not $allowed.Add($file)) {
        throw 'Invalid file manifest in the publication receipt.'
      }
    }
    if ($allowed.Count -ne @($record.after.files).Count -or @($record.after.files | Where-Object { -not $allowed.Contains($_) }).Count) {
      throw 'Publication before and after manifests differ.'
    }
    $diff = (Invoke-ReversionGit $workspace @('diff-tree','--no-commit-id','--name-only','-z','--root','--no-renames','-r',$published)).Output
    $paths = @($diff.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries) | Sort-Object -CaseSensitive)
    if (-not $paths.Count) { throw 'The publication receipt does not describe a changed tree.' }
    if (Test-ReversionPathsTouched $workspace $published $ExpectedTip $paths) {
      throw 'A later commit touched a publication path. Preserve it and review a targeted recovery plan.'
    }

    $changes = @(foreach ($file in $paths) {
      if (-not $allowed.Contains($file)) { throw 'The publication changed a path outside its acknowledged manifest.' }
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

Export-ModuleMember -Function Invoke-MaesterAdoPublicationReversion
