BeforeAll {
  $root = Split-Path $PSScriptRoot -Parent
  $vendor = Join-Path $root 'scripts/vendor/Azd.MaesterHooks'
  Import-Module (Join-Path $vendor 'Maester-OwnershipJournal.psm1')
  $cleanup = Import-Module (Join-Path $vendor 'Maester-PreDownCleanup.psm1') -PassThru
  Import-Module (Join-Path $root 'scripts/publication/Maester-AdoPublicationReversion.psm1')
  $gitExe = (Get-Command git -CommandType Application | Select-Object -First 1).Source
  function Invoke-FixtureGit {
    $output = & $gitExe -C $fixture @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Fixture Git failed: $output" }
    $output
  }
  function Save-FixtureCommit {
    param([string]$Message)
    Invoke-FixtureGit add -A
    Invoke-FixtureGit -c user.name=fixture -c user.email=fixture@local commit --quiet -m $Message
    Invoke-FixtureGit rev-parse HEAD
  }
  function Add-PublicationReceipt {
    param([AllowEmptyString()][string]$Before, [string]$After, [string[]]$Files, [switch]$Pending, [string]$Branch = 'refs/heads/main')
    $record = Start-MaesterOwnedOperation -Session $session -Key "Publication:repo:main:${After}" -Kind AdoRepositoryPublication `
      -Ownership Mutation -PlanHash ('b' * 64) -Expected @{
        organizationId = $binding.organizationId; projectId = $binding.projectId; repositoryId = $repositoryId; branch = $Branch
      } -Before @{ commitId = $Before; files = $Files } -After @{ commitId = $After; files = $Files }
    if ($Pending) { return $record.operationId }
    (Complete-MaesterOwnedOperation -Session $session -OperationId $record.operationId -ExactIds @{
      repositoryId = $repositoryId; commitId = $After
    }).operationId
  }
}
Describe 'Exact reused repository publication reversion' {
  BeforeEach {
    $sandbox = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $fixture = (New-Item -ItemType Directory (Join-Path $sandbox 'work')).FullName
    $remote = Join-Path $sandbox 'remote.git'
    Invoke-FixtureGit init --quiet -b main
    Invoke-FixtureGit init --bare --quiet -b main $remote
    $project = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $binding = @{
      environmentName = 'test'; tenantId = '11111111-1111-4111-8111-111111111111'; subscriptionId = '22222222-2222-4222-8222-222222222222'
      solutionName = 'azure-devops'; resourceGroupId = '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-test'
      setupClientId = '99999999-9999-4999-8999-999999999999'; organizationId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
      projectId = '33333333-3333-4333-8333-333333333333'; adoProjectId = '33333333-3333-4333-8333-333333333333'
      organizationName = 'fixture'; projectName = 'fixture'; adoOrganizationUrl = 'https://dev.azure.com/fixture'
    }
    $repositoryId = '44444444-4444-4444-8444-444444444444'
    $session = Open-MaesterOwnershipJournal -ProjectRoot $project -Binding $binding
    $arguments = @{ Session = $session; Remote = $remote; OfflineFixture = $true }
    $oldPipe = Join-Path $fixture 'azure-pipelines.yml'
    $newFile = Join-Path $fixture 'new.yml'
    $notes = Join-Path $fixture 'notes.txt'
  }
  AfterEach { $session.Dispose() }

  It 'reports <Scenario> as <State> without advancing the original receipt' -ForEach @(
    @{ Scenario='intended'; State='VerifiedIntendedTip' }
    @{ Scenario='prior'; State='ObservedPriorState' }
    @{ Scenario='absent initial branch'; State='ObservedPriorState' }
    @{ Scenario='missing branch'; State='Conflict' }
    @{ Scenario='divergent'; State='Conflict' }
    @{ Scenario='moving ref'; State='Conflict' }
    @{ Scenario='wrong parent'; State='Conflict' }
    @{ Scenario='prior blob'; State='Conflict' }
    @{ Scenario='wrong blob'; State='Conflict' }
    @{ Scenario='unmanifested file'; State='Conflict' }
    @{ Scenario='legacy evidence'; State='Unknown' }
    @{ Scenario='unavailable'; State='Unknown' }
  ) {
    Set-Content $oldPipe 'private initial bytes'
    $before = Save-FixtureCommit 'before'
    $left = @{ path='azure-pipelines.yml'; blobId=(Invoke-FixtureGit rev-parse 'HEAD:azure-pipelines.yml') }
    if ($Scenario -in 'prior','prior blob') { $null = Invoke-FixtureGit push -q $remote main }
    Set-Content $oldPipe 'private published bytes'
    if ($Scenario -eq 'unmanifested file') { Set-Content $notes 'extra' }
    $after = Save-FixtureCommit 'publication'
    $right = @{ path=$left.path; blobId=(Invoke-FixtureGit rev-parse 'HEAD:azure-pipelines.yml') }
    if ($Scenario -notin 'prior','prior blob','missing branch','absent initial branch') { $null = Invoke-FixtureGit push -q $remote main }
    switch ($Scenario) {
      'absent initial branch' { $before = ''; $left.blobId = $null }
      'divergent' {
        Set-Content $notes 'later'
        $null = Save-FixtureCommit 'unrelated'
        $null = Invoke-FixtureGit push -q $remote main
      }
      'moving ref' {
        Set-Content $notes 'concurrent'
        $null = Save-FixtureCommit 'concurrent'
        $probe = @{ count=0; git=$gitExe; work=$fixture; destination=$remote }
        $arguments.AssertProviderTarget = {
          $probe.count++
          if ($probe.count -eq 2) {
            & $probe.git -C $probe.work push -q $probe.destination main
            if ($LASTEXITCODE) { throw 'Fixture advance failed.' }
          }
        }.GetNewClosure()
      }
      'wrong parent' { $before = 'a' * 40 }
      'prior blob' { $left.blobId = 'b' * 40 }
      'wrong blob' { $right.blobId = 'b' * 40 }
      'legacy evidence' { $left = $right = 'azure-pipelines.yml' }
      'unavailable' { $arguments.Remote = Join-Path $sandbox missing.git }
    }
    $receipt = Start-MaesterOwnedOperation -Session $session -Key "Publication:repo:main:$after" -Kind AdoRepositoryPublication `
      -Ownership Mutation -PlanHash ('b' * 64) -Expected @{
        organizationId=$binding.organizationId; projectId=$binding.projectId; repositoryId=$repositoryId; branch='refs/heads/main'
      } -Before @{commitId=$before; files=@($left)} -After @{commitId=$after; files=@($right)}
    $arguments.OperationId = $receipt.operationId
    $hash = (Get-FileHash $session.JournalPath).Hash
    $report = Get-MaesterAdoPublicationObservation @arguments
    $report.state | Should -BeExactly $State
    $report.journalState | Should -BeExactly 'pending'
    $report.manifestSha256 | Should -Match '^[0-9a-f]{64}$'
    $report.intendedTip | Should -BeExactly $after
    $report.ref | Should -BeExactly 'refs/heads/main'
    if ($State -eq 'ObservedPriorState') { $report.observedTip | Should -BeExactly $before }
    if ($Scenario -eq 'moving ref') { $probe.count | Should -Be 2 }
    ($report | ConvertTo-Json) | Should -Not -Match 'private|fixture|remote.git'
    { Invoke-MaesterAdoPublicationReversion @arguments } | Should -Throw '*acknowledged*'
    (Get-FileHash $session.JournalPath).Hash | Should -BeExactly $hash
  }

  It 'restores exact bytes, removes a published addition, preserves subsequent unrelated work and unblocks canonical cleanup' {
    Set-Content $oldPipe 'initial'
    $before = Save-FixtureCommit 'before'
    Set-Content $oldPipe 'synthetic publication'
    Set-Content $newFile 'synthetic new'
    $published = Save-FixtureCommit 'publish'
    $arguments.OperationId = Add-PublicationReceipt $before $published @('azure-pipelines.yml','new.yml')
    Set-Content $notes 'unrelated later work'
    $later = Save-FixtureCommit 'later'
    $null = Invoke-FixtureGit push --quiet $remote main
    { & $cleanup { param($j) Assert-MaesterCleanupJournal $j } (Get-MaesterOwnershipJournal $session) } |
      Should -Throw '*shared mutation*'
    $plan = Invoke-MaesterAdoPublicationReversion @arguments
    $plan.state | Should -BeExactly 'PlanOnly'
    $plan.plan.expectedTip | Should -BeExactly $later
    ($plan | ConvertTo-Json -Depth 10) | Should -Not -Match 'synthetic|unrelated later work'
    $result = Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $later -ApprovedPlanHash $plan.planHash
    $result.state | Should -BeExactly 'Reverted'
    Invoke-FixtureGit fetch --quiet $remote refs/heads/main
    Invoke-FixtureGit rev-parse 'FETCH_HEAD^' | Should -BeExactly $later
    Invoke-FixtureGit show 'FETCH_HEAD:azure-pipelines.yml' | Should -BeExactly 'initial'
    Invoke-FixtureGit show 'FETCH_HEAD:notes.txt' | Should -BeExactly 'unrelated later work'
    Invoke-FixtureGit ls-tree --name-only FETCH_HEAD | Should -Be @('azure-pipelines.yml','notes.txt')
    { & $cleanup { param($j) Assert-MaesterCleanupJournal $j } (Get-MaesterOwnershipJournal $session) } | Should -Not -Throw
    $retry = Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $later -ApprovedPlanHash $plan.planHash
    $retry.revertedCommit | Should -BeExactly $result.revertedCommit
  }

  It 'retains the adopted ref when reverting an initial publication' {
    Set-Content $newFile 'new'
    $published = Save-FixtureCommit 'initial publication'
    $arguments.OperationId = Add-PublicationReceipt '' $published @('new.yml')
    $null = Invoke-FixtureGit push --quiet $remote main
    $plan = Invoke-MaesterAdoPublicationReversion @arguments
    $result = Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $published -ApprovedPlanHash $plan.planHash
    Invoke-FixtureGit fetch --quiet $remote refs/heads/main
    Invoke-FixtureGit rev-parse 'FETCH_HEAD^' | Should -BeExactly $published
    @(Invoke-FixtureGit ls-tree --name-only FETCH_HEAD).Count | Should -Be 0
    $result.currentTip | Should -BeExactly $result.revertedCommit
  }

  It 'rejects pending receipts and history that touches a published path even if the original content returns' {
    Set-Content $newFile 'new'
    $published = Save-FixtureCommit 'initial publication'
    $arguments.OperationId = Add-PublicationReceipt '' $published @('new.yml') -Pending
    $null = Invoke-FixtureGit push --quiet $remote main
    { Invoke-MaesterAdoPublicationReversion @arguments } | Should -Throw '*acknowledged*'
    $null = Complete-MaesterOwnedOperation -Session $session -OperationId $arguments.OperationId -ExactIds @{ repositoryId = $repositoryId; commitId = $published }
    Set-Content $newFile 'changed'
    $null = Save-FixtureCommit 'change'
    Set-Content $newFile 'new'
    $null = Save-FixtureCommit 'restore'
    $null = Invoke-FixtureGit push --quiet $remote main
    { Invoke-MaesterAdoPublicationReversion @arguments } | Should -Throw '*later commit touched*'
  }

  It 'rejects a changed path absent from the receipt' {
    Set-Content $newFile 'new'
    Set-Content $notes 'also changed'
    $published = Save-FixtureCommit 'publication'
    $null = Invoke-FixtureGit push --quiet $remote main
    $arguments.OperationId = Add-PublicationReceipt '' $published @('new.yml')
    { Invoke-MaesterAdoPublicationReversion @arguments } | Should -Throw '*outside its acknowledged manifest*'
  }

  It 'rejects a stale reviewed tip and a bad approval hash' {
    Set-Content $newFile 'new'
    $published = Save-FixtureCommit 'publication'
    $null = Invoke-FixtureGit push --quiet $remote main
    $arguments.OperationId = Add-PublicationReceipt '' $published @('new.yml')
    $plan = Invoke-MaesterAdoPublicationReversion @arguments
    { Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $published -ApprovedPlanHash ('a' * 64) } |
      Should -Throw '*approved hash*'
    Set-Content $notes 'new unrelated work'
    $later = Save-FixtureCommit 'move tip'
    $null = Invoke-FixtureGit push --quiet $remote main
    { Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $published -ApprovedPlanHash $plan.planHash } |
      Should -Throw '*current ref changed*'
    (Get-MaesterOwnershipJournal $session).records[0].state | Should -BeExactly applied
    (Invoke-MaesterAdoPublicationReversion @arguments).plan.expectedTip | Should -BeExactly $later
  }

  It 'refuses a concurrent branch update at the push boundary' {
    Set-Content $newFile 'new'
    $published = Save-FixtureCommit 'publication'
    $arguments.OperationId = Add-PublicationReceipt '' $published @('new.yml')
    $null = Invoke-FixtureGit push --quiet $remote main
    $plan = Invoke-MaesterAdoPublicationReversion @arguments
    $guard = {
      Set-Content $notes 'new unrelated work'
      $null = Save-FixtureCommit 'concurrent branch update'
      $null = Invoke-FixtureGit push --quiet $remote main
    }
    { Invoke-MaesterAdoPublicationReversion @arguments -AssertProviderTarget $guard -Apply -ExpectedTip $published -ApprovedPlanHash $plan.planHash } |
      Should -Throw '*transport failed*'
    Invoke-FixtureGit fetch --quiet $remote refs/heads/main
    Invoke-FixtureGit show 'FETCH_HEAD:notes.txt' | Should -BeExactly 'new unrelated work'
    Invoke-FixtureGit show 'FETCH_HEAD:new.yml' | Should -BeExactly 'new'
    (Get-MaesterOwnershipJournal $session).records[0].state | Should -BeExactly deleting
  }

  It 'rejects an acknowledged non-head Git ref before contacting the remote' {
    Set-Content $newFile 'new'
    $published = Save-FixtureCommit 'publication'
    $arguments.OperationId = Add-PublicationReceipt '' $published @('new.yml') -Branch 'refs/tags/main'
    { Invoke-MaesterAdoPublicationReversion @arguments } | Should -Throw '*refs/heads/*'
  }

  It 'reconciles an accepted push after a lost terminal checkpoint and preserves later unrelated work' {
    Set-Content $newFile 'disposable publication'
    $published = Save-FixtureCommit 'publication'
    $arguments.OperationId = Add-PublicationReceipt '' $published @('new.yml')
    $null = Invoke-FixtureGit push --quiet $remote main
    $plan = Invoke-MaesterAdoPublicationReversion @arguments
    $global:FailAdoTerminalCheckpoint = $true
    try {
      Mock Set-MaesterOwnedOperationState -ModuleName Maester-AdoPublicationReversion {
        $command = (Get-Module Maester-OwnershipJournal).ExportedCommands['Set-MaesterOwnedOperationState']
        & $command -Session $Session -OperationId $OperationId -State $State
      }
      Mock Set-MaesterOwnedOperationState -ModuleName Maester-AdoPublicationReversion {
        $global:FailAdoTerminalCheckpoint = $false
        throw 'simulated lost terminal checkpoint'
      } -ParameterFilter { $State -eq 'deleted' -and $global:FailAdoTerminalCheckpoint }
      { Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $published -ApprovedPlanHash $plan.planHash } |
        Should -Throw '*simulated lost terminal checkpoint*'
      (Get-MaesterOwnershipJournal $session).records[0].state | Should -BeExactly deleting
      $inverse = (Invoke-FixtureGit ls-remote $remote refs/heads/main).Split("`t")[0]
      $inverse | Should -Not -BeExactly $published
      $null = Invoke-FixtureGit pull --quiet --ff-only $remote main
      Set-Content $notes 'later unrelated content'
      $later = Save-FixtureCommit 'unrelated later work'
      $null = Invoke-FixtureGit push --quiet $remote main
      $result = Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $published -ApprovedPlanHash $plan.planHash
      $result.currentTip | Should -BeExactly $later
      $result.revertedCommit | Should -BeExactly $inverse
      (Invoke-FixtureGit ls-remote $remote refs/heads/main).Split("`t")[0] | Should -BeExactly $later
      (Get-MaesterOwnershipJournal $session).records[0].state | Should -BeExactly deleted
    }
    finally { Remove-Variable FailAdoTerminalCheckpoint -Scope Global -ErrorAction SilentlyContinue }
  }

  It 'requires PowerShell 7.6 for both publication scripts' {
    $paths = Get-ChildItem (Join-Path $root 'scripts/publication') -File
    $paths.Count | Should -Be 2
    foreach ($path in $paths) {
      $errors = $null
      $ast = [Management.Automation.Language.Parser]::ParseFile($path.FullName, [ref]$null, [ref]$errors)
      $errors | Should -BeNullOrEmpty
      $ast.ScriptRequirements.RequiredPSVersion | Should -Be ([version]'7.6')
    }
  }

  It 'retains a deleting receipt on rejected push and reconciles an explicitly retried approval' -Skip:$IsWindows {
    Set-Content $newFile 'new'
    $published = Save-FixtureCommit 'publication'
    $arguments.OperationId = Add-PublicationReceipt '' $published @('new.yml')
    $null = Invoke-FixtureGit push --quiet $remote main
    $plan = Invoke-MaesterAdoPublicationReversion @arguments
    $hook = Join-Path $remote 'hooks/pre-receive'
    [IO.File]::WriteAllText($hook, "#!/bin/sh`nexit 1`n")
    [IO.File]::SetUnixFileMode($hook, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserExecute)
    { Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $published -ApprovedPlanHash $plan.planHash } |
      Should -Throw '*transport failed*'
    (Get-MaesterOwnershipJournal $session).records[0].state | Should -BeExactly deleting
    (Invoke-FixtureGit ls-remote $remote refs/heads/main).Split("`t")[0] | Should -BeExactly $published
    $checkpoint = "$($session.JournalPath).reversion-$($arguments.OperationId).json"
    $saved = [IO.File]::ReadAllText($checkpoint)
    $tuple = ConvertFrom-Json $saved
    $tuple.expectedTip | Should -BeExactly $published
    $tuple.planHash | Should -BeExactly $plan.planHash
    $tuple.inverseCommit | Should -Match '^[0-9a-f]{40}$'
    { Invoke-MaesterAdoPublicationReversion @arguments -ExpectedTip $published } | Should -Throw '*already recorded*'
    [IO.File]::WriteAllText($checkpoint, ($saved.Replace($tuple.inverseCommit, ('a' * 40))))
    { Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $published -ApprovedPlanHash $plan.planHash } |
      Should -Throw '*original durable approved checkpoint*'
    [IO.File]::WriteAllText($checkpoint, $saved)
    Remove-Item -LiteralPath $hook -Force
    $result = Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $published -ApprovedPlanHash $plan.planHash
    $result.state | Should -BeExactly Reverted
    (Get-MaesterOwnershipJournal $session).records[0].state | Should -BeExactly deleted
  }
}

Describe 'Publication reversion entrypoint provider URL verification' {
  BeforeEach {
    $project = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $binding = @{
      environmentName = 'test'; tenantId = '11111111-1111-4111-8111-111111111111'; subscriptionId = '22222222-2222-4222-8222-222222222222'
      solutionName = 'azure-devops'; resourceGroupId = '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-test'
      setupClientId = '99999999-9999-4999-8999-999999999999'; organizationId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
      projectId = '33333333-3333-4333-8333-333333333333'; adoProjectId = '33333333-3333-4333-8333-333333333333'
      organizationName = 'fixture'; projectName = 'Fixture Project'; adoOrganizationUrl = 'https://dev.azure.com/fixture'
    }
    $repositoryId = '44444444-4444-4444-8444-444444444444'
    $session = Open-MaesterOwnershipJournal -ProjectRoot $project -Binding $binding
    $pending = [bool](Get-Variable -Name PendingObservation -ValueOnly -ErrorAction SilentlyContinue)
    try { $operation = Add-PublicationReceipt ('a' * 40) ('c' * 40) @('azure-pipelines.yml') -Pending:$pending }
    finally { $session.Dispose() }
    $entry = Join-Path $root 'scripts/publication/Invoke-AdoPublicationReversion.ps1'
    $params = @{ ProjectRoot = $project; EnvironmentName = 'test'; TenantId = $binding.tenantId; SubscriptionId = $binding.subscriptionId; OperationId = $operation }
    $global:MaesterReversionOfflineRepo = @{ id = $repositoryId; name = 'Fixture Repo'; project = @{ id = $binding.projectId; name = 'Fixture Project' }; remoteUrl = '' }
    $global:MaesterReversionOfflineOrg = $binding.organizationId
    Import-Module (Join-Path $vendor 'Maester-SetupHelpers.psm1')
    Mock Import-Module {}
    Mock Get-AzCliAccessToken { 'offline-token' }
    Mock Get-AzCliSubscriptionContext { @{ state = 'Enabled' } }
    Mock Invoke-RestMethod {
      if ($MaximumRedirection -ne 0 -or $Headers.Authorization -cne 'Bearer offline-token') { throw 'Unsafe API request.' }
      if ($Uri.AbsolutePath -ceq '/fixture/_apis/connectionData') { return @{ instanceId = $global:MaesterReversionOfflineOrg } }
      if ($Uri.AbsolutePath -ceq '/fixture/33333333-3333-4333-8333-333333333333/_apis/git/repositories/44444444-4444-4444-8444-444444444444') {
        return $global:MaesterReversionOfflineRepo
      }
      throw 'Unexpected API request.'
    }
    Mock Invoke-MaesterAdoPublicationReversion {
      & $AssertProviderTarget
      $Remote
    }
  }

  AfterEach {
    Remove-Variable MaesterReversionOfflineOrg, MaesterReversionOfflineRepo -Scope Global -ErrorAction SilentlyContinue
  }

  It 'isolates read-only reconciliation when provider identity is <Identity>' -ForEach @(
    @{ PendingObservation=$true; Identity='different'; ExpectedState='Conflict' }
    @{ PendingObservation=$true; Identity='unavailable'; ExpectedState='Unknown' }
    @{ PendingObservation=$true; Identity='verified'; ExpectedState='Unknown' }
  ) {
    $global:MaesterReversionOfflineRepo.remoteUrl = 'https://dev.azure.com/fixture/Fixture%20Project/_git/Fixture%20Repo'
    if ($Identity -eq 'different') { $global:MaesterReversionOfflineOrg = '55555555-5555-4555-8555-555555555555' }
    if ($Identity -eq 'unavailable') { Mock Invoke-RestMethod { throw 'transport unavailable' } }
    Mock Get-ObservedPublicationRef -ModuleName Maester-AdoPublicationReversion {
      if ($Remote -cne 'https://dev.azure.com/fixture/33333333-3333-4333-8333-333333333333/_git/44444444-4444-4444-8444-444444444444') { throw 'Unexpected target.' }
      'c' * 40
    }
    Mock Invoke-ReversionGit -ModuleName Maester-AdoPublicationReversion {
      if ($Arguments[0] -eq 'fetch') { throw 'No network allowed.' }
    }
    { & $entry @params -Apply -ReconcilePublication } | Should -Throw
    $result = & $entry @params -ReconcilePublication
    $result.state | Should -BeExactly $ExpectedState
    $result.journalState | Should -BeExactly 'pending'
    if ($Identity -eq 'verified') { $result.observedTip | Should -BeExactly ('c' * 40) }
    else { Should -Invoke Get-ObservedPublicationRef -ModuleName Maester-AdoPublicationReversion -Times 0 -Exactly }
    Should -Invoke Invoke-MaesterAdoPublicationReversion -Times 0 -Exactly
  }

  It 'canonicalizes the provider username while keeping the exact verified repository path' -ForEach @(
    @{ Decoration = 'FiXtUrE@' }
    @{ Decoration = '' }
  ) {
    $global:MaesterReversionOfflineRepo.remoteUrl = "https://${Decoration}dev.azure.com/fixture/Fixture%20Project/_git/Fixture%20Repo"
    & $entry @params | Should -BeExactly 'https://dev.azure.com/fixture/33333333-3333-4333-8333-333333333333/_git/44444444-4444-4444-8444-444444444444'
    Should -Invoke Invoke-RestMethod -Times 4 -Exactly
    Should -Invoke Get-AzCliSubscriptionContext -Times 1 -Exactly
  }

  It 'rejects <Url> before doing Git transport' -ForEach @(
    @{ Url = 'https://fixture:password@dev.azure.com/fixture/Fixture%20Project/_git/Fixture%20Repo' }
    @{ Url = 'https://different@dev.azure.com/fixture/Fixture%20Project/_git/Fixture%20Repo' }
    @{ Url = 'https://fixture@foreign.invalid/fixture/Fixture%20Project/_git/Fixture%20Repo' }
    @{ Url = 'https://fixture@dev.azure.com/other/Fixture%20Project/_git/Fixture%20Repo' }
    @{ Url = 'https://fixture@dev.azure.com/fixture/Fixture%20Project/_git/other' }
    @{ Url = 'https://fixture@dev.azure.com/fixture/Fixture%20Project/_git/Fixture%20Repo?x=1' }
    @{ Url = 'https://fixture@dev.azure.com/fixture/Fixture%20Project/_git/Fixture%20Repo#jump' }
    @{ Url = 'https://fixture@dev.azure.com/fixture/Fixture%20Project/_git/%2E%2E%2Fother' }
  ) {
    $global:MaesterReversionOfflineRepo.remoteUrl = $Url
    { & $entry @params } | Should -Throw '*approved HTTPS Git URL*'
    Should -Invoke Invoke-MaesterAdoPublicationReversion -Times 0 -Exactly
  }

  It 'rejects a lookalike repository URL when its GUID response does not match' {
    $global:MaesterReversionOfflineRepo.remoteUrl = 'https://fixture@dev.azure.com/fixture/Fixture%20Project/_git/Fixture%20Repo'
    $global:MaesterReversionOfflineRepo.id = '55555555-5555-4555-8555-555555555555'
    { & $entry @params } | Should -Throw '*different organization, project or repository*'
    Should -Invoke Invoke-MaesterAdoPublicationReversion -Times 0 -Exactly
  }
}
