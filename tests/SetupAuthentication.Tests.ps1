Describe 'Post-deployment authentication target boundary' {
  BeforeAll {
    $sourcePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Setup-PostDeploy.ps1'
    $ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$null, [ref]$null)
    $statements = @($ast.EndBlock.Statements)
    $start = $statements | Where-Object { $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -ceq '$selectedSubscription' } | Select-Object -First 1
    $end = $statements | Where-Object { $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -ceq '$deploymentValues' } | Select-Object -First 1
    # Execute the real authentication block and its first target-lookup statement.
    # Skip only the intervening helper dot-source; its command is mocked below.
    $selected = $statements | Where-Object {
      $_.Extent.StartOffset -ge $start.Extent.StartOffset -and $_.Extent.EndOffset -le $end.Extent.EndOffset -and
      -not ($_.Extent.Text -like ". (Join-Path*Resolve-DeploymentTargets.ps1*)")
    }
    $script:authBlock = [scriptblock]::Create("Set-StrictMode -Version Latest`n" + ($selected.Extent.Text -join "`n"))

    function Get-AzContext { param([string]$ErrorAction) throw 'Unmocked Az context read.' }
    function Connect-AzAccount {
      param($AccessToken, $AccountId, $Tenant, $Subscription, [switch]$SkipContextPopulation)
      throw 'Real authentication is forbidden in this fixture.'
    }
    function Get-AzCliAccessToken { param($Resource, $TenantId, $SubscriptionId) throw 'Real token acquisition is forbidden.' }
    function Get-AzCliSubscriptionContext { param($SubscriptionId, $TenantId) throw 'Unmocked CLI context read.' }
    function Get-MaesterDeploymentValues { param($EnvironmentName, $SubscriptionId, $ResourceGroupName) throw 'Real target discovery is forbidden.' }
    function az { throw 'Real CLI dispatch is forbidden.' }
  }

  BeforeEach {
    $script:subscription = '11111111-1111-1111-1111-111111111111'
    $script:tenant = '22222222-2222-2222-2222-222222222222'
    Mock Get-AzCliAccessToken { 'synthetic-arm-token' }
    Mock Connect-AzAccount {}
    Mock az { $global:LASTEXITCODE = 0; 'operator@example.com' }
    Mock Get-AzCliSubscriptionContext { $global:LASTEXITCODE = 0; [pscustomobject]@{ name = 'Selected'; id = $script:subscription; tenantId = $script:tenant } }
    Mock Get-MaesterDeploymentValues { @{} }
    $SubscriptionId = $script:subscription
    $TenantId = $script:tenant
    $EnvironmentName = 'fixture'
    $ResourceGroupName = 'rg-fixture'
  }

  It 'uses the selected CLI tenant and subscription without opening Azure PowerShell authentication' {
    & $script:authBlock
    Should -Invoke Get-AzCliSubscriptionContext -Times 1 -Exactly -ParameterFilter {
      $TenantId -eq $script:tenant -and $SubscriptionId -eq $script:subscription
    }
    Should -Invoke Get-AzCliAccessToken -Times 1 -Exactly -ParameterFilter {
      $Resource -ceq 'https://management.azure.com/' -and $TenantId -eq $script:tenant -and $SubscriptionId -eq $script:subscription
    }
    Should -Invoke Get-MaesterDeploymentValues -Times 1 -Exactly -ParameterFilter { $SubscriptionId -eq $script:subscription }
    Should -Invoke Connect-AzAccount -Times 0 -Exactly
  }

  It 'stops before target lookup when the selected CLI token is unavailable' {
    Mock Get-AzCliAccessToken { $null }
    { & $script:authBlock } | Should -Throw '*selected tenant and subscription*'
    Should -Invoke Get-MaesterDeploymentValues -Times 0 -Exactly
    Should -Invoke Connect-AzAccount -Times 0 -Exactly
  }

  It 'stops before acquiring a token if ARM does not confirm the selected binding' {
    Mock Get-AzCliSubscriptionContext { throw 'Selected subscription belongs to another tenant.' }
    { & $script:authBlock } | Should -Throw '*belongs to another tenant*'
    Should -Invoke Get-AzCliAccessToken -Times 0 -Exactly
    Should -Invoke Get-MaesterDeploymentValues -Times 0 -Exactly
  }
}
