# ADO #65 offline applicability rehearsal

This directory has no production consumer. Its only entry point is the test script.
It models a possible owner decision contract for the ADO source at
49cb690d061daf5d9ff3c1b420b624914b18e3b1. The ADO runner, assessment module,
pipelines, packages, permissions, deployment and publication behavior are unchanged.
No authority to skip, publish, promote or change the default is granted.

## Inputs and scope

Only profile.v1.json travels from Function a5c24bb8d45dd09acb66ae361a76b6c8f59083c9.
SHA-256 over those original LF bytes is
1fb5c39464cafa2cc9a527c2cb8fb9c0eefb5da385f72d28bef3e8e67735ea79.
The reader checks the package, catalog and engine pins. A change needs a new
audit. The test verifies the ADO source tree and the runtime file bytes.
No remote lookup occurs.

The synthetic subject contains the ADO repository name, exact draft ref and
base commit, synthetic project and pipeline definition, build, attempt,
assessment GUID, tenant, scope and ordered workloads. These are fixed examples,
not a claim about a hosted ref or build. Masks 1, 2 and 4 enable Azure,
Exchange Online plus Security & Compliance, and Teams. Graph remains required.
The Linux fixture supplies synthetic known licenses. It validates the unchanged
ADO disabled-service filter against catalog service membership, including mixed
controls and MT.1060. It compares all 914 decisions of the real locked planner
twice per mask. TestId stays unset. Only the six reviewed singleton IDs may
change from Run to NotRun with ExcludedById. Preview, LongRunning and other
decisions must remain unchanged. Missing prerequisites block the proposal.

Review.ps1 has an empty trust registry and requires explicit opt-in. Only
Test-Rehearsal.ps1 substitutes the eight fixed synthetic packet hashes. The
packet binds the exact subject, portable digest, owner and six ordered decisions.
Each decision binds its own reference, permitted disposition, target, independent
assessor record and distinct nonempty proof bytes. An unresolved finding blocks
the fixture. The synthetic successor demonstrates exact mapping only. The
negative cases also exercise malformed records under test-local replacement pins.
This models byte binding. It cannot establish identity, independence, evidence
quality, freshness or successor equivalence in a real pipeline.

## Decisions still required

| Control | Owner question |
| --- | --- |
| CISA.MS.AAD.5.4 | Retire or replace deprecated group-owner application consent coverage? |
| CISA.MS.EXO.17.2 | Retire or replace deprecated Audit Premium coverage? |
| CISA.MS.EXO.2.1 | Retire or replace deprecated sender IP coverage? |
| CISA.MS.EXO.14.4 | What evidence establishes anti-spam comparability? |
| CISA.MS.EXO.16.2 | What evidence establishes monitored mailbox or SIEM delivery, including the upstream move and ATP_ENTERPRISE prerequisite? |
| CISA.MS.EXO.8.3 | What evidence establishes DLP comparability? |

The three deprecated controls declare Graph. The three manual controls have
no catalog service exemption. No other conditional or manual skip inherits
these decisions. Explicit retirement needs rationale and residual risk.
Any successor needs separate evaluation. A real approval mechanism and any
custom Pester profile require separate owner review.

## Evidence boundary

Baseline and Conditional use the pinned built-in bodies with synthetic reads.
The baseline runs all six alongside EIDSCA.AP08 with supported input. The
conditional probe isolates missing authorization-policy data. Both negative
runs must fail the existing assessment health check.

Handoff uses a synthetic Graph-only decision packet. The unchanged gate must
reject both the full catalog and the 14-control sample containing the six.
Only the independently fixed eight-control test catalog exercises the positive
path, following the bounded ADO witness fixture. Those eight include two
default omissions, two families and four singletons. Two children and four
singletons execute. Another family has an observed NoInstances marker.
All native rows and exclusions are compared in both projections. The separate
raw NUnit3 witness contains one deliberate custom assertion failure, FIXTURE.1001.
It supplies no native evidence or approval.

The existing assessment, archive and artifact helpers verify HTML, JSON,
merged JUnit, raw NUnit3, a workspace-only latest.html and a local gzip file.
The six-file manifest stays unchanged. A separate synthetic receipt binds its
digest to the exact decision packet, planner digest, bounded IDs, witness and run.
The fixture retains the receipt digest independently in memory and exercises
tampering. Nothing invokes the storage, provider, publication or pipeline runner.
Every receipt is review-only with CoverageClaim false.

## Reproduce

Use Linux PowerShell 7.6 in a fresh, network-denied process for each case,
with scratch-only home, cache and temp directories and two CPUs. Supply the
three local nupkg archives for Maester 3.0.0, Pester 6.2.0 and Microsoft.Graph.Authentication
2.41.0. From the restored Git root, use a new workspace per case.

    pwsh -NoProfile -NonInteractive -File review/maester300/Test-Rehearsal.ps1 -PackageDirectory <archives> -Workspace <new-path> -Case Matrix

Repeat for Negative, Baseline, Conditional and Handoff. Each case requires
its final PASS line. The masked planner checks are distinct from the bounded
Graph engine exercises. These results establish no representative coverage.
