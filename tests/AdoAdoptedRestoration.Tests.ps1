BeforeAll {
  $root = Split-Path $PSScriptRoot -Parent
  Import-Module (Join-Path $root 'scripts/vendor/Azd.MaesterHooks/Maester-OwnershipJournal.psm1')
  Import-Module (Join-Path $root 'scripts/Maester-AdoAdoptedRestoration.psm1') -Force
}

Describe 'Review of adopted Azure DevOps mutation receipts' {
  BeforeEach {
    $script:binding = @{
      environmentName='restore'; solutionName='azure-devops'
      tenantId='11111111-1111-4111-8111-111111111111'; subscriptionId='22222222-2222-4222-8222-222222222222'
      resourceGroupId='/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-restore'
      setupClientId='33333333-3333-4333-8333-333333333333'; adoOrganizationUrl='https://dev.azure.com/fixture'
      organizationId='44444444-4444-4444-8444-444444444444'; projectId='55555555-5555-4555-8555-555555555555'
    }
    $script:endpointId='66666666-6666-4666-8666-666666666666'
    $script:parameters = @{
      Key='permission'; Kind='AdoPipelineAuthorization'; Ownership='Mutation'; PlanHash=('a' * 64)
      Expected=@{organizationId=$binding.organizationId;projectId=$binding.projectId;resourceType='endpoint';resourceId=$endpointId}
      Before=@{allPipelinesAuthorized=$false;pipelineIds=@('32','7')}; After=@{allPipelinesAuthorized=$true;pipelineIds=@('7','32')}
    }
    $project = New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
    $script:session = Open-MaesterOwnershipJournal -ProjectRoot $project.FullName -Binding $binding
    $script:observation = @{
      organizationUrl=$binding.adoOrganizationUrl;organizationId=$binding.organizationId;projectId=$binding.projectId
      resourceType='endpoint';resourceId=$endpointId;state='present';values=$parameters.After;observedUtc=$null
    }
  }
  AfterEach { $session.Dispose() }

  It 'reports an exact offline <What> comparison without modifying or disclosing the receipt' -ForEach @(
    @{What='acknowledged afterstate';Reason='RecordedAfterMatchesConditionalWriteUnqualified'}
    @{What='previous state already observed';Reason='RecordedBeforeMatchesNotRestoreProof'}
    @{What='unrelated existing permission removed';Reason='ConcurrentChangeConflict'}
    @{What='target moved to another project';Reason='TargetMismatch'}
    @{What='array-valued identity';Reason='TargetMismatch'}
    @{What='no authoritative observation';Reason='ObservationUnavailableOrStale'}
    @{What='expired captured observation';Reason='ObservationUnavailableOrStale'}
    @{What='incomplete permission inventory';Reason='IncompleteProjection'}
    @{What='duplicate pipeline IDs';Reason='IncompleteProjection'}
  ) {
    $receipt = Start-MaesterOwnedOperation -Session $session @parameters
    $null = Complete-MaesterOwnedOperation -Session $session -OperationId $receipt.operationId -ExactIds @{resourceId=$endpointId}
    $now = [datetimeoffset]::UtcNow
    $observation.observedUtc = $now.ToString('o')
    switch ($What) {
      'previous state already observed' { $observation.values = @{allPipelinesAuthorized=$false;pipelineIds=@('7','32')} }
      'unrelated existing permission removed' { $observation.values = @{allPipelinesAuthorized=$true;pipelineIds=@('7')} }
      'target moved to another project' { $observation.projectId = '77777777-7777-4777-8777-777777777777' }
      'array-valued identity' { $observation.resourceId = @($endpointId) }
      'no authoritative observation' { $observation.state = 'unknown' }
      'expired captured observation' { $observation.observedUtc = $now.AddMinutes(-16).ToString('o') }
      'incomplete permission inventory' { $observation.values = @{allPipelinesAuthorized=$false} }
      'duplicate pipeline IDs' { $observation.values = @{allPipelinesAuthorized=$true;pipelineIds=@('7','7')} }
    }
    $before = (Get-FileHash $session.JournalPath).Hash
    $result = Get-MaesterAdoAdoptedRestorationReview -OwnershipSession $session -OperationId $receipt.operationId -Observation $observation -Now $now
    $result.Reason | Should -BeExactly $Reason
    $result.Status | Should -BeExactly 'Blocked'
    $result.Executable | Should -BeFalse
    ($result | ConvertTo-Json -Compress) | Should -Not -Match "$endpointId|allPipelinesAuthorized|https://"
    (Get-FileHash $session.JournalPath).Hash | Should -BeExactly $before
  }

  It 'refuses to infer rollback success or replay after a pending write' {
    $receipt = Start-MaesterOwnedOperation -Session $session @parameters
    $observation.observedUtc = [datetimeoffset]::UtcNow.ToString('o')
    (Get-MaesterAdoAdoptedRestorationReview -OwnershipSession $session -OperationId $receipt.operationId -Observation $observation).Reason |
      Should -BeExactly 'UnresolvedReceiptState'
    (Get-MaesterOwnershipJournal $session).records[0].state | Should -BeExactly 'pending'
  }

  It 'preserves an observed historical null authorization flag without making it eligible for restoration' {
    $parameters.Before.allPipelinesAuthorized = $null
    $receipt = Start-MaesterOwnedOperation -Session $session @parameters
    $null = Complete-MaesterOwnedOperation -Session $session -OperationId $receipt.operationId -ExactIds @{resourceId=$endpointId}
    $now = [datetimeoffset]::UtcNow
    $observation.observedUtc = $now.ToString('o')
    $observation.values = @{ allPipelinesAuthorized = $null; pipelineIds = @('7','32') }
    $hash = (Get-FileHash -LiteralPath $session.JournalPath).Hash

    $result = Get-MaesterAdoAdoptedRestorationReview -OwnershipSession $session -OperationId $receipt.operationId -Observation $observation -Now $now
    $result.Reason | Should -BeExactly 'IncompleteProjection'
    $result.Status | Should -BeExactly 'Blocked'
    $result.Executable | Should -BeFalse
    $savedBefore = (Get-MaesterOwnershipJournal -Session $session).records[0].before
    $savedBefore.Contains('allPipelinesAuthorized') | Should -BeTrue
    ($null -eq $savedBefore.allPipelinesAuthorized) | Should -BeTrue
    ($null -eq $observation.values.allPipelinesAuthorized) | Should -BeTrue
    (Get-FileHash -LiteralPath $session.JournalPath).Hash | Should -BeExactly $hash
  }

  It 'blocks repeating a review across terminal and new receipts for the same resource' {
    $parameters.Expected.pipelineId = '17'
    $first = Start-MaesterOwnedOperation -Session $session @parameters
    $null = Complete-MaesterOwnedOperation -Session $session -OperationId $first.operationId -ExactIds @{resourceId=$endpointId}
    $null = Set-MaesterOwnedOperationState -Session $session -OperationId $first.operationId -State deleting
    $null = Set-MaesterOwnedOperationState -Session $session -OperationId $first.operationId -State deleted
    $parameters.Key = 'later'
    $parameters.Expected.pipelineId = '18'
    $second = Start-MaesterOwnedOperation -Session $session @parameters
    $null = Complete-MaesterOwnedOperation -Session $session -OperationId $second.operationId -ExactIds @{resourceId=$endpointId}
    $observation.observedUtc = [datetimeoffset]::UtcNow.ToString('o')
    (Get-MaesterAdoAdoptedRestorationReview -OwnershipSession $session -OperationId $second.operationId -Observation $observation).Reason |
      Should -BeExactly 'UnresolvedGenerations'
  }

  It 'compares only the receipted endpoint fields and treats changed trust as drift' {
    $parameters.Key = 'binding'
    $parameters.Kind = 'AdoServiceConnectionBinding'
    $parameters.Expected.Remove('resourceType')
    $parameters.Expected.Remove('resourceId')
    $parameters.Expected.serviceConnectionId = $endpointId
    $parameters.Expected.appId = '77777777-7777-4777-8777-777777777777'
    $parameters.Expected.applicationObjectId = '88888888-8888-4888-8888-888888888888'
    $parameters.Before = @{
      appId='';scope=$binding.resourceGroupId;isDraft=$true;isReady=$true
      issuer='https://issuer.example.test';subject='sc://fixture/project/endpoint'
    }
    $parameters.After = @{} + $parameters.Before
    $parameters.After.appId = $parameters.Expected.appId
    $parameters.After.isDraft = $false
    $receipt = Start-MaesterOwnedOperation -Session $session @parameters
    $null = Complete-MaesterOwnedOperation -Session $session -OperationId $receipt.operationId -ExactIds @{serviceConnectionId=$endpointId}
    $observation.values = @{} + $parameters.After
    $observation.observedUtc = [datetimeoffset]::UtcNow.ToString('o')
    (Get-MaesterAdoAdoptedRestorationReview -OwnershipSession $session -OperationId $receipt.operationId -Observation $observation).Reason |
      Should -BeExactly 'RecordedAfterMatchesConditionalWriteUnqualified'
    $observation.values.subject = 'sc://fixture/project/unrelated'
    (Get-MaesterAdoAdoptedRestorationReview -OwnershipSession $session -OperationId $receipt.operationId -Observation $observation).Reason |
      Should -BeExactly 'ConcurrentChangeConflict'
  }

  It 'reviews complete pipeline evidence without discarding denied rows or substituting partial observations: <Case>' -ForEach @(
    @{ Case='reordered'; Reason='RecordedAfterMatchesConditionalWriteUnqualified' }
    @{ Case='before'; Reason='RecordedBeforeMatchesNotRestoreProof' }
    @{ Case='missing denied entry'; Reason='ConcurrentChangeConflict' }
    @{ Case='denied entry flipped'; Reason='ConcurrentChangeConflict' }
    @{ Case='legacy projection'; Reason='IncompleteProjection' }
    @{ Case='contradictory legacy IDs'; Reason='IncompleteProjection' }
    @{ Case='null all-pipelines'; Reason='IncompleteProjection' }
    @{ Case='duplicate pipeline'; Reason='IncompleteProjection' }
    @{ Case='non-ordinal URL'; Reason='TargetMismatch' }
  ) {
    $denied = @{ pipelineId = '19'; authorized = $false }
    $granted = @{ pipelineId = '23'; authorized = $true }
    $parameters.Before = @{ allPipelinesAuthorized = $false; pipelinePermissions = @($denied) }
    $parameters.After = @{ allPipelinesAuthorized = $false; pipelinePermissions = @($granted,$denied) }
    $receipt = Start-MaesterOwnedOperation -Session $session @parameters
    $observed = @{ allPipelinesAuthorized = $false; pipelinePermissions = @($denied,$granted) }
    $null = Complete-MaesterOwnedOperation -Session $session -OperationId $receipt.operationId -ExactIds @{resourceId=$endpointId} -After $observed
    $observation.values = $observed
    $now = [datetimeoffset]::UtcNow
    $observation.observedUtc = $now.ToString('o')
    switch ($Case) {
      'before' { $observed.pipelinePermissions = @($denied) }
      'missing denied entry' { $observed.pipelinePermissions = @($granted) }
      'denied entry flipped' { $observed.pipelinePermissions = @(@{ pipelineId = '19'; authorized = $true },$granted) }
      'legacy projection' { $observation.values = @{ allPipelinesAuthorized = $false; pipelineIds = @('23') } }
      'contradictory legacy IDs' { $observed.pipelineIds = @('19','23') }
      'null all-pipelines' { $observed.allPipelinesAuthorized = $null }
      'duplicate pipeline' { $observed.pipelinePermissions += $granted }
      'non-ordinal URL' { $observation.organizationUrl = 'https://dev.azure.com/fi' + [char]0x00ad + 'xture' }
    }
    $hash = (Get-FileHash -LiteralPath $session.JournalPath).Hash
    $result = Get-MaesterAdoAdoptedRestorationReview -OwnershipSession $session -OperationId $receipt.operationId -Observation $observation -Now $now
    $result.Reason | Should -BeExactly $Reason
    $result.Status | Should -BeExactly 'Blocked'
    $result.Executable | Should -BeFalse
    (Get-FileHash -LiteralPath $session.JournalPath).Hash | Should -BeExactly $hash
  }

  It 'reviews both project references and distinguishes incomplete, missing, or changed inventory: <Case>' -ForEach @(
    @{ Case='reordered'; Reason='RecordedAfterMatchesConditionalWriteUnqualified' }
    @{ Case='missing project'; Reason='ConcurrentChangeConflict' }
    @{ Case='changed digest'; Reason='ConcurrentChangeConflict' }
    @{ Case='missing digest'; Reason='IncompleteProjection' }
    @{ Case='duplicate project'; Reason='IncompleteProjection' }
    @{ Case='raw description'; Reason='IncompleteProjection' }
  ) {
    $parameters.Key = 'binding'
    $parameters.Kind = 'AdoServiceConnectionBinding'
    $parameters.Expected.Remove('resourceType')
    $parameters.Expected.Remove('resourceId')
    $parameters.Expected.serviceConnectionId = $endpointId
    $parameters.Expected.appId = '77777777-7777-4777-8777-777777777777'
    $parameters.Expected.applicationObjectId = '88888888-8888-4888-8888-888888888888'
    $selected = @{ projectId = $binding.projectId; projectNameSha256 = ('1' * 64); nameSha256 = ('2' * 64); descriptionSha256 = $null }
    $unrelated = @{ projectId = '99999999-9999-4999-8999-999999999999'; projectNameSha256 = ('3' * 64); nameSha256 = ('4' * 64); descriptionSha256 = ('5' * 64) }
    $parameters.Before = @{
      appId=''; scope=$binding.resourceGroupId; isDraft=$true; isReady=$true; isShared=$true
      issuer='https://issuer.example.test'; subject='sc://fixture/project/endpoint'; projectReferences=@($selected,$unrelated)
    }
    $parameters.After = @{} + $parameters.Before
    $parameters.After.appId = $parameters.Expected.appId
    $parameters.After.isDraft = $false
    $receipt = Start-MaesterOwnedOperation -Session $session @parameters
    $observed = @{} + $parameters.After
    $observed.projectReferences = @((@{} + $unrelated),(@{} + $selected))
    $null = Complete-MaesterOwnedOperation -Session $session -OperationId $receipt.operationId -ExactIds @{ serviceConnectionId = $endpointId } -After $observed
    switch ($Case) {
      'missing project' { $observed.projectReferences = @($selected) }
      'changed digest' { $observed.projectReferences[0].descriptionSha256 = '6' * 64 }
      'missing digest' { $observed.projectReferences[0].Remove('descriptionSha256') }
      'duplicate project' { $observed.projectReferences += $unrelated }
      'raw description' { $observed.projectReferences[0].descriptionSha256 = 'private-reference-description' }
    }
    $observation.values = $observed
    $now = [datetimeoffset]::UtcNow
    $observation.observedUtc = $now.ToString('o')
    $hash = (Get-FileHash -LiteralPath $session.JournalPath).Hash
    $result = Get-MaesterAdoAdoptedRestorationReview -OwnershipSession $session -OperationId $receipt.operationId -Observation $observation -Now $now
    $result.Reason | Should -BeExactly $Reason
    $result.Status | Should -BeExactly 'Blocked'
    $result.Executable | Should -BeFalse
    ($result | ConvertTo-Json) | Should -Not -Match 'private-reference-description'
    (Get-FileHash -LiteralPath $session.JournalPath).Hash | Should -BeExactly $hash
  }
}
