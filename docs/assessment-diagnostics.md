# Azure DevOps assessment diagnostics

The runner reconciles the Maester result, Pester exit code and NUnit or JUnit
file before it publishes a verified report. An emitted execution error, an
error in a result row, missing assessment data or inconsistent counts fails the
job. A policy finding requires an actual Pester assertion. The
`FailOnTestFailures` setting controls the job result for verified policy
findings. Hosted diagnostic publishers use the existing `test-results` path.
The runner requires that directory to be empty before enabling diagnostics for
the request. If you run the script again in the same checkout, move or remove
the previous output before rerunning. A job that never establishes fresh
output leaves the publishers disabled. Once the directory is initialized, the
publishers can retain diagnostics even for a failed assessment.

For verified assessments, the runner uploads the compressed archive before
replacing `latest/latest.html`. Verify the archive and latest bytes through the
approved private storage route. When App Service reporting is enabled, select
the exact app and resource group. Verify allowed and denied viewers separately
from the assessment and deployment task status.

## Microsoft Graph prerequisites for Maester 2.2.0

Use the runtime lock to identify the actual test implementation. The table
lists the first collection or policy read for the affected controls. Later reads
depend on the returned objects and test branches.

| Control | Locked Microsoft Graph read | Application permission and test prerequisites |
| --- | --- | --- |
| MT.1024 | `GET /beta/directory/recommendations?$expand=impactedResources` during discovery | `DirectoryRecommendations.Read.All`. The suite builds cases from the returned recommendations. Status and P2 applicability affect individual cases. [List recommendations](https://learn.microsoft.com/en-us/graph/api/directory-list-recommendation?view=graph-rest-beta) |
| MT.1070 | `GET /beta/policies/deviceRegistrationPolicy` | `Policy.Read.DeviceConfiguration`. The test looks at `azureADJoin.allowedToJoin` and can read user and group details when join is restricted to selected members. It projects a caught policy-read error into Maester's error result. [Get deviceRegistrationPolicy](https://learn.microsoft.com/en-us/graph/api/deviceregistrationpolicy-get?view=graph-rest-beta) |
| MT.1106, MT.1110 | `GET /beta/identityGovernance/entitlementManagement/accessPackageCatalogs` first, then `accessPackages` when applicable | `EntitlementManagement.Read.All` for these list APIs, or applicable catalog roles with verified scope. Maester requires a Graph connection and checks for Entra ID P2 or Governance before running these controls. [List access package catalogs](https://learn.microsoft.com/en-us/graph/api/entitlementmanagement-list-accesspackagecatalogs?view=graph-rest-beta), [List access packages](https://learn.microsoft.com/en-us/graph/api/entitlementmanagement-list-accesspackages?view=graph-rest-beta) |
| MT.1107–MT.1109 | `GET /beta/identityGovernance/entitlementManagement/accessPackages` first, then package assignments, policies, resources or approvers as applicable | The same licensing and application prerequisites apply to the first read. Control-specific follow-up reads depend on catalog contents and policy configuration. [List access packages](https://learn.microsoft.com/en-us/graph/api/entitlementmanagement-list-accesspackages?view=graph-rest-beta) |

The MT.1024 discovery block catches errors and can discover zero cases if the
collection read fails. An individual recommendation row is a status assertion
over a recommendation that was discovered. An authorization-related word in the
row is insufficient to attribute a provider response to the collection
endpoint. Check the workload identity and endpoint result separately. Compare
approved role assignments with evidence from the actual job. A directory
assignment readback establishes configuration, while the job's effective token
and provider response establish runtime access. Retain only sanitized test IDs,
categories and counts in public evidence.

The workload permission profile is configured at setup. This runner neither
adds Graph permissions nor excludes controls because an endpoint denies access.
