# Maester 3.0.0 offline qualification for Azure DevOps

## Breaking change for administrators

The deployable default uses Maester **3.0.0** with its broad built-in
selection. Azure, Exchange Online, Security & Compliance, and Teams
coverage follows the existing connector choices. Disabled connectors are
excluded using the exact test IDs in the shipped catalog. Other disconnected
services, licensing, preview and long-running controls follow Maester's
default selection rules. Optional packs are disabled.

The report verifies MT.1068 and MT.1069 as authorization-policy sentinels and
requires other controls to execute before publication. MT.1060 stays outside
the scheduled assessment because drift requires approved baseline inputs.
Approved custom-package and drift pipelines retain Maester 2.2.0.

The retained custom-package approvals bind Maester 2.x and a copied Pester
suite. Approved drift also pins the exact 2.x Pester file and its result
format. Maester 3.0 discovers native built-ins from its catalog and has
different report contracts. The 3.0 cutover leaves those approved paths
on the engine covered by their manifests.

Select `enableAdditionalGraphChecks` when queuing the pipeline. This adds only
the licensed checks below. Review and consent to their application roles
through your existing administrator workflow before enabling them.

| Checks when selected and licensed | Graph application permission |
| --- | --- |
| Guest and privileged-role access reviews (CIS.M365.5.3.2–5.3.3) | [AccessReview.Read.All](https://learn.microsoft.com/graph/api/resources/accessreviewsv2-overview?view=graph-rest-1.0) |
| iOS and Android app protection (MT.1238–MT.1251) | [DeviceManagementApps.Read.All](https://learn.microsoft.com/en-us/graph/api/intune-shared-iosmanagedappprotection-list?view=graph-rest-beta) |

These built-in checks can run with the applicable Graph connection and
license. The pilot did not execute their real Graph requests. The top-level
catalog scope list also covers checks outside the selected run, including
license-dependent checks and optional packs such as ZTA. Evaluate grants
against the endpoints used by the tests you enable. Additional grants are
opt-in through an administrator's existing consent process. The template
does not add them automatically.

The original qualification used Maester **2.2.0** as its comparison release. This pilot runs independently
from the pipeline, generated source, setup, and production package lock.

## Reproduce locally

Use PowerShell 7.6 or newer, a fresh process for each command, and a
network-disabled environment. Stage these exact Package Gallery archives in
one local directory, using their original names:

- `Maester.3.0.0.nupkg` for the pilot, SHA-256
  `56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10`.
- `Maester.2.2.0.nupkg` for rollback, SHA-256
  `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c`.
- `Microsoft.Graph.Authentication.2.42.0.nupkg` and `Pester.6.3.0.nupkg`,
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
failure and verifies the report gate rejects the run.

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
