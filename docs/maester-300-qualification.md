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
