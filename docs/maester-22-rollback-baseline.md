# Inspect a retained 2.2 rollback baseline offline

This verifier cannot restore or queue anything. **Native rollback remains
held.** There is no trusted production capture or owner approval. The source
registry in `scripts/Maester.RollbackBaseline.psm1` is empty and accepts no
caller-supplied digest or approval flag. Only the synthetic tests substitute
a trusted pair. Do not add an unreviewed pair or collect provider evidence
without separate authorization.

## Trust and inputs

Use a protected local packet directory, a complete local mirror of the
generated repository and a full source checkout containing
`6fd397199db3473f54d29a03f9e27a0e0fd77155`. Keep the packet private.
No network, Git fetch, workflow, credentials or settings change is required.

```powershell
Import-Module ./scripts/Maester.RollbackBaseline.psm1
Test-Maester22RollbackBaseline -PacketDirectory $packet -GeneratedRepository $localMirror
```

An independent reviewer must approve the exact baseline selection and the
separate, immutable capture from a trusted collector. The trust boundary
pairs the SHA-256 of each original UTF-8 JSON file. The capture also binds
the approval digest. Never derive approval from the observed snapshot.
The verifier checks the supplied records for consistency. It cannot
authenticate the origin of an untrusted export or establish current state.
No collector, digest registration path or trust distribution is implemented.

The complete synthetic example and normalized schema are in
`review/rollback22/Generated.Tests.ps1`. This fixture requires local Git
history. The registered boundary tests work in a shallow checkout.

- `approval.json` selects one source revision, exact generated repo and
  ref, commit and tree, SHA-256 map, definition and revision, YAML path,
  application and endpoint, workload flags, schedule, storage destination,
  build, job, artifact and ingested run IDs, report and NUnit digests,
  literal gzip name and digest, and strong archive and prior latest ETags.
- `capture.json` contains the independently retained normalized identity,
  definition, successful build, complete job and task records, complete
  TestResults and ingestion inventories, and private conditional read
  receipts for the archive and prior latest. Include task IDs, build,
  artifact and test-run attribution, downloaded ZIP and XML digests and
  reconciled outcome counts. Do not manufacture links from names, dates
  or an artifact observed on a different run. Missing links keep the hold.
  This is a normalized evidence contract, not a raw provider response.
- `TestResults.zip` is the exact retained flat build artifact. It includes
  `assessment.html`, `latest.html`, `test-results.xml` and the single exact
  `maester-report-yyyyMMdd-HHmmss.html.gz` from that build. The verifier
  reads the ZIP in memory. It rejects duplicate paths, ambiguous archives
  and incomplete or mismatched NUnit ingestion.
- `prior.html` and `archive.gz` are separate retained blob bytes from
  the reviewed account and keys. Each conditional read receipt must have
  its exact expected ETag and HTTP 200. The compressed SHA-256 must match
  the gzip in the exact build artifact. Decompression must equal the prior
  bytes, whose digest must match both HTML entries. The 2.2 timestamp
  does not establish a build ID. Never select a most recent blob or build.

## Findings and publisher consistency

The verifier reconstructs the approved YAML including `FailOnTestFailures`.
The pinned runner checks Pester assertions against the XML and fails a strict
run for verified Maester `Failed` findings. An `Investigate` assertion can
also appear as an NUnit failure. Both publishers may run after the runner
fails, and the results publisher has `failTaskOnFailedTests: false`. Publisher
success alone cannot establish a successful assessment.

When NUnit contains failures, the independent capture must also include
`ingestion.value[0].assessment` from the exact runner. Bind `taskId` to the
same job's Run Maester task and `xmlSha256` to the artifact and completed
ingestion. Require zero `errorCount`, the exact `pesterExitCode` assertion
count and Maester `failedCount`. Each item in `assertions` must identify one
unique, exact failed NUnit `caseName`, the runner's `result` of `Failed` or
`Investigate` and `errorId` of `PesterAssertionFailed`. The publisher's
failed count includes both categories. Only `Failed` contributes to the
policy count. A successful strict run must have zero such findings.
Execution errors are never allowed, including when findings are permitted.

An XML failure alone cannot establish this classification. If the independent
runner evidence is missing, incomplete or ambiguous, leave rollback held.
No production source for this additional evidence has been qualified.

## Bounded acceptance

Only the ordinary 2.2 pipeline generated from the specified main source
is recognized. The seven staged helpers and lock files together with the
rendered YAML must match all eight approved file hashes. The verifier reads
Git objects at the approved SHA, checks the tree and compares every generated
file to the trusted source or reconstructed YAML. An unrelated later HEAD
does not change this selection. It does not check out the historical tree.
Custom and drift runs, Web App or mail output, definition overrides, other
source generations, partial success, retries, multiple active results and
incomplete inventories require separate review. The local format caps
individual report files and the ZIP at 64 MiB and source objects at 4 MiB.

`OfflineBaselineVerified` is a sanitized historical receipt only. Keep
the approval, independent capture and prior bytes for review. The exact
restored commit and build, verified publishers and ingestion, effective
permissions, viewer behavior and survival of the prior and candidate
archives still require separately approved native evidence. Shared latest
promotion and conditional recovery remain open under #47. The 3.0 staging
path writes no shared latest. This inspection has no connection to #82
publication recovery or to the #37 shared-object hold.
