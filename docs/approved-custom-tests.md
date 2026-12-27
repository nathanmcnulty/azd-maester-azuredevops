# Approved custom tests in Azure DevOps

The package manifest must use schema version 2 and Maester 3.0.0. Rebuild from the reviewed test source and approve the new manifest digest and host target. A 2.x package or result is rejected, even if its old hash still matches. The Approved Custom lane runs the broad native assessment plus the approved Pester cases, with the same connector and additional Graph check settings as the normal run. Raw NUnit discovery failures stop publication.

Scheduled runs and manual runs with custom tests disabled keep the standard Windows runner and report destinations. The custom test option selects the Linux runner and requires PowerShell 7.6 or later. It also requires a separately approved package, an exact reviewed Azure Repos commit and the existing workload identity.

Custom tests run as trusted code with the pipeline identity's privileges. The manifest digest verifies the approved bytes. It does not sandbox the tests. Review every included file, the required permissions, the service connection and the intended report audience before enabling the package. Resolve any declared permission gaps through their existing approval process.

## Build and approve a package

Use PowerShell 7.6 or later on Linux. Prepare a directory containing only the reviewed test files and helpers, and use the immutable source repository and revision. The package ID defines the test ID namespace. A package named `EXAMPLE` uses identifiers such as `CUSTOM.EXAMPLE.1`.

```powershell
Import-Module ./scripts/Maester.CustomTests.psm1
New-MaesterCustomPackage -SourcePath $reviewedTestDirectory -Destination $packageDirectory `
  -PackageId EXAMPLE -SourceRepository $sourceRepository -SourceRevision $sourceCommit `
  -TenantId $tenantId -SubscriptionId $subscriptionId
```

The builder creates `manifest.json` and `package.zip` and returns their SHA-256 digests. Include only those two files under `_maester-custom/` in the private Azure Repos checkout used by this pipeline. Keep original package files and approval records in the approved custody location. The normal template setup ships the runner and verifier and leaves package selection to the operator.

Review the exact Azure Repos commit and the manifest digest. In a separately authorized manual run, enable **Run an approved custom test package** and enter both reviewed values. The pipeline's service connection must target the package's exact tenant and subscription. The runner verifies the committed envelope, archive, individual file inventory, locked module versions, loaded tenant and application before assessment.

## Reports and rollback

The runner stages only reviewed custom files in a private directory. Maester loads the built-in tests from the pinned native catalog. A failed policy assertion is reportable. The adapter requires an empty private output directory and checks the current JUnit and exact HTML report against the completed assessment. Missing artifacts, unaccounted tests and execution errors block publication.

A verified assessment writes one compressed HTML report to the existing private archive with a unique name and manifest, archive, source revision and Maester result schema metadata. It publishes neither a pipeline artifact nor a shared latest report for the custom run. The runner removes its private staging. Use the approved archive audience and retention rules to access or dispose of the report.

To return to standard behavior, disable the custom option. To qualify an earlier custom package, select a reviewed Maester 3.0.0 Azure Repos checkout and matching schema 2 manifest digest in a new authorized run.

Native Azure Pipelines execution, the selected service connection, report access, retention, rollback and cleanup require separate qualification. The offline compatibility test exercises the real locked Maester module and synthetic tests with network calls blocked.
