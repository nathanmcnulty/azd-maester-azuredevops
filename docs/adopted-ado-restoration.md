# Adopted Azure DevOps endpoint and permission restoration

This source slice for [issue #37](https://github.com/nathanmcnulty/azd-maester-azuredevops/issues/37)
builds on the exact ownership journal in [PR #39](https://github.com/nathanmcnulty/azd-maester-azuredevops/pull/39).

Bootstrap can reuse a compatible service endpoint, but an approved plan that
would rebind it now stops before any provider write unless the journal proves
the exact endpoint was created by this deployment. Setup checks every planned
repository and endpoint permission write before applying Graph or Azure
operations. It can reuse an already-authorized exact pipeline without claiming
the grant. New permission writes require both the resource and the selected
pipeline definition to be deployment-owned. Setup patches only the selected pipeline and checks the whole
permission inventory on readback, including existing denied entries.

## Review an existing adopted mutation

`Get-MaesterAdoAdoptedRestorationReview` in
`scripts/Maester-AdoAdoptedRestoration.psm1` compares a validated receipt in an
existing locked ownership session with a supplied synthetic or captured
observation. The command never reads a provider, changes journal state, emits
provider values, or constructs a rollback request. Supply the exact operation
ID and an observation with `organizationUrl`, `organizationId`, `projectId`,
`resourceType`, `resourceId`, `state`, `observedUtc` (UTC round-trip format)
and `values`. The observation must be from the last 15 minutes and no older
than the receipt checkpoint.

- **Endpoint binding values** are app ID, scope, draft and readiness flags,
  issuer, and subject. For complete receipts, also supply Boolean `isShared`
  and `projectReferences` with each exact project ID and the canonical nullable
  SHA-256 fields for project name, endpoint name and description. Keep raw
  reference text and authentication payloads out of the observation.
- **Permission values** are Boolean `allPipelinesAuthorized` and
  `pipelinePermissions` with every exact numeric definition ID as a string
  and its Boolean authorization, including denied entries. Legacy receipts
  compare their authorized-ID projection only. A legacy projection is
  incomplete when reviewing a complete receipt.
- A match to the original projection records that the supplied observation is
  at the recorded before state. It is not evidence that a restore was performed.
- A match to the acknowledged afterstate keeps the operation blocked on
  qualified conditional-write support. A changed projection, uncertain state,
  incomplete inventory, or overlapping operation remains blocked. Original
  receipts stay byte-identical in every case.

## Remaining dependencies

For permitted mutations to owned resources, setup captures the paired inventory
before dispatch. Setup stops if it cannot preserve project-reference metadata and
rechecks the exact endpoint snapshot immediately before the binding write.
Permission inventories must identify the exact requested resource. Setup accepts
only HTTP 200 with one JSON object and no duplicate members, error envelope,
or continuation marker, including a null body marker or empty continuation header.
An omitted or null all-pipelines authorization remains incomplete.
The vendor journal acknowledges the operation only after an
independent, exact readback matches the planned afterstate. An interrupted or
contradictory readback leaves a blocking pending or conflict receipt. These
projections support offline review. A future restoration action must bind the
original consent and the exact selected project, endpoint/resource, provider
revision, and acknowledged values. A new generation must append a distinct
intent and reference the terminal predecessor. Pending or contradictory writes
must remain inspectable and block replays, including when the provider may have
applied only part of a restore. No generation or restoration executor is enabled
by this feature. The normal down hook still blocks on an independent shared
mutation.

The documented endpoint PUT and pipeline-permission PATCH contracts do not
provide a documented version precondition for those writes. Another GET before
the write cannot protect a concurrent edit. Do not enable an executor until
provider-enforced comparison is qualified for both routes and the project
reference changes, independently reviewed, and exercised with exact native
targets, approved restoration, and retained before/after and failure evidence.
[Endpoint update](https://learn.microsoft.com/en-us/rest/api/azure/devops/serviceendpoint/endpoints/update-service-endpoint?view=azure-devops-rest-7.1)
· [Pipeline permission update](https://learn.microsoft.com/en-us/rest/api/azure/devops/approvalsandchecks/pipeline-permissions/update-pipeline-permisions-for-resource?view=azure-devops-rest-7.1)
