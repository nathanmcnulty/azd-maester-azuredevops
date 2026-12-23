Describe 'Maester assessment profile selection' {
  BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../scripts/vendor/Azd.MaesterHooks/Maester-UpWizard.psm1') -Force
  }
  AfterAll { Remove-Module Maester-UpWizard -Force -ErrorAction SilentlyContinue }

  It 'keeps the locked 2.2 profile <stored> as <expected> with interactive=<interactive>' -ForEach @(
    @{ stored = ''; expected = 'Extended'; interactive = $false }
    @{ stored = 'Minimal'; expected = 'Minimal'; interactive = $false }
    @{ stored = 'Extended'; expected = 'Extended'; interactive = $false }
    @{ stored = 'Minimal'; expected = 'Minimal'; interactive = $true }
    @{ stored = 'Extended'; expected = 'Extended'; interactive = $true }
  ) {
    InModuleScope Maester-UpWizard -Parameters @{ stored = $stored; expected = $expected; interactive = $interactive } {
      Mock Test-InteractiveWizard { $interactive }
      Mock Get-AzdEnvironmentValues { @{
        AZURE_ENV_NAME = 'offline'; PERMISSION_PROFILE = $stored
        INCLUDE_WEB_APP = 'false'; INCLUDE_EXCHANGE = 'false'; INCLUDE_TEAMS = 'false'; INCLUDE_AZURE = 'false'
        AZDO_ORGANIZATION = 'org'; AZDO_PROJECT = 'project'; AZDO_REPOSITORY = 'repo'
        MAESTER_SETUP_CLIENT_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; MAESTER_SETUP_ACCOUNT = 'admin@example.com'
      } }
      Mock Read-Host { 'n' }
      Mock Set-AzdEnvValueStrict {}
      Invoke-MaesterUpWizard -SolutionName azure-devops -EnvironmentName offline -MaesterVersion '2.2.0' -SubscriptionId '11111111-1111-4111-8111-111111111111'
      Should -Invoke Get-AzdEnvironmentValues -Times 2 -Exactly -ParameterFilter { $EnvironmentName -ceq 'offline' -and $RequireExactJson }
      Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like '*full assessment*' }
      Should -Invoke Set-AzdEnvValueStrict -Times 1 -Exactly -ParameterFilter { $Name -ceq 'PERMISSION_PROFILE' -and $Value -ceq $expected }
      Should -Invoke Set-AzdEnvValueStrict -Times 1 -Exactly -ParameterFilter { $Name -ceq 'INCLUDE_REPORT_SETTINGS_WRITE' -and $Value -ceq 'false' }
      Should -Invoke Set-AzdEnvValueStrict -Times 1 -Exactly -ParameterFilter { $Name -ceq 'INCLUDE_MAIL_SEND' -and $Value -ceq 'false' }
    }
  }

  It 'rejects <name> before writing the selected configuration' -ForEach @(
    @{ name = 'Full'; value = 'Full' }
    @{ name = 'an array'; value = @('Minimal') }
    @{ name = 'a case variant'; value = 'minimal' }
  ) {
    InModuleScope Maester-UpWizard -Parameters @{ value = $value } {
      Mock Test-InteractiveWizard { $false }
      Mock Get-AzdEnvironmentValues { @{ AZURE_ENV_NAME = 'offline'; PERMISSION_PROFILE = $value } }
      Mock Set-AzdEnvValueStrict {}
      { Invoke-MaesterUpWizard -SolutionName azure-devops -EnvironmentName offline -MaesterVersion '2.2.0' -SubscriptionId '11111111-1111-4111-8111-111111111111' } | Should -Throw '*requires permission profile Minimal or Extended*'
      Should -Invoke Set-AzdEnvValueStrict -Times 0 -Exactly
    }
  }

  It 'rejects missing or default setup-client identity before persistence' -ForEach @(
    @{ client = ''; account = 'admin@example.com' },
    @{ client = '14d82eec-204b-4c2f-b7e8-296a70dab67e'; account = 'admin@example.com' },
    @{ client = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; account = '' }
  ) {
    InModuleScope Maester-UpWizard -Parameters @{ client = $client; account = $account } {
      Mock Test-InteractiveWizard { $false }
      Mock Get-AzdEnvironmentValues { @{ AZDO_ORGANIZATION = 'org'; AZDO_PROJECT = 'project'; AZDO_REPOSITORY = 'repo'; MAESTER_SETUP_CLIENT_ID = $client; MAESTER_SETUP_ACCOUNT = $account } }
      Mock Set-AzdEnvValueStrict {}
      { Invoke-MaesterUpWizard -SolutionName azure-devops -SubscriptionId '11111111-1111-4111-8111-111111111111' } | Should -Throw
      Should -Invoke Set-AzdEnvValueStrict -Times 0
    }
  }
}
