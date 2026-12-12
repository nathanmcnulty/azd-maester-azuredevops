# Pipeline runtime package lock

`runtime-packages.lock.json` records exact PowerShell Gallery `.nupkg` versions
and SHA-256 hashes for every module the pipeline can import, including the
optional Exchange, Teams, and Web App modules. The AzureCLI task exposes the
existing workload-identity service connection token; the runner creates its
own Az PowerShell context from that token after verifying and importing the
locked modules. The task runs on the `windows-2022` hosted image. Azure DevOps
controls updates to that hosted image and built-in task implementation; those
platform components cannot be byte-pinned by this template.

The installer downloads each exact version, checks the package bytes before
extracting them, and prepends the isolated module directory to `PSModulePath`.
The setup hook copies the installer, lock, runner, and assessment evidence gate
(`scripts/Maester.AssessmentEvidence.psm1`) into the generated pipeline
repository. Updating a module requires a reviewed exact version, a new package
hash, and an import test before promotion.

For failed pipeline runs, validation accepts Maester findings only when the
runner is the sole failed task, both report publishers succeed, and the
`TestResults` artifact exists. The JUnit publisher does not fail its task on
test findings; the runner validates typed Maester 3.0.0 outcomes (zero runtime
errors, executed native core controls `MT.1068` and `MT.1069`, reconciled JUnit
counts, and bound HTML report) before promoting reports or emitting the finding
marker. Missing or failed artifacts remain validation errors.
