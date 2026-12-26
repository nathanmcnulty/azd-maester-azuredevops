# Endpoint binding inventory and owned cleanup

## Setup boundary for #37

The bootstrap snapshot uses the same endpoint name GET for planning, apply,
the fresh check before a binding PUT and independent readback. The name GET
and binding PUT response require HTTP 200, no redirect and one exact
JSON object. Reject any `Content-Range` or `x-ms-continuationtoken` header
by name regardless of casing or value, even on HTTP 200. The same header
rule applies to setup permission GETs for endpoints and repositories.
Duplicate keys at any depth and error or pagination members on the response are rejected,
even when the marker value is empty or null. A collection requires an array,
matching integer count if supplied and typed endpoint and project data.
Only a complete empty array can represent absence. The normal identity,
ownership, trust and complete reference comparisons still apply.

The PUT response supplies only a provisional ID. An incomplete or ambiguous
response or readback cannot complete the binding intent. Preserve pending
or conflict records for independent review. Do not retry or infer that a
write failed. Other created objects keep their initial ID checkpoints.
Neither this check nor the journal provides a conditional endpoint write.
The current route shapes have only synthetic offline evidence.

## Component handoff for owned down

The consumer has no supported interception point for the last permission
read before deletion. Both azd down wrappers call the pinned
`Invoke-MaesterDown.ps1`. The component internally resolves targets and
performs the final read and delete in `Invoke-MaesterOwnedCleanupPostDown`.
An earlier consumer precheck cannot protect that later response. There is
no transport or validation callback on this path.

The local `azd-components.lock.json` pins `maester-azd-hooks` 4.4.5 at
`d50af87ef8398f3850dbf91154ece1bcbfa4405b`. Request a reviewed component
change in `components/powershell/maester-azd-hooks/Maester-PreDownCleanup.psm1`
(current file SHA-256
`1123e37d36785039192cdc428fcd437738ddd776b4f47c7065423a1b3c01525b`).

1. In `Invoke-MaesterCleanupAdoRequest`, retain raw JSON specifically on the
   endpoint and repository pipeline-permission GETs. Require HTTP 200 and
   reject any continuation or `Content-Range` header by presence.
   Keep other routes, deletion statuses and independent absence checks separate.
2. Decode with the component's exact JSON object helper before any lossy
   conversion. In `Assert-MaesterCleanupPipelinePermissions`, reject
   `error`, `errors`, `continuationToken`, `nextLink` and `@odata.nextLink`
   by case-insensitive presence. Preserve exact resource type/ID, typed
   all-pipeline state, full unique positive numeric rows, existing broad
   dependency checks and deny handling.
3. Exercise both resource types through `Get-MaesterCleanupTarget` during
   predown, preview and final postdown revalidation. Include a clean preview
   followed by a partial read, null and empty markers, duplicate keys,
   malformed rows and wrong IDs. Assert no affected delete, no completion
   or generation reset, and retained evidence. Check unrelated 404 and
   successful deletion handling independently with synthetic fixtures.
4. Adopt only the reviewed component through the normal lock and vendor
   update, refresh affected permission evidence hashes and rerun the consumer
   down entrypoint tests. No component update is part of this correction.

The pinned guard still accepts a present null continuation member. Owned
cleanup remains unqualified for this case. Shared restoration remains
blocked. No restoration, extra grants, or new approval path is introduced.
