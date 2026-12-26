# Maester 3.0.0 verification

The scheduled runner, manual approved custom package runner, and approved drift
runner use the same hash-verified Maester 3.0.0 runtime lock. To restore a prior
custom revision, use a reviewed 3.0.0 checkout and its approved schema 2 package.
The validation workflow no longer installs a 2.x rollback package.

The default assessment uses the native catalog and enabled workloads. With
Azure, Exchange, Security Compliance and Teams enabled, the offline plan retains
897 of 914 built-in catalog rows for Maester’s normal eligibility rules. Optional
packs, preview and long-running tests stay outside the default plan. The 16 Graph
permission checks in [setup consent](setup-consent.md) stay opt-in. MT.1060 and
its instances are reserved for the separate approved data-only run.

The hosted assessment requires completed native core tests and additional
built-in coverage. Approved custom cases must also match the exact staged files
and IDs. An engine error or a raw NUnit3 discovery failure prevents publication.
The runner publishes Maester 3 JUnit, which omits NotRun rows.

Run the packaged checks in separate PowerShell 7.6 processes using the exact
archives from the runtime lock. Pass a local package cache to each check.

```powershell
./tests/qualification/Invoke-Maester300Pilot.ps1 -PackageDirectory ./packages -OutputDirectory ./qualification-output
./tests/Invoke-AdoCustomPackageCompatibility.ps1 -ModulePackageDirectory ./packages
./tests/Invoke-AdoApprovedDriftCompatibility.ps1 -PackageDirectory ./packages
```

The checks cover the shipped catalog, report and discovery behavior, a reviewed
Pester package alongside native tests, and native comparison from fresh approved
inputs. Offline catalog rows do not indicate tenant execution. These checks use
synthetic data and no tenant credentials.
