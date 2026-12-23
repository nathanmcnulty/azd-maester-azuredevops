Describe 'Actual setup and pipeline target control flow (offline)' {
  BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    $script:setupPath = Join-Path $root 'scripts/Setup-PostDeploy.ps1'
    $script:pipelinePath = Join-Path $root 'scripts/Invoke-PipelineValidation.ps1'
    Import-Module (Join-Path $root 'scripts/vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -Force
    # Execute the unchanged production authentication/guard region through the
    # first deployment lookup. Authentication and discovery commands are stubs.
    $ast = [Management.Automation.Language.Parser]::ParseFile($script:setupPath, [ref]$null, [ref]$null)
    $statements = @($ast.EndBlock.Statements)
    # Match by the diagnostic rather than relying on line offsets.
    $first = $statements | Where-Object { $_.Extent.Text -like '*TenantId is required to validate the intended setup target*' } | Select-Object -First 1
    $last = $statements | Where-Object { $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -ceq '$deploymentValues' } | Select-Object -First 1
    $selected = $statements | Where-Object { $_.Extent.StartOffset -ge $first.Extent.StartOffset -and $_.Extent.EndOffset -le $last.Extent.EndOffset -and $_.Extent.Text -notlike ". (Join-Path*Resolve-DeploymentTargets.ps1*)" }
    $script:setupControlFlow = [scriptblock]::Create($selected.Extent.Text -join "`n")
    $exchangeCall = $ast.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Connect-ExchangeOnlineSilent'}, $true)
    $script:exchangeControlFlow = [scriptblock]::Create($exchangeCall.Extent.Text)
    function global:az {
      $global:AdoGuardFixture.Calls.Add(($args -join ' '))
      $global:LASTEXITCODE = 0
      if ($args[0] -eq 'rest') {
        ($args -join ' ') | Should -BeLike "*--subscription $($global:AdoGuardFixture.Subscription)*"
        if ($global:AdoGuardFixture.ReadFailure) { $global:LASTEXITCODE = 1; return '' }
        return ($global:AdoGuardFixture.Metadata | ConvertTo-Json -Compress)
      }
      if ($args[0] -eq 'account' -and $args[1] -eq 'get-access-token') {
        if ($global:AdoGuardFixture.NoCliToken) { $global:LASTEXITCODE = 1; return '' }
        if ('--tenant' -notin $args -and '--subscription' -notin $args) { throw 'Unscoped token tripwire.' }
        return (@{ accessToken = 'offline-token'; tenant = $global:AdoGuardFixture.Tenant; subscription = $global:AdoGuardFixture.Subscription } | ConvertTo-Json -Compress)
      }
      if (($args -join ' ') -like 'account show *--query user.name*') { return 'synthetic@example.com' }
      throw "Unexpected CLI call: $($args -join ' ')"
    }
    function global:azd {
      if (($args -join ' ') -like 'env get-values --output json*') { $global:LASTEXITCODE = 0; return '{"AZURE_ENV_NAME":"offline"}' }
      throw 'Unexpected azd write tripwire.'
    }
    function Invoke-OfflineSetup {
      param($SubscriptionId, $TenantId)
      & $script:setupPath -SubscriptionId $SubscriptionId -TenantId $TenantId -EnvironmentName offline -ResourceGroupName rg-offline -AdoOrganization org -AdoProject project -AdoRepositoryName repo -AdoPipelineName pipeline -AdoServiceConnectionName connection
    }
    function Get-AzContext { $global:AdoGuardFixture.Context }
    function Connect-AzAccount { param($Subscription, $Tenant, $AccessToken, $AccountId, [switch]$SkipContextPopulation) $global:AdoGuardFixture.AuthCalls++ }
    function Get-AzAccessToken { param($ResourceUrl, $TenantId) $global:AdoGuardFixture.AzTokens++; $global:AdoGuardFixture.AzTokenTenant=$TenantId; [pscustomobject]@{Token='offline-token'} }
    function Get-MaesterDeploymentValues { param($EnvironmentName, $SubscriptionId, $ResourceGroupName) $global:AdoGuardFixture.Discoveries++; @{} }
    function Connect-ADOPS { param($Organization, $OAuthToken, [switch]$SkipVerification) $global:AdoGuardFixture.AdoConnections++ }
    function Get-ADOPSPipeline { param($Project,$Name,$Organization) [pscustomobject]@{id=7} }
    function Start-ADOPSPipeline { param($Project,$Name,$Branch,$Organization) $global:AdoGuardFixture.Builds++; [pscustomobject]@{id=9;state='completed';result='succeeded'} }
    function Invoke-ADOPSRestMethod {
      param($Method,$Uri,$Body)
      if ($Uri -like '*/build/definitions/7?*') { return $global:AdoGuardFixture.Definition }
      if ($Method -eq 'POST') {
        $global:AdoGuardFixture.Builds++
        $global:AdoGuardFixture.QueueUri = $Uri
        $global:AdoGuardFixture.QueueBody = $Body
        if ($global:AdoGuardFixture.QueueResponse) { return $global:AdoGuardFixture.QueueResponse }
        return [pscustomobject]@{ id=9; state='completed'; result='succeeded' }
      }
      $global:AdoGuardFixture.PollUri = $Uri
      [pscustomobject]@{state='completed';result=$global:AdoGuardFixture.Result}
    }
    function global:Connect-ExchangeOnline { param($AccessToken,$ShowBanner,$Organization) $global:AdoGuardFixture.ExchangeConnections++ }
    function Invoke-RestMethod { throw 'External HTTP tripwire.' }
    Import-Module (Join-Path $root 'scripts/PipelineValidation.Core.psm1') -Force
    Mock Test-ModuleAvailable { $true }
    Mock Import-Module {}
  }
  BeforeEach {
    $SubscriptionId = '11111111-1111-4111-8111-111111111111'
    $TenantId = '22222222-2222-4222-8222-222222222222'
    $EnvironmentName = 'offline'; $ResourceGroupName = 'rg-offline'
    $global:AdoGuardFixture = @{
      Subscription=$SubscriptionId; Tenant=$TenantId; ReadFailure=$false; NoCliToken=$false
      Calls=[Collections.Generic.List[string]]::new(); AuthCalls=0; Discoveries=0; Builds=0; AdoConnections=0; AzTokens=0; ExchangeConnections=0; Result='succeeded'
      QueueResponse=$null; PollUri=$null
      Metadata=@{id="/subscriptions/$SubscriptionId";subscriptionId=$SubscriptionId;tenantId=$TenantId;displayName='Selected';state='Enabled'}
      Context=[pscustomobject]@{Subscription=[pscustomobject]@{Id=$SubscriptionId;Name='Selected'};Tenant=[pscustomobject]@{Id=$TenantId}}
    }
  }
  AfterAll {
    Remove-Item function:az, function:azd, function:Connect-ExchangeOnline -ErrorAction SilentlyContinue
    Remove-Variable AdoGuardFixture -Scope Global -ErrorAction SilentlyContinue
  }
  It 'blocks <entrypoint> before any downstream activity for <case>' -ForEach @(
    foreach ($entrypoint in 'setup','pipeline') {
      foreach ($case in 'wrong tenant','wrong subscription','Disabled','missing state','missing tenant','read failure') {
        @{entrypoint=$entrypoint;case=$case}
      }
    }
  ) {
    switch ($case) {
      'wrong tenant' { $global:AdoGuardFixture.Metadata.tenantId='33333333-3333-4333-8333-333333333333' }
      'wrong subscription' { $global:AdoGuardFixture.Metadata.subscriptionId='33333333-3333-4333-8333-333333333333' }
      'Disabled' { $global:AdoGuardFixture.Metadata.state='Disabled' }
      'missing state' { $global:AdoGuardFixture.Metadata.Remove('state') }
      'missing tenant' { $global:AdoGuardFixture.Metadata.Remove('tenantId') }
      'read failure' { $global:AdoGuardFixture.ReadFailure=$true }
    }
    if ($entrypoint -eq 'setup') { { Invoke-OfflineSetup -SubscriptionId $SubscriptionId -TenantId $TenantId } | Should -Throw }
    else { { & $script:pipelinePath -SubscriptionId $SubscriptionId -TenantId $TenantId -AdoOrganization org -AdoProject project -PipelineName offline } | Should -Throw }
    $global:AdoGuardFixture.Calls.Count | Should -Be 1
    $global:AdoGuardFixture.Calls[0] | Should -BeLike 'rest *'
    $global:AdoGuardFixture.Discoveries | Should -Be 0
    $global:AdoGuardFixture.Builds | Should -Be 0
    $global:AdoGuardFixture.AdoConnections | Should -Be 0
    $global:AdoGuardFixture.AuthCalls | Should -Be 0
    @($global:AdoGuardFixture.Calls | Where-Object { $_ -notlike 'rest *' }).Count | Should -Be 0
  }
  It 'rejects absent configured tenant before any setup activity' {
    $TenantId = ''
    { & $script:setupControlFlow } | Should -Throw '*TenantId is required*'
    $global:AdoGuardFixture.Calls.Count | Should -Be 0
    $global:AdoGuardFixture.Discoveries | Should -Be 0
  }
  It 'rejects absent configured pipeline context before any build activity' {
    $savedTenant = $env:AZURE_TENANT_ID
    $savedSubscription = $env:AZURE_SUBSCRIPTION_ID
    try {
      $env:AZURE_TENANT_ID = ''; $env:AZURE_SUBSCRIPTION_ID = ''
      { & $script:pipelinePath -AdoOrganization org -AdoProject project -PipelineName offline } | Should -Throw '*SubscriptionId and TenantId are required*'
      $global:AdoGuardFixture.Calls.Count | Should -Be 0
      $global:AdoGuardFixture.Builds | Should -Be 0
    }
    finally { $env:AZURE_TENANT_ID = $savedTenant; $env:AZURE_SUBSCRIPTION_ID = $savedSubscription }
  }
  It 'validates setup and requests the actual Exchange helper token for the intended tenant' {
    & $script:setupControlFlow
    $global:AdoGuardFixture.Discoveries | Should -Be 1
    $exoOrganization = 'selected.onmicrosoft.com'
    & $script:exchangeControlFlow
    $global:AdoGuardFixture.ExchangeConnections | Should -Be 1
    @($global:AdoGuardFixture.Calls | Where-Object { $_ -like "*https://outlook.office365.com*--tenant $TenantId*" }).Count | Should -Be 1
  }
  It 'starts a valid selected pipeline even when the unrelated Az default differs' {
    $global:AdoGuardFixture.Context.Subscription.Id='99999999-9999-4999-8999-999999999999'
    $result = & $script:pipelinePath -SubscriptionId $SubscriptionId -TenantId $TenantId -AdoOrganization org -AdoProject project -PipelineName offline -PassThru
    $result.ValidationPassed | Should -BeTrue
    $global:AdoGuardFixture.Builds | Should -Be 1
    $global:AdoGuardFixture.AzTokens | Should -Be 0
  }
  It 'uses the verified selected Az fallback with an explicit tenant when the CLI token is unavailable' {
    $global:AdoGuardFixture.NoCliToken=$true
    $result = & $script:pipelinePath -SubscriptionId $SubscriptionId -TenantId $TenantId -AdoOrganization org -AdoProject project -PipelineName offline -PassThru
    $result.ValidationPassed | Should -BeTrue
    $global:AdoGuardFixture.AzTokens | Should -Be 1
    $global:AdoGuardFixture.AzTokenTenant | Should -Be $TenantId
    $global:AdoGuardFixture.Builds | Should -Be 1
    $global:AdoGuardFixture.AuthCalls | Should -Be 0
  }
  It 'rejects a mismatched returned Az fallback context before acquiring its token or starting a build' {
    $global:AdoGuardFixture.NoCliToken=$true
    $global:AdoGuardFixture.Context.Tenant.Id='99999999-9999-4999-8999-999999999999'
    { & $script:pipelinePath -SubscriptionId $SubscriptionId -TenantId $TenantId -AdoOrganization org -AdoProject project -PipelineName offline } | Should -Throw '*Could not acquire*'
    $global:AdoGuardFixture.Builds | Should -Be 0
    $global:AdoGuardFixture.AzTokens | Should -Be 0
  }
  It 'preserves execution failure instead of calling it successful validation' {
    $global:AdoGuardFixture.Result='canceled'
    { & $script:pipelinePath -SubscriptionId $SubscriptionId -TenantId $TenantId -AdoOrganization org -AdoProject project -PipelineName offline } | Should -Throw "*result 'canceled'*"
  }

  It 'queues the exact verified definition revision and selected branch by ID' {
    $project = '33333333-3333-4333-8333-333333333333'
    $repo = '44444444-4444-4444-8444-444444444444'
    $global:AdoGuardFixture.Definition = [pscustomobject]@{
      id = 7; name = 'offline'; revision = 3
      project = [pscustomobject]@{ id = $project }
      repository = [pscustomobject]@{ id = $repo; type = 'TfsGit'; defaultBranch = 'refs/heads/main' }
      process = [pscustomobject]@{ yamlFilename = 'azure-pipelines.yml' }
    }
    $result = & $script:pipelinePath -SubscriptionId $SubscriptionId -TenantId $TenantId -AdoOrganization org -AdoProject project -PipelineName offline -PipelineId 7 -PipelineRevision 3 -ProjectId $project -RepositoryId $repo -PipelineYamlPath '/azure-pipelines.yml' -Branch main -PassThru
    $result.ValidationPassed | Should -BeTrue
    $global:AdoGuardFixture.Builds | Should -Be 1
    $global:AdoGuardFixture.QueueUri | Should -Be "https://dev.azure.com/org/$project/_apis/pipelines/7/runs?pipelineVersion=3&api-version=7.1"
    ($global:AdoGuardFixture.QueueBody | ConvertFrom-Json).resources.repositories.self.refName | Should -Be 'refs/heads/main'
  }

  It 'does not queue a same-name definition after a <Mismatch> mismatch' -ForEach @(
    @{ Mismatch = 'repository' }
    @{ Mismatch = 'YAML path' }
    @{ Mismatch = 'ordinal YAML path' }
    @{ Mismatch = 'extra YAML separator' }
    @{ Mismatch = 'branch' }
    @{ Mismatch = 'ordinal branch' }
    @{ Mismatch = 'revision' }
  ) {
    $project = '33333333-3333-4333-8333-333333333333'
    $repo = '44444444-4444-4444-8444-444444444444'
    $global:AdoGuardFixture.Definition = [pscustomobject]@{
      id = 7; name = 'offline'; revision = 3
      project = [pscustomobject]@{ id = $project }
      repository = [pscustomobject]@{ id = $repo; type = 'TfsGit'; defaultBranch = 'refs/heads/main' }
      process = [pscustomobject]@{ yamlFilename = 'azure-pipelines.yml' }
    }
    switch ($Mismatch) {
      'repository' { $global:AdoGuardFixture.Definition.repository.id = '55555555-5555-4555-8555-555555555555' }
      'YAML path' { $global:AdoGuardFixture.Definition.process.yamlFilename = 'Azure-pipelines.yml' }
      'ordinal YAML path' { $global:AdoGuardFixture.Definition.process.yamlFilename = "azure-pipe$([char]0x00ad)lines.yml" }
      'extra YAML separator' { $global:AdoGuardFixture.Definition.process.yamlFilename = '//azure-pipelines.yml' }
      'branch' { $global:AdoGuardFixture.Definition.repository.defaultBranch = 'refs/heads/Main' }
      'ordinal branch' { $global:AdoGuardFixture.Definition.repository.defaultBranch = "refs/heads/ma$([char]0x00ad)in" }
      'revision' { $global:AdoGuardFixture.Definition.revision = 4 }
    }
    $message = if ($Mismatch -eq 'revision') { '*revision changed before queueing*' } else { '*does not match the selected project, repository, YAML path, and branch*' }
    { & $script:pipelinePath -SubscriptionId $SubscriptionId -TenantId $TenantId -AdoOrganization org -AdoProject project -PipelineName offline -PipelineId 7 -PipelineRevision 3 -ProjectId $project -RepositoryId $repo -PipelineYamlPath '/azure-pipelines.yml' } |
      Should -Throw $message
    $global:AdoGuardFixture.Builds | Should -Be 0
  }

  It 'uses ordinal definition checks, pins the approved commit and validates the queue response: <Case>' -ForEach @(
    @{ Case = 'exact' }
    @{ Case = 'ordinal path mismatch' }
    @{ Case = 'returned ref mismatch' }
    @{ Case = 'returned source mismatch' }
    @{ Case = 'returned revision mismatch' }
  ) {
    $project = '33333333-3333-4333-8333-333333333333'
    $repo = '44444444-4444-4444-8444-444444444444'
    $source = 'a' * 40
    $binding = @{ id = 7; revision = 3; name = 'offline'; projectId = $project; repositoryId = $repo; yamlPath = '/azure-pipelines.yml'; branch = 'refs/heads/main' }
    $f = $global:AdoGuardFixture
    $f.Definition = [pscustomobject]@{
      id = 7; name = 'offline'; revision = 3
      project = [pscustomobject]@{ id = $project }
      repository = [pscustomobject]@{ id = $repo; type = 'TfsGit'; defaultBranch = 'refs/heads/main' }
      process = [pscustomobject]@{ yamlFilename = 'azure-pipelines.yml' }
    }
    $f.QueueResponse = [pscustomobject]@{
      id = 9; state = 'completed'; result = 'succeeded'
      pipeline = [pscustomobject]@{ id = 7; revision = 3 }
      resources = [pscustomobject]@{ repositories = [pscustomobject]@{
        self = [pscustomobject]@{ refName = 'refs/heads/main'; version = $source }
      } }
    }
    switch ($Case) {
      'ordinal path mismatch' { $f.Definition.process.yamlFilename = "azure-pipe$([char]0x00ad)lines.yml" }
      'returned ref mismatch' { $f.QueueResponse.resources.repositories.self.refName = 'refs/heads/other' }
      'returned source mismatch' { $f.QueueResponse.resources.repositories.self.version = 'b' * 40 }
      'returned revision mismatch' { $f.QueueResponse.pipeline.revision = 4 }
    }
    $parameters = @{
      SubscriptionId = $SubscriptionId; TenantId = $TenantId; AdoOrganization = 'org'; AdoProject = 'project'
      PipelineName = 'offline'; ExpectedPipelineBinding = $binding; ExpectedSourceVersion = $source; PassThru = $true
    }
    if ($Case -eq 'ordinal path mismatch') {
      { & $script:pipelinePath @parameters } | Should -Throw '*does not match the selected project, repository, YAML path, and branch*'
      $f.Builds | Should -Be 0
      return
    }
    if ($Case -eq 'exact') {
      (& $script:pipelinePath @parameters).ValidationPassed | Should -BeTrue
      $f.PollUri | Should -Be "https://dev.azure.com/org/$project/_apis/pipelines/7/runs/9?api-version=7.1-preview.1"
    }
    else {
      { & $script:pipelinePath @parameters } | Should -Throw '*Pipeline was queued but its response*'
      $f.PollUri | Should -BeNullOrEmpty
    }
    $f.Builds | Should -Be 1
    $f.QueueUri | Should -Be "https://dev.azure.com/org/$project/_apis/pipelines/7/runs?pipelineVersion=3&api-version=7.1"
    $self = ($f.QueueBody | ConvertFrom-Json).resources.repositories.self
    $self.refName | Should -BeExactly $binding.branch
    $self.version | Should -BeExactly $source
  }

}
