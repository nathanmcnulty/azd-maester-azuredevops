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
    param([AllowEmptyString()][string]$Before, [string]$After, [string[]]$Files, [switch]$Pending)
    $record = Start-MaesterOwnedOperation -Session $session -Key "Publication:repo:main:${After}" -Kind AdoRepositoryPublication `
      -Ownership Mutation -PlanHash ('b' * 64) -Expected @{
        organizationId = $binding.organizationId; projectId = $binding.projectId; repositoryId = $repositoryId; branch = 'refs/heads/main'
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
    Remove-Item -LiteralPath $hook -Force
    $result = Invoke-MaesterAdoPublicationReversion @arguments -Apply -ExpectedTip $published -ApprovedPlanHash $plan.planHash
    $result.state | Should -BeExactly Reverted
    (Get-MaesterOwnershipJournal $session).records[0].state | Should -BeExactly deleted
  }
}
