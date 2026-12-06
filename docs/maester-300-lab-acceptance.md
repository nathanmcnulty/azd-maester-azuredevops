# Maester 3.0.0 Lab Acceptance Plan (Azure DevOps)

This plan defines the required live-lab verification gates before promoting
Maester **3.0.0** on the normal `azd-maester-azuredevops` deployment pipeline.
No mutable Azure, Entra, or Azure DevOps actions are performed during source
preparation; every step below must be executed by an authorized operator in an
isolated disposable lab.

## Scope, prerequisites, and open-stack boundaries

- **Pinned runtime**: `Maester` `3.0.0` (Gallery SHA-256
  `56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10`),
  `Microsoft.Graph.Authentication` `2.41.0`, and `Pester` `6.2.0` from
  `runtime-packages.lock.json`.
- **Rollback baseline**: `Maester` `2.2.0` (Gallery SHA-256
  `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c`) on
  `origin/main` (`74cb37751469e9bbc19d60a0cff6fb0ea79dfa5b`) with NUnit output.
- **No silent feature discard**: All existing `origin/main` options
  (`IncludeExchange`, `IncludeTeams`, `IncludeAzure`, `IncludeWebApp`,
  `MailRecipient`, `FailOnTestFailures`, `Minimal`/`Extended` profiles) are
  preserved. `MailRecipient` is validated against connected `Mail.Send` scope
  and sent via `Send-MtMail` only after the assessment evidence gate passes.
  If an existing deployment requires Maester 2.2.0 custom Pester tests or
  cannot run PowerShell 7.4+ on its agent, retain the exact prior `origin/main`
  commit (`74cb37751469e9bbc19d60a0cff6fb0ea79dfa5b`) before running `azd up`.
- **Open prerequisite stacks not merged blindly**:
  - **PR #36** (`codex/maester-230-full-assessment`, `ad904219e256e34fc5a809e6f337923f15670da2`,
    dependent on `azd-reference#134` hooks 2.1.0 + delegated coordinator 1.1.0)
    still owns the administrator-created public setup client, staged federated
    consent coordinator, and optional approved drift (`MT.1060`). On this
    `origin/main` candidate, setup continues to use the vendored
    `azd-maester-hooks` `0.1.7` tenant-bound Graph grant flow and keeps drift
    isolated/disabled by default.
  - **PR #39** (`codex/maester-owned-lifecycle`, `c66f1e6d16ee52f6a212599ddce1987629363075`,
    dependent on PR #36 and `azd-reference#137` hooks 3.0.1) still owns
    pre-provision resource ownership capture, `postdown` verified Azure absence
    before external cleanup, and lock-removal preflight. On this `origin/main`
    candidate, `azd down` uses the existing `predown` best-effort cleanup, so
    disposable lab scoping and explicit before/after cleanup verification below
    are mandatory.

## 1. Disposable lab scoping and pre-run inventory

1. Select a dedicated disposable Azure resource group, a disposable Azure
   DevOps project (or isolated disposable repository + service connection +
   pipeline within a lab project), and a non-production Entra tenant.
2. Record the pre-deployment baseline before running `azd up`:
   - Existing Entra app registrations / service principals matching the lab
     environment prefix.
   - Target subscription ID, tenant ID, Azure DevOps organization/project, and
     selected `PermissionProfile` (`Minimal` first for least-privilege proof;
     optionally `Extended` in a second pass).
3. If upgrading an existing 2.2.0 lab deployment instead of fresh deploy,
   capture the **exact prior generated repository commit SHA** and download and
   SHA-256 hash:
   - Prior `TestResults` artifact (`latest.html`, `test-results.xml`,
     `maester-report-*.html.gz`).
   - Prior storage blobs `latest/latest.html` and latest `archive/*.html.gz`.
   - Prior Web App `index.html` (if `IncludeWebApp=true`).

## 2. Deploy and verify least-privilege WIF and scopes

1. Run `azd up -e <lab-env>` from the candidate branch.
2. Verify Azure DevOps service connection and Entra workload identity:
   - Service connection uses Workload Identity Federation (`CreationMode=Manual`,
     no client secret or certificate).
   - Federated identity credential issuer, subject, and audience match the
     disposable Azure DevOps project/service connection exactly.
   - Workload service principal holds only the requested Graph application
     roles (`Minimal`: 8 read roles; `Extended`: 19 read roles).
   - `ReportSettings.ReadWrite.All` is **not** granted.
   - `Mail.Send` is **not** granted unless `MAIL_RECIPIENT` was explicitly set.
   - Azure RBAC is limited to `Reader` on the lab resource group, `Storage Blob
     Data Contributor` on the lab storage account, and (only if Web App enabled)
     `Website Contributor` on the lab Web App.
3. Verify generated Azure DevOps repository commit contains all five expected
   files:
   - `azure-pipelines.yml` (PowerShell >= 7.4 check + `testResultsFormat: JUnit`)
   - `scripts/Invoke-MaesterAzureDevOpsRun.ps1`
   - `scripts/Maester.AssessmentEvidence.psm1`
   - `scripts/Install-LockedModules.ps1`
   - `runtime-packages.lock.json` (Maester `3.0.0`, SHA-256
     `56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10`)

## 3. Windows agent pipeline execution and artifact/report bytes

1. Confirm the pipeline runs on the `windows-2022` hosted agent with PowerShell
   `>= 7.4` (`Verify PowerShell baseline` succeeds).
2. Confirm `Run Maester` verifies and loads isolated `Maester/3.0.0`,
   `Microsoft.Graph.Authentication/2.41.0`, and `Pester/6.2.0`.
3. Download the published `TestResults` artifact and verify exact files and
   SHA-256 hashes:
   - `assessment-evidence.json`:
     - `Assessment.Outcome == "Completed"`
     - `Assessment.MaesterVersion == "3.0.0"`
     - `Assessment.Counts.ErrorCount == 0`
     - `Assessment.CoreCases."MT.1068"` and `Assessment.CoreCases."MT.1069"` are
       each `"Passed"` or `"Failed"` (proving real Graph execution, not skipped)
     - `Assessment.JunitErrors == 0` and
       `Assessment.JunitTests == TotalCount - NotRunCount`
     - `Permissions.ReportSettingsWriteObserved == false`
   - `assessment.html` and `latest.html` have identical SHA-256 matching
     `Assessment.ReportSha256`.
   - `test-results.xml` has SHA-256 matching `Assessment.JunitSha256` and is
     ingested by Azure DevOps `PublishTestResults@2` (`JUnit` format) in the
     Tests tab.
   - `maester-report-<timestamp>.html.gz` decompresses cleanly to the exact
     bytes of `latest.html`.
4. Compare storage and optional Web App bytes against the artifact:
   - Blob `latest/latest.html` SHA-256 equals `Assessment.ReportSha256`.
   - Blob `archive/maester-report-<timestamp>.html.gz` SHA-256 equals the
     artifact gzip SHA-256.
   - If `IncludeWebApp=true`, open the deployed report as an authorized group
     member, verify summary/filters/details render with no console/CSP errors,
     and confirm anonymous/unauthorized requests are denied.
5. Verify failure-toggle behavior (`FailOnTestFailures=true` and `false`):
   - With policy findings (`FailedCount > 0`, `ErrorCount == 0`), `true` emits
     `AZD_MAESTER_RESULT=FINDINGS;FAILED=<N>` after publishing reports and
     `Invoke-PipelineValidation.ps1` classifies it as expected findings.
   - With a forced runtime/permission failure (e.g., revoked scope or invalid
     token in a negative test), `Get-MaesterAssessmentEvidence` fails BEFORE
     overwriting `latest/latest.html` or emitting `AZD_MAESTER_RESULT=FINDINGS`.

## 4. Repeated run verification

1. Trigger a second manual run of the same pipeline on `windows-2022` without
   re-running `azd up`.
2. Confirm:
   - No duplicate Entra app roles, federated credentials, or service
     connections are created.
   - A new `archive/maester-report-<timestamp>.html.gz` blob is added while the
     prior archive blob remains intact and readable.
   - `latest/latest.html` updates to the new run's exact `ReportSha256`.
   - `assessment-evidence.json` records the new build ID, timestamps, and
     hashes with `ErrorCount == 0` and executed `MT.1068`/`MT.1069`.

## 5. Rollback to Maester 2.2.0 verification

1. Restore the captured prior **2.2.0** generated pipeline repository files in
   a new rollback commit on the lab repository (restoring `azure-pipelines.yml`
   with `testResultsFormat: NUnit`, `scripts/Invoke-MaesterAzureDevOpsRun.ps1`,
   `scripts/Install-LockedModules.ps1`, and `runtime-packages.lock.json` pinned
   to Maester `2.2.0` SHA-256
   `8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C`, and
   removing `scripts/Maester.AssessmentEvidence.psm1`).
2. Confirm the pipeline still targets the same tenant, client, subscription,
   and WIF service connection without modifying ARM or Entra consent.
3. Run the restored pipeline on `windows-2022` and verify:
   - `Maester/2.2.0` loads from the verified lock and discovers its embedded
     Pester tests (`515` test files).
   - NUnit results publish via `PublishTestResults@2`, `TestResults` artifact
     publishes, and `latest/latest.html` + `archive/*.html.gz` are readable.
   - Prior 3.0.0 archive blobs remain intact in `archive`.

## 6. Evidenced consent and resource cleanup

1. Run `azd down -e <lab-env> --force --purge`.
2. Capture post-cleanup evidence proving complete removal (or explicitly
   remediating any best-effort `predown` remainder):
   - Azure resource group `<lab-rg>` is absent.
   - Azure DevOps pipeline, WIF service connection, and disposable repository
     (created by the lab environment) are absent.
   - Entra workload identity app registration, service principal, federated
     credential, and Graph/Exchange/Teams/Azure role assignments are absent.
   - Optional Easy Auth Entra app registration and delegated grant (if Web App
     was tested) are absent.
   - Compare post-cleanup inventory against Section 1 pre-run inventory to
     confirm zero unintended mutations to existing deployments or shared
     tenant objects.
