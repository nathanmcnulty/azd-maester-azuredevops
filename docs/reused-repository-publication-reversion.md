# Revert a publication in a reused Azure DevOps repository

Use the canonical setup ownership journal created by the ownership lifecycle.
Select the exact acknowledged, uncovered `AdoRepositoryPublication` operation.
Review the Azure DevOps organization, project, repository, ref, before and
published commits, and path list. The command reads the existing journal under
its normal lock and verifies the destination against Azure DevOps using the
explicitly selected Azure CLI tenant and subscription. Git uses the verified
project and repository GUIDs in its HTTPS destination.

Run the plan from PowerShell 7.6 on the trusted setup host. Use Git and a
tenant-bound Azure CLI session with permission to read and normally contribute
to that exact branch.

```powershell
$target = @{
  ProjectRoot = '/absolute/path/to/deployed/project'
  EnvironmentName = 'reviewed-environment'
  TenantId = '<tenant-guid>'
  SubscriptionId = '<subscription-guid>'
  OperationId = '<journal-operation-guid>'
}
$plan = ./scripts/publication/Invoke-AdoPublicationReversion.ps1 @target
$plan | ConvertTo-Json -Depth 10
```

Preserve the reviewed tip and SHA-256 of the plan through the approval channel.
After approval, apply using those verified values.

```powershell
./scripts/publication/Invoke-AdoPublicationReversion.ps1 @target -Apply `
  -ExpectedTip '<reviewed-tip>' -ApprovedPlanHash '<approved-plan-hash>'
```

The operation creates one ordinary fast-forward commit with the inverse of
the publication's exact changed files. It preserves unrelated later commits and
leaves the adopted repository and ref in place, including for an initial
publication. Any later commit touching an owned path blocks automatic reversion.
A changed tip requires another review unless the exact previously attempted
revert is already present in the new history. The journal contains operation
metadata, file paths and Git object IDs. Keep credentials and file contents
outside it.

Before a push, the command records the exact approved tip, plan hash and
deterministic inverse commit in a sidecar beside the ownership journal under
its lifecycle lock. If a push fails or its result is uncertain, retain the plan
and checkpoint and inspect the exact ref. Applying the same reviewed tip and digest can verify the original
attempt if its exact commit is already present. Before completing an unresolved
receipt, the command verifies that the current ref still has the inverse's
exact file modes, blobs and absences and that no intervening commit touched a
publication path. Both planning and retry compare each merge with all its
parents and require separate review if the scanned range contains more than
32 merges. Unrelated later work can remain in place. If the approved tip is
unchanged, the same explicit command can resume the operation. If a conflict
remains, preserve the current ref, original approval and checkpoint. Review
the current tip and the paths changed since the inverse in a separate recovery
plan. Down stays blocked until the receipt can be resolved. Pending publication
records must be reconciled before using this command. Keep the receipt and plan
after success.

After reversion reports `Reverted`, run the normal protected down workflow if
resource teardown is intended. Its independent ownership checks still apply.
A pending or unresolved publication blocks down. This procedure requires no
branch-policy exception. Confirm branch-policy behavior in a separately
authorized disposable Azure DevOps project before relying on native operation.
