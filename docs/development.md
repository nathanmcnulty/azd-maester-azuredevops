# Offline repository validation

Use PowerShell 7.6 or newer for local setup, azd hooks, repository validation
and pipeline execution. Run the same suite as
GitHub validation from the repository root:

```powershell
Install-Module Pester -RequiredVersion 6.2.0 -Scope CurrentUser -Force
Install-Module Microsoft.Graph.Authentication -RequiredVersion 2.41.0 -Scope CurrentUser -Force
./scripts/Test-Repository.ps1
```

The runner imports exactly Pester 6.2.0, reports both selected versions, and
writes results to `test-results/repository.xml`. Setup-session tests load
Microsoft Graph Authentication 2.41.0 and simulate authentication and requests.
CI installs the SDK through the hash-verified runtime lock installer. The
deployed assessment uses the runtime package lock. Live pipeline execution,
consent, and deployment verification have separate acceptance gates.

The generated Azure DevOps pipeline checks the agent's PowerShell version before
the Azure CLI service connection task. Use an agent with PowerShell 7.6 or newer.
Existing generated repositories receive this change when setup republishes
the pipeline template and runner.
