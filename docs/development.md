# Offline repository validation

Use PowerShell 7.6 or newer for repository validation. Run the same suite as
GitHub validation from the repository root:

```powershell
Install-Module Pester -RequiredVersion 6.2.0 -Scope CurrentUser -Force
./scripts/Test-Repository.ps1
```

The runner imports exactly Pester 6.2.0, reports both selected versions, and
writes results to `test-results/repository.xml`. The deployed assessment has a
separate hash-verified runtime package lock that already selects Pester 6.2.0.
Live pipeline execution, consent, and deployment verification have separate
acceptance gates.
