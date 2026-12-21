Describe 'Azure DevOps postprovision repository selection' {
  BeforeAll {
    $path = Join-Path $PSScriptRoot '../scripts/Setup-PostDeploy.ps1'
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
    $parseErrors | Should -BeNullOrEmpty
    foreach ($name in 'Get-OptionalPropertyValue','Get-AdoNamedResource','Get-AdoPipelineDefinition','Grant-AdoSelectedPipelineAccess') {
      $definition = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
      }, $false)
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    Import-Module (Join-Path $PSScriptRoot '../scripts/PipelineValidation.Core.psm1') -Force
    $statements = @($ast.EndBlock.Statements)
    $start = $statements | Where-Object { $_.Extent.Text.StartsWith('$projectId = ') } | Select-Object -First 1
    $finish = $statements | Where-Object { $_.Extent.Text -match "Write-Host `"Creating Entra application registration" } | Select-Object -First 1
    $start | Should -Not -BeNullOrEmpty
    $finish | Should -Not -BeNullOrEmpty
    $setupRegion = [scriptblock]::Create(($statements | Where-Object {
      $_.Extent.StartOffset -ge $start.Extent.StartOffset -and $_.Extent.StartOffset -lt $finish.Extent.StartOffset
    }).Extent.Text -join [Environment]::NewLine)

    $receiptWrites = @($statements | Where-Object { $_.Extent.Text -like 'Set-MaesterAzdEnvValue*' })
    $firstWrite = $receiptWrites | Where-Object { $_.Extent.Text -like "*'AZDO_PIPELINE_CREATED' -Value 'false'*" } | Select-Object -First 1
    $lastWrite = $receiptWrites | Where-Object { $_.Extent.Text -like "*'AZDO_PIPELINE_CREATED' -Value `$pipelineCreated*" } | Select-Object -First 1
    $pipelineReceiptRegion = [scriptblock]::Create(($receiptWrites | Where-Object {
      $_.Extent.StartOffset -ge $firstWrite.Extent.StartOffset -and $_.Extent.EndOffset -le $lastWrite.Extent.EndOffset
    }).Extent.Text -join [Environment]::NewLine)
    $retainedReceipt = $statements | Where-Object { $_.Extent.Text.StartsWith('if (-not $pipelineCreated)') }
    $pipelineOwnershipRegion = [scriptblock]::Create($retainedReceipt.Extent.Text)

    function Get-EnvValue { param($Lines, $Name) $Lines[$Name] }
    function Assert-GraphAccess { param($TenantId, $Scopes) throw 'Unexpected Graph preflight.' }
    function Invoke-AdoRestMethod { param($Method, $Uri, $TenantId, $Payload) throw 'Unexpected Azure DevOps REST request.' }
    function New-ADOPSRepository { param($Name, $Project, $Organization) throw 'Unexpected repository creation.' }
    function Get-ADOPSServiceConnection {
      [CmdletBinding()] param($Project, $Name, $Organization, [switch]$IncludeFailed)
      throw 'Unexpected service connection read.'
    }
    function New-ADOPSServiceConnection { throw 'Unexpected service connection creation.' }
    function Set-MaesterAzdEnvValue { param($EnvironmentName, $Name, $Value) throw 'Unexpected receipt write.' }
    function Invoke-MgGraphRequest { param($Method, $Uri) throw 'Unexpected Entra lookup.' }
  }

  BeforeEach {
    $AdoOrganization = 'fixture-organization'
    $AdoProject = 'fixture-project'
    $AdoRepositoryName = 'explicit-repo'
    $AdoPipelineName = 'explicit-pipeline'
    $PipelineYamlPath = '/azure-pipelines.yml'
    $DefaultBranch = 'main'
    $AdoServiceConnectionName = 'fixture-connection'
    $TenantId = 'fixture-tenant'
    $SubscriptionId = 'fixture-subscription'
    $EnvironmentName = 'fixture'
    $ResourceGroupName = 'fixture-group'
    $projectInfo = [pscustomobject]@{ id = 'fixed-project' }
    $CreateRepositoryIfMissing = $true
    $envLines = @{}
    $script:providerRepo = [pscustomobject]@{
      id = 'explicit-id'
      name = 'explicit-repo'
      project = [pscustomobject]@{ id = 'fixed-project' }
      remoteUrl = 'https://example.invalid/explicit-repo'
    }
    Mock Assert-GraphAccess {}
    $script:repositoryInventory = @($script:providerRepo)
    $script:pipelineInventory = @()
    Mock Invoke-AdoRestMethod {
      $entries = if ($Uri -like '*/git/repositories?*') { $script:repositoryInventory } else { $script:pipelineInventory }
      [pscustomobject]@{ StatusCode = 200; ContinuationToken = ''; Content = (@{ count = $entries.Count; value = @($entries) } | ConvertTo-Json -Depth 6) }
    }
    Mock New-ADOPSRepository { $script:providerRepo }
    Mock New-ADOPSServiceConnection { throw 'Unexpected service connection creation.' }
    Mock Set-MaesterAzdEnvValue {}
    Mock Get-ADOPSServiceConnection {
      [pscustomobject]@{
        id = 'fixture-connection-id'
        authorization = [pscustomobject]@{
          parameters = [pscustomobject]@{
            workloadIdentityFederationIssuer = 'https://example.invalid/issuer'
            workloadIdentityFederationSubject = 'fixture-subject'
          }
        }
      }
    }
    Mock Invoke-MgGraphRequest { throw 'Synthetic Entra lookup failure.' }
  }

  It 'reuses only the explicit repository in the selected project' {
    { & $setupRegion } | Should -Throw '*Could not look up the Entra application*'
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 1 -ParameterFilter { $Method -eq 'GET' -and $Uri -like '*/git/repositories?*' }
    Should -Invoke New-ADOPSRepository -Exactly -Times 0
    Should -Invoke Set-MaesterAzdEnvValue -Exactly -Times 1 -ParameterFilter { $Name -eq 'AZDO_REPOSITORY_ID' -and $Value -eq 'explicit-id' }
  }

  It 'creates the requested name when absent and does not search for another empty repository' {
    $script:repositoryInventory = @([pscustomobject]@{ name = 'unrelated-empty'; id = 'other-id' })
    { & $setupRegion } | Should -Throw '*Could not look up the Entra application*'
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 1 -ParameterFilter { $Method -eq 'GET' -and $Uri -like '*/git/repositories?*' }
    Should -Invoke New-ADOPSRepository -Exactly -Times 1 -ParameterFilter { $Name -eq 'explicit-repo' }
    Should -Invoke Set-MaesterAzdEnvValue -Exactly -Times 1 -ParameterFilter { $Name -eq 'AZDO_REPOSITORY_CREATED' -and $Value -eq 'true' }
  }

  It 'rejects a provider response with a mismatched <Field> before changing permissions' -ForEach @(
    @{ Field = 'repository name' }
    @{ Field = 'project' }
  ) {
    if ($Field -eq 'project') { $script:providerRepo.project.id = 'different-project' }
    else {
      $script:repositoryInventory = @()
      $script:providerRepo.name = 'different-empty-repository'
    }

    { & $setupRegion } | Should -Throw '*outside the selected project and repository name*'
    Should -Invoke Get-ADOPSServiceConnection -Exactly -Times 0
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 0 -ParameterFilter { $Method -ne 'GET' }
  }

  It 'leaves preexisting pipeline access intact if the Entra lookup fails' {
    { & $setupRegion } | Should -Throw '*Could not look up the Entra application*'
    Should -Invoke Assert-GraphAccess -Exactly -Times 1 -ParameterFilter { $TenantId -eq 'fixture-tenant' }
    Should -Invoke Invoke-MgGraphRequest -Exactly -Times 1 -ParameterFilter { $Method -eq 'GET' -and $Uri -like '*/applications?*' }
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 0 -ParameterFilter { $Method -ne 'GET' }
  }

  It 'does not create a repository on an ambiguous or denied inventory read: <Status>' -ForEach @(
    @{ Status = 403 }
    @{ Status = 404 }
  ) {
    Mock Invoke-AdoRestMethod {
      [pscustomobject]@{ StatusCode = $Status; ContinuationToken = ''; Content = '{"message":"Missing or not authorized"}' }
    } -ParameterFilter { $Uri -like '*/git/repositories?*' }

    { & $setupRegion } | Should -Throw '*could not confirm*complete project inventory*'
    Should -Invoke New-ADOPSRepository -Exactly -Times 0
    Should -Invoke New-ADOPSServiceConnection -Exactly -Times 0
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 0 -ParameterFilter { $Method -ne 'GET' }
  }

  It 'does not create from a partial successful inventory' {
    Mock Invoke-AdoRestMethod {
      [pscustomobject]@{ StatusCode = 200; ContinuationToken = 'additional-page'; Content = '{"count":0,"value":[]}' }
    } -ParameterFilter { $Uri -like '*/git/repositories?*' }

    { & $setupRegion } | Should -Throw '*could not confirm*complete project inventory*'
    Should -Invoke New-ADOPSRepository -Exactly -Times 0
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 0 -ParameterFilter { $Method -ne 'GET' }
  }

  It 'rejects a same-name definition pointing to another repository, before Graph or authorization' {
    $script:pipelineInventory = @([pscustomobject]@{ id = 15; name = 'explicit-pipeline' })
    Mock Invoke-AdoRestMethod {
      [pscustomobject]@{
        StatusCode = 200
        Content = '{"id":15,"revision":2,"name":"explicit-pipeline","project":{"id":"fixed-project"},"repository":{"id":"foreign-repo","type":"TfsGit"},"process":{"yamlFilename":"/azure-pipelines.yml"}}'
      }
    } -ParameterFilter { $Uri -like '*/build/definitions/15?*' }

    { & $setupRegion } | Should -Throw '*does not match the selected project, repository, YAML path, and branch*'
    Should -Invoke Assert-GraphAccess -Exactly -Times 0
    Should -Invoke New-ADOPSRepository -Exactly -Times 0
    Should -Invoke Get-ADOPSServiceConnection -Exactly -Times 0
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 0 -ParameterFilter { $Method -ne 'GET' }
  }

  It 'grants only the exact owned definition and verifies an existing enabled grant stays intact' {
    $script:granted = $false
    Mock Invoke-AdoRestMethod {
      $grants = @(@{ id = 5; authorized = $true })
      if ($script:granted) { $grants += @{ id = 15; authorized = $true } }
      [pscustomobject]@{ StatusCode = 200; Content = (@{ resource = @{ id = 'project.repo'; type = 'repository' }; pipelines = $grants } | ConvertTo-Json -Depth 5) }
    } -ParameterFilter { $Method -eq 'GET' }
    Mock Invoke-AdoRestMethod {
      $request = $Payload | ConvertFrom-Json -AsHashtable
      $request.Keys | Should -Be @('pipelines')
      $request.pipelines.Count | Should -Be 1
      $request.pipelines[0].id | Should -Be 15
      $request.pipelines[0].authorized | Should -BeTrue
      $script:granted = $true
      [pscustomobject]@{ StatusCode = 200 }
    } -ParameterFilter { $Method -eq 'PATCH' }

    Grant-AdoSelectedPipelineAccess -AdoBase 'https://example.invalid' -ResourceType repository -ResourceId 'project.repo' -PipelineId 15 -PipelineCreated $true -TenantId fixture
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 2 -ParameterFilter { $Method -eq 'GET' }
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 1 -ParameterFilter { $Method -eq 'PATCH' -and $Uri -like '*/repository/project.repo?*' }
  }

  It 'does not grant unapproved access to an adopted pipeline' {
    Mock Invoke-AdoRestMethod {
      [pscustomobject]@{ StatusCode = 200; Content = '{"resource":{"id":"project.repo","type":"repository"},"pipelines":[{"id":5,"authorized":true}]}' }
    } -ParameterFilter { $Method -eq 'GET' }

    { Grant-AdoSelectedPipelineAccess -AdoBase 'https://example.invalid' -ResourceType repository -ResourceId 'project.repo' -PipelineId 15 -PipelineCreated $false -TenantId fixture } |
      Should -Throw '*Existing pipeline 15 has no authorized access*'
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 0 -ParameterFilter { $Method -ne 'GET' }
  }


  It 'preserves an existing exact grant for an adopted pipeline without broadening access' {
    Mock Invoke-AdoRestMethod {
      [pscustomobject]@{ StatusCode = 200; Content = '{"resource":{"id":"project.repo","type":"repository"},"pipelines":[{"id":5,"authorized":true},{"id":15,"authorized":true}]}' }
    } -ParameterFilter { $Method -eq 'GET' }

    Grant-AdoSelectedPipelineAccess -AdoBase 'https://example.invalid' -ResourceType repository -ResourceId 'project.repo' -PipelineId 15 -PipelineCreated $false -TenantId fixture
    Should -Invoke Invoke-AdoRestMethod -Exactly -Times 0 -ParameterFilter { $Method -ne 'GET' }
  }

  It 'retains existing pipeline deletion authority only for an ordinal receipt match (<Field>)' -ForEach @(
    @{Field=$null; Owned=$true}
    @{Field='AZDO_PIPELINE_CREATED'; Owned=$false}
    @{Field='AZDO_PIPELINE_BRANCH'; Owned=$false}
    @{Field='AZDO_PIPELINE_YAML_PATH'; Owned=$false}
  ) {
    $projectId = '33333333-3333-4333-8333-333333333333'
    $repositoryId = '44444444-4444-4444-8444-444444444444'
    $definition = [pscustomobject]@{ id = 15 }
    $expectedYamlPath = '/azure-pipelines.yml'
    $expectedBranch = 'refs/heads/main'
    $definitionRevision = '9'
    $envLines = @{
      AZDO_PIPELINE_CREATED='true'; AZDO_ORGANIZATION=$AdoOrganization; AZDO_PROJECT=$AdoProject
      AZDO_PROJECT_ID=$projectId; AZDO_PIPELINE_ID='15'; AZDO_PIPELINE_REPOSITORY_ID=$repositoryId
      AZDO_PIPELINE_BRANCH=$expectedBranch; AZDO_PIPELINE_YAML_PATH=$expectedYamlPath; AZDO_PIPELINE_REVISION=$definitionRevision
    }
    if ($Field) { $envLines[$Field] = $envLines[$Field].Insert(2, [string][char]0x00ad) }
    $pipelineCreated = $false
    . $pipelineOwnershipRegion
    $pipelineCreated | Should -Be $Owned
  }

  It 'clears old deletion authority before a partial ownership receipt update' {
    $projectId = 'fixed-project'
    $repositoryId = 'selected-repo-id'
    $definition = [pscustomobject]@{ id = 15; repository = [pscustomobject]@{ defaultBranch = 'refs/heads/main' } }
    $expectedYamlPath = '/azure-pipelines.yml'
    $expectedBranch = 'refs/heads/main'
    $definitionRevision = '9'
    $pipelineCreated = $true
    $script:receipt = @{ AZDO_PIPELINE_CREATED = 'true'; AZDO_PIPELINE_REVISION = '7' }
    Mock Set-MaesterAzdEnvValue {
      if ($Name -eq 'AZDO_PIPELINE_BRANCH') { throw 'Controlled partial receipt write.' }
      $script:receipt[$Name] = $Value
    }

    { & $pipelineReceiptRegion } | Should -Throw '*Controlled partial receipt write*'
    $script:receipt.AZDO_PIPELINE_CREATED | Should -BeExactly 'false'
    $script:receipt.AZDO_PIPELINE_REVISION | Should -BeExactly '7'
  }

  It 'writes confirmed branch and revision before the final true ownership flag' {
    $projectId = 'fixed-project'
    $repositoryId = 'selected-repo-id'
    $definition = [pscustomobject]@{ id = 15; repository = [pscustomobject]@{ defaultBranch = 'refs/heads/main' } }
    $expectedYamlPath = '/azure-pipelines.yml'
    $expectedBranch = 'refs/heads/main'
    $definitionRevision = '9'
    $pipelineCreated = $true
    $script:receiptActions = [System.Collections.Generic.List[string]]::new()
    Mock Set-MaesterAzdEnvValue { $script:receiptActions.Add("$Name=$Value") }

    & $pipelineReceiptRegion
    $script:receiptActions[0] | Should -BeExactly 'AZDO_PIPELINE_CREATED=false'
    $script:receiptActions[-3] | Should -BeExactly 'AZDO_PIPELINE_BRANCH=refs/heads/main'
    $script:receiptActions[-2] | Should -BeExactly 'AZDO_PIPELINE_REVISION=9'
    $script:receiptActions[-1] | Should -BeExactly 'AZDO_PIPELINE_CREATED=true'
  }

}
