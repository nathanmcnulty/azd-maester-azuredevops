# Azure DevOps assessment diagnostics

The runner verifies Maester 3.0.0 result schema 2.1 and checks raw NUnit3
whenever Pester discovers tests. The Maester JUnit export is published only
after this gate. Emitted errors, failed discovery, missing evidence, or
inconsistent counts fail the job. Native policy findings remain reportable.
Approved Pester tests must use assertion evidence for failures. The
`FailOnTestFailures` setting controls the job result for verified findings.

Hosted diagnostic publishers use the existing `test-results` path. The runner
requires the directory to be empty before enabling diagnostics for the request.
A job that never establishes a fresh output directory leaves publishing
disabled. Once initialized, publishers can retain diagnostics from a failed
assessment.

For verified assessments, the runner uploads the compressed archive before
replacing `latest/latest.html`. Verify the archive and latest bytes through the
approved private storage route. When App Service reporting is enabled, select
the exact app and resource group. Verify allowed and denied viewers separately
from the assessment and deployment task status.

## Existing Microsoft Graph permission profile

Use the runtime lock to identify the actual test implementation. The table
lists the first collection or policy read for the affected controls. Later reads
depend on the returned objects and test branches.

| Control | Locked Microsoft Graph read | Application permission and test prerequisites |
| --- | --- | --- |
| MT.1024 | `GET /beta/directory/recommendations?$expand=impactedResources` during discovery | `DirectoryRecommendations.Read.All`. The suite builds cases from the returned recommendations. Status and P2 applicability affect individual cases. [List recommendations](https://learn.microsoft.com/en-us/graph/api/directory-list-recommendation?view=graph-rest-beta) |
| MT.1070 | `GET /beta/policies/deviceRegistrationPolicy` | `Policy.Read.DeviceConfiguration`. The test looks at `azureADJoin.allowedToJoin` and can read user and group details when join is restricted to selected members. It projects a caught policy-read error into Maester's error result. [Get deviceRegistrationPolicy](https://learn.microsoft.com/en-us/graph/api/deviceregistrationpolicy-get?view=graph-rest-beta) |
| MT.1106, MT.1110 | `GET /beta/identityGovernance/entitlementManagement/accessPackageCatalogs` first, then `accessPackages` when applicable | `EntitlementManagement.Read.All` for these list APIs, or applicable catalog roles with verified scope. Maester requires a Graph connection and checks for Entra ID P2 or Governance before running these controls. [List access package catalogs](https://learn.microsoft.com/en-us/graph/api/entitlementmanagement-list-accesspackagecatalogs?view=graph-rest-beta), [List access packages](https://learn.microsoft.com/en-us/graph/api/entitlementmanagement-list-accesspackages?view=graph-rest-beta) |
| MT.1107–MT.1109 | `GET /beta/identityGovernance/entitlementManagement/accessPackages` first, then package assignments, policies, resources or approvers as applicable | The same licensing and application prerequisites apply to the first read. Control-specific follow-up reads depend on catalog contents and policy configuration. [List access packages](https://learn.microsoft.com/en-us/graph/api/entitlementmanagement-list-accesspackages?view=graph-rest-beta) |

MT.1024 discovers native instances from the recommendations collection. An
individual row evaluates a discovered recommendation. To investigate a provider
error, compare the approved role assignments with the job's effective token
and endpoint response. Retain only sanitized test IDs, categories and counts
in public evidence.

The existing workload permission profile is configured at setup. Coverage
changes for the additional Graph permissions are listed in
[setup consent](setup-consent.md).
