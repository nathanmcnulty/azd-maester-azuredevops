# Maester 3.0.0 offline qualification for Azure DevOps

Keep the deployed default at Maester **2.2.0**. This pilot runs independently
from the pipeline, generated source, setup, and production package lock.

## Reproduce locally

Use PowerShell 7.6 or newer, a fresh process for each command, and a
network-disabled environment. Stage these exact Package Gallery archives in
one local directory, using their original names:

- `Maester.3.0.0.nupkg` for the pilot, SHA-256
  `56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10`.
- `Maester.2.2.0.nupkg` for rollback, SHA-256
  `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c`.
- `Microsoft.Graph.Authentication.2.41.0.nupkg` and `Pester.6.2.0.nupkg`,
  whose hashes come from the repository lock.

Run from the repository root. Use a fresh output directory under a private
local parent. The harness retains synthetic HTML and JUnit there and emits a
JSON summary with per-test outcomes and report hashes on the success stream.
The existing package installer verifies each archive before extraction.

```powershell
pwsh -NoProfile -NonInteractive -File tests/qualification/Invoke-Maester300Pilot.ps1 -PackageDirectory ./packages -OutputDirectory ./pilot-output
pwsh -NoProfile -NonInteractive -File tests/qualification/Invoke-Maester300Pilot.ps1 -PackageDirectory ./packages -VerifyRollback
```

The built-in dry run uses only the package catalog. A separate custom-only
run exercises native checks and Pester custom tests. External packs,
telemetry, version checks, and Graph connection are disabled. Command
tripwires count unexpected authentication and transport attempts. The
fixture's Graph SDK has an empty context and the catalog's two legacy core
sentinels, MT.1068 and MT.1069, report `ServiceNotConnected`.

The mixed-discovery fixture runs a genuine policy assertion alongside a
container that fails to discover. The locked package retains the finding in
its structured result, HTML, and converted JUnit but omits the discovery
error. The pilot requires the fresh raw NUnit3 file to record the suite
failure.

## Integration dependency

Main at `74cb37751469e9bbc19d60a0cff6fb0ea79dfa5b` looks for embedded Pester
tests under the 2.2.0 module and publishes NUnit. The 3.0.0 archive has a
native catalog, a `builtin-pester` directory and optional packs. A package pin
swap alone would fail main's test discovery.

The open [PR #36](https://github.com/nathanmcnulty/azd-maester-azuredevops/pull/36)
at `ad904219e256e34fc5a809e6f337923f15670da2` owns the 2.3.0 federated
consent stack, including the administrator setup client, runtime
identity and service connection binding, JUnit, assessment evidence, and
approved drift. The pilot requires none of that stack to run. Integrate 3.0.0
only against the reviewed consent baseline once that dependency is resolved.

- Use the pinned 3.0.0 built-in plan and compare test IDs, services, pack
  selection and exclusions to the accepted 2.x coverage. Keep optional packs,
  preview, long-running and approved drift behind explicit selection and
  separately qualify any intended pack and its dependencies.
- Rework #36's 2.3.0 core path and JUnit accounting for native test identities
  and 3.0.0 XML semantics. Treat typed `Error` rows and engine or transport
  failures as run failures before producing the policy-findings marker or
  promoting reports. Test the Pester assertion versus unclassified exception
  distinction when porting the gate. The pilot applies typed classification
  only to its known custom fixture outcomes.
- Keep the runtime WIF application separate from the administrator setup
  client. Review the 3.0.0 permission and license requirements against the
  actual chosen plan. Preserve explicit approvals for runtime capabilities,
  publication, and workload configuration.

## Rollback

For this pilot, discard the synthetic outputs. It installs into a temporary
directory and neither changes generated pipeline source nor changes consent.
The rollback command verifies the main lock with the existing installer,
imports 2.2.0 alongside the pinned Graph and Pester modules, and verifies its
embedded Pester test discovery path.

For a future hosted candidate, capture the last accepted **generated pipeline
repository commit** before deployment. Restore its runner, package installer,
lock, YAML and any copied helpers together in a new rollback commit. Confirm
the pipeline points to those restored bytes and the same reviewed tenant,
client, subscription and service connection. On the current main lineage,
the expected version is 2.2.0 with the hash above and the NUnit publisher.
If #36 becomes the accepted baseline before a 3.0.0 deployment, qualify a
separate rollback to that baseline first. Its proposed pin is 2.3.0 with
SHA-256 `95f720822d04271f5e15f4665bc017111dc72e17b97e5d0525cb4ec2ff5bd0b0`
and JUnit. The pilot rollback command covers the current 2.2.0 baseline.

Under separate authorization, verify the restored run's loaded versions,
test discovery, findings classification and both publishers before promoting
its report. Preserve the last known-good report and verify its archive is
readable. Review any settings or consent granted for 3.0.0 separately with
the administrator, including which grants predated the migration.

## Manual 3.0 scope review and dispatch hold

**Dispatch remains blocked.** All three signer registries
are empty. The current Windows AzureCLI task acquires a new Graph token after
the job starts. There is no qualified independent observer for that token
and no channel delivering its job-bound statement. A static variable prepared
before the run cannot establish this. The new checks are source for review
and synthetic testing. Keep the job off until both independent inputs,
delivery, freshness, actual SDK context and workload authority are qualified.
The command below cannot queue a build. A manual UI selection can bypass a
local inspection, so an owner must still control who can queue or alter a
pipeline. No automatic approval or enforcement at the Azure DevOps queue
boundary is claimed.

The existing 2.2 default, schedule, setup consent, archive-only 3.0 behavior
and six-file gates stand. No mail, privacy-setting change, Web App deployment,
drift input or 2.2 custom-package option is accepted for this profile. The
3.0 Pester profile is still required. The independent applicability rehearsal
under `review/maester300` stays tied to its original base. No proposed
exclusion is imported and all existing native holds remain.

### Verifier inputs

Use a separate trusted source checkout, PowerShell 7.6+, the local pinned
Maester package and an existing read-only Azure DevOps token in a SecureString.
Existing Az context must have the expected tenant and subscription and the
existing ARM reads must succeed. Supply the same four literal
`MAESTER300_ARCHIVE_*` values as the rendered task in that private process.
Missing access blocks verification. Do not extend permissions to make a
verification succeed.

The following is the input contract for a separately authorized inspection.
The proposal is a dictionary with exactly these keys.

- `organization`, `projectId`, `definitionId`, `revision`, `repositoryId`,
  `ref`, `commit`, `yaml`, `endpointId`. Use integer definition coordinates,
  `refs/heads/...`, the full lowercase commit ID and the relative YAML path.
- `tenantId`, `clientId`, `connection`, `storageId` and the four Boolean
  settings `exchange`, `teams`, `azure`, `failOnFindings`.
- `parameters` must be exactly `@{ maesterVersion='3.0.0'; enableCustomTests=$false; approvedCheckout='none'; approvedManifest='none' }`.
  The feature settings above are rendered settings, not extra queue parameters.

```powershell
$receipt = ./scripts/Test-Maester300Dispatch.ps1 -Proposal $proposal `
  -Approval $ownerStatement -Effective $dispatchStatement `
  -EndpointStatement $endpointStatement -QueueRequest $proposedRequest `
  -AdoReadToken $existingReadToken -MaesterPackagePath $localPinnedPackage
$receipt | ConvertTo-Json -Compress
```

The verifier requires one exact enabled YAML definition and revision, private
project, organization identity, Azure Repos repository, exact ref and commit.
It checks the custom inventory and commit-addressed bytes against the
independent manifest. It also compares all setup-managed files with this
trusted checkout and reconstructs the complete YAML using the approved
schedule or the inert template. It rejects partial reads, unexpected inputs,
unreviewed custom files and mutable ref or definition changes across the
inspection. It repeats provider identity, definition and ref reads after
checking private ARM storage. A passing result is a point-in-time observation.
It cannot guarantee later immutability, access or queue selection.

### Endpoint owner and exact request

The dispatch verifier also requires a separately signed
`ado300.endpoint.v1` statement. Its signer pin is distinct from the approval
and effective-access pins. The statement binds `issued`, `expires`, `kind`,
`approvalSha256`, `endpointId`, `projectName`, `issuer`, `subject`, `audience`
(`api://AzureADTokenExchange`), `authorizedDefinitionId`, `resourceGroupScope`
and `requestSha256`. Its approval digest covers the exact scope approval.
The endpoint scope must be the resource group of the bound account.
A signed audience does not verify an Entra federated credential. Independent
trust and access evidence remains required.

The verifier checks the named connection and reads its approved GUID
directly in the selected project, twice. It requires a ready, nonshared,
nondraft AzureRM WIF endpoint with the exact project reference, tenant,
client, subscription, public Azure environment, resource group, issuer and
subject. The existing bootstrap inventory parser checks pipeline permissions
for the endpoint and repository. Only the approved definition can have an
active grant in these inventories. Broad, missing, unreadable or ambiguous
grants stop this review. Do not grant or remove access to satisfy it.

`QueueRequest` has exactly three fields. `method` is the literal `POST`,
`uri` is the exact UTF-8 string
`https://dev.azure.com/<organization>/<projectId>/_apis/pipelines/<definitionId>/runs?pipelineVersion=<revision>&api-version=7.1`
and `body` is a byte array of the proposed UTF-8 JSON. The only allowed body
members are `resources.repositories.self` with exactly `refName` and
`version` matching the approved ref and commit, and `templateParameters`
matching the four approved parameters. No variable, stage, header, resource
or YAML overrides are accepted. The digest is lowercase SHA-256 of the method,
LF, exact URI, LF and unmodified body bytes. The private receipt includes
this digest and the endpoint statement digest. Dispatch and runtime parse
expected Pester IDs with the same strict UTF-8 JSON array parser. Comments,
trailing commas and duplicate IDs fail at both boundaries.

Both definition reads require an explicit empty variables object and an
explicit empty variableGroups array. Missing, malformed, redacted or nonempty
inventories block inspection. No owner-approved definition overrides exist in
this profile. Do not edit a definition to clear a failed inspection.

The request is data only. The verifier sends only GETs. It does not enforce
the inspected request at queue time or prove the absence of external
overrides, protected resource changes, subsequent group bindings or UI edits. The
runtime does not consume this receipt. Keep queue attribution, native endpoint
response shapes, federation, effective access and hosted execution on hold.

### Independent evidence contract

`Maester.Scope300.psm1` verifies base64-encoded, encapsulated CMS statements
using SHA-256 and distinct pinned signing certificates. Pins are SHA-256 of
the certificate DER in trusted reviewed source. There are no production pins
or signing commands. Queue values, the source repository, setup's approval
hash, synthetic test keys and environment variables cannot supply trust.
All statements use UTF-8 JSON, unique properties and integer Unix times.
The proposed maximum approval lifetime is one day and the maximum observation
lifetime is 15 minutes. Actual owner policy and key management remain open.

1. `ado300.approval.v1` contains the proposal fields plus `kind`, `issued`,
   `expires`, `organizationId`, `definitionName`, `principalId`, `subscriptionId`,
   `storageName`, `schedule`, `graphRoles`, `workloads`, `authorizationSha256`,
   `exclusionsSha256` and `files`. Use canonical lowercase GUIDs. The path
   map covers all 11 setup files, `maester300-pester-ids.json` and every file
   under `Custom/` with lowercase SHA-256 over exact bytes. No line-ending
   conversion is accepted. The exclusion digest covers the existing disabled
   service filter on the pinned catalog, sorted ordinally, UTF-8 with LF
   separators and no trailing newline. Graph is mandatory. ExchangeOnline
   and SecurityCompliance are paired. Teams and Azure are independent.
2. `ado300.effective.v1` contains `kind`, `issued`, `expires`,
   `approvalSha256` over the exact approved JSON bytes, `phase`, `tenantId`,
   `clientId`, `principalId`, `graphRoles`, `workloads`, `authorizationSha256`,
   `buildId`, `attempt` and `tokenSha256`. The last three are null for
   `dispatch`. A different `runtime` observation requires the exact positive
   decimal build and job-attempt strings plus a digest of the exact Graph
   bearer bytes. Never publish that document or send the bearer to a reviewer.
   The observer must independently establish complete grants, propagation and
   effective workload coverage, including Exchange/IPPS service roles, Teams
   directory access and scoped Azure RBAC where selected. Both authorization
   digests identify the same separately retained exact authorization inventory.
   The verifier compares these commitments. It does not enumerate directory
   grants, infer access from a profile or implement the independent observer.
3. The task variables `Maester300ApprovedScope` and `Maester300EffectiveScope`
   are untrusted transport only. The runner checks job identity, Git checkout,
   actual flags, WIF context, connected Graph identity and exact case-sensitive
   role sets. It compares the received token to independent evidence before
   checking audience, time, application identity, principal and roles.
   Local claim decoding cannot authenticate an opaque or unsupported token.
   Absent context fields, unexpected or missing grants and failed selected
   connections block assessment. Only the existing Minimal and Extended read
   role union is allowed as a ceiling. Neither profile authorizes a run.
   Mail.Send and report-setting writes remain forbidden.

Retain the private inspection receipt, `MAESTER300_SCOPE` log entry and the
separately protected source approvals together. The receipts contain digests,
counts, phase and expiry. No token, role list, private file content or provider
body is needed in a public status update. Any mismatch or uncertainty requires
fresh independent review. No new publisher, approval issuer or dispatch
executor is introduced.

## Staged archive and outstanding shared latest acceptance

The manual 3.0 pipeline in [draft #65](https://github.com/nathanmcnulty/azd-maester-azuredevops/pull/65)
is a staging path. **Shared latest promotion and recovery remain outstanding
for [#47](https://github.com/nathanmcnulty/azd-maester-azuredevops/issues/47).**
Archive success cannot qualify shared latest, JUnit ingestion, the viewer,
hosted rollback, consent, or any other hosted acceptance item below.
Scheduled and default 2.2 runs retain their existing publication behavior.

Setup renders the account resource ID, account name, tenant and subscription
as literal 3.0 task inputs. Before assessment and again before writing, the
runner checks the active context and reads the enabled ARM subscription,
the exact storage account with public blob access disabled and the exact
private `archive` container. The account must report the expected public
Azure blob service endpoint. Missing evidence or insufficient access blocks
the run. No grant, storage setting or retention policy is changed.

The runner makes one create-only PUT of verified gzip bytes to
`archive/maester-report-<timestamp>-<runId>.html.gz` with `If-None-Match: *`.
It requires HTTP 201 with a strong ETag, then reads that version with
`If-Match` and checks HTTP 200, ETag and the SHA-256 of the compressed bytes.
Only then can the six staged files and their manifest become ready. The
artifact includes a local `latest.html`. This path never writes the shared
`latest/latest.html`. Create-only behavior protects against replacement by
this runner. Storage-level immutability and changes by other writers remain
outside this guarantee.

Keep the private pipeline log. `MAESTER300_ARCHIVE` records the run ID
(also the PUT client request ID), blob key, expected gzip digest and a
binding digest before sending. Compute the latter over the UTF-8 bytes of
`<tenantId>|<accountResourceId>/blobServices/default/containers/archive`
with the exact rendered spelling. The final record adds the outcome, observed
HTTP statuses, create ETag and observed readback digest when available.
An attempt without a final
record, an unexpected acknowledgement, conflict or failed readback requires
reconciliation. Preserve both records with the run revision and approved
target. Under separate authorization recheck the binding and privacy, then
inspect the exact key, ETag and bytes read-only. Compare with the recorded
digest. Do not retry, rename, delete, adopt a collision or infer absence from
an error. A verified archive can remain after later artifact checks fail.

## Separate conditional promotion and recovery design

This is future acceptance work. No promotion step is enabled here.

1. Require separate approval for the exact source run, verified private
   artifact, target and promotion operation. Recheck ownership, audience,
   identity, account and both containers. Read the candidate archive under
   its recorded ETag, compare its digest and verify the decompressed HTML
   against the accepted report digest. Reject missing or stale evidence.
2. Serialize all writers, including scheduled 2.2 runs, within an approved
   maintenance window or a common coordination protocol. The current 2.2
   writer does not participate in a conditional protocol. A promoter-only
   lock cannot protect against it. A change of owner or competing write
   stops the operation.
3. Read the current shared blob and ETag together. Verify its bytes against
   authoritative last-good evidence. Save the exact prior bytes and metadata
   in an independently retained private recovery object, create-only, then
   verify its readback before modifying latest. Persist prior and candidate
   digests, ETags, target and operation ID in a protected journal. Treat a
   missing prior object as a separate first-publication decision requiring
   verified absence and explicit approval.
4. Revalidate the target immediately before one conditional promotion.
   Use `If-Match` with the prior ETag, or `If-None-Match: *` only for approved
   first creation. Journal the acknowledgement and returned ETag. Read back
   under the new ETag and compare bytes before marking promotion complete.
5. A conflict, timeout, lost acknowledgement or digest mismatch freezes
   promotion. Keep the journal and recovery object. Reconcile by bounded
   reads comparing current ETag, bytes and operation identity with the prior
   and proposed versions. Never replay an uncertain write. Equal bytes alone
   do not establish ownership. Leave ambiguous or third-party state untouched.
6. Recovery requires separate approval, fresh binding and ownership checks,
   continued writer exclusion and reverified prior bytes. Restore only with
   `If-Match` on the exact owned promotion ETag. Verify the restoration ETag,
   metadata and bytes and journal the result. Stop on a conflict or unknown
   outcome. Do not automatically delete a first publication or overwrite a
   newer good report. Demonstrate these races and failure cases on the
   approved host before claiming the shared latest acceptance item.

## Hosted acceptance still required

- **Consent and auth** — verify the approved setup client and its delegated
  tenant binding, runtime Graph application role assignments with readback
  and propagation, and the exact WIF issuer, subject, audience, tenant,
  client, subscription, repository and endpoint authorization. Exercise
  enabled Graph, Exchange/IPPS, Teams and Azure paths and their permissions
  and licensing. Keep mail and report privacy writes disabled unless
  separately approved and verified, including restoration readback for
  privacy settings.
- **Pipeline** — exercise the exact generated YAML and immutable source on
  the Windows agent with supported PowerShell and the verified runtime lock.
  Confirm non-interactive WIF, pack and drift isolation, core check execution,
  policy findings with both failure-toggle settings, and distinct failures
  for missing consent, runtime errors, and missing or failed publishers.
- **Reports** — verify Azure DevOps ingests JUnit and publishes private
  `TestResults` with the expected access and retention. Verify `latest/latest.html`,
  a readable gzip archive in `archive`, and optional Web App ZIP deployment
  with `index.html`. Compare deployed bytes to the accepted output and
  ensure a failed assessment cannot replace the last good report.
- **Viewer** — open the actual deployed report as an authorized user and
  verify the summary, filters and test details. Check any browser asset or CSP
  failures, viewer group enforcement, and anonymous and unauthorized denial.
  Review report redaction and private access to stored and downloaded reports.

## Retained baseline evidence

The separate [2.2 baseline inspection](maester-22-rollback-baseline.md)
checks historical source, build, publisher, ingestion and prior report bytes.
It has no production trust entries and does not authorize a restore, manual
run, shared latest change or promotion. The hosted gates above remain open.
