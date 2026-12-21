BeforeAll {
  $root = Split-Path $PSScriptRoot -Parent
  Import-Module (Join-Path $root 'scripts/Maester-AdoBootstrap.psm1') -Force
}

Describe 'Staged Azure DevOps pipeline selection uses exact ordinal binding' {
  BeforeEach {
    $project = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
    $repo = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
    $identity = @{ snapshot = @{
      root = "https://dev.azure.com/offline/$project/_apis"
      project = @{ id = $project }
      repository = @{ id = $repo; defaultBranch = 'refs/heads/main' }
    } }
    $configuration = @{ pipelineName = 'offline'; branch = 'main'; yamlPath = 'azure-pipelines.yml' }
    $parameters = @{ TenantId = '11111111-1111-4111-8111-111111111111' }
    $global:AdoOrdinalBindingFixture = @{
      Definition = @{
        id = 12; revision = 7; name = 'offline'; project = @{ id = $project }
        process = @{ yamlFilename = '/azure-pipelines.yml' }
        repository = @{ id = $repo; type = 'TfsGit'; defaultBranch = 'refs/heads/main' }
      }
      Ref = @{ name = 'refs/heads/main'; objectId = 'a' * 40 }
    }
    Mock Get-MaesterAdoCollection -ModuleName Maester-AdoBootstrap {
      if ($Uri -like '*/build/definitions?*') { return @{ id = 12 } }
      if ($Uri -like '*/refs?*') { return $global:AdoOrdinalBindingFixture.Ref }
      throw "Unexpected collection: $Uri"
    }
    Mock Invoke-AdoRestMethod -ModuleName Maester-AdoBootstrap {
      if ($Uri -notlike '*/build/definitions/12?*' -or $Method -ne 'GET') { throw "Unexpected ADO request: $Method $Uri" }
      [pscustomobject]@{ StatusCode = 200; Content = ($global:AdoOrdinalBindingFixture.Definition | ConvertTo-Json -Depth 10 -Compress) }
    }
  }

  AfterEach { Remove-Variable AdoOrdinalBindingFixture -Scope Global }

  It 'accepts the exact ordinal path and selected immutable ref' {
    $result = Get-MaesterAdoPipelineInventory -Identity $identity -Configuration $configuration -Parameters $parameters
    $result.pipeline.id | Should -Be 12
    $result.branchObjectId | Should -BeExactly ('a' * 40)
  }

  It 'rejects malformed or ordinal-lookalike definition and ref values: <case>' -ForEach @(
    @{ case = 'name' }, @{ case = 'YAML' }, @{ case = 'extra separator' }, @{ case = 'repo type' }, @{ case = 'default branch' }, @{ case = 'ref' }
  ) {
    $fixture = $global:AdoOrdinalBindingFixture
    $softHyphen = [char]0x00ad
    switch ($case) {
      'name' { $fixture.Definition.name = "off${softHyphen}line" }
      'YAML' { $fixture.Definition.process.yamlFilename = "/azure-pipe${softHyphen}lines.yml" }
      'extra separator' { $fixture.Definition.process.yamlFilename = '//azure-pipelines.yml' }
      'repo type' { $fixture.Definition.repository.type = 'GitHub' }
      'default branch' { $fixture.Definition.repository.defaultBranch = "refs/heads/ma${softHyphen}in" }
      'ref' { $fixture.Ref.name = "refs/heads/ma${softHyphen}in" }
    }
    $diagnostic = if ($case -eq 'ref') { '*selected branch is absent*' } else { '*does not match the exact selected*' }
    { Get-MaesterAdoPipelineInventory -Identity $identity -Configuration $configuration -Parameters $parameters } | Should -Throw $diagnostic
  }
}
