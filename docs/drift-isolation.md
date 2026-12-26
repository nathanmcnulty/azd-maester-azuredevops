# Approved drift isolation

The scheduled pipeline excludes native MT.1060 and its instances, clears any
inherited drift folder for the assessment, and restores the prior process value.

The manual runner accepts a separate approved drift invocation on Maester 3.0.0.
Both baseline and current manifests use schema 2.0, declare Maester 3.0.0, and
must match independently approved digests. The runner checks the connected Graph
and Azure targets, stages only checked data, and selects the shipped native
MT.1060 family. Each case must produce four exact instance results. A comparison
exception, unexpected test, or incomplete report blocks publication.

The drift invocation writes its compressed report to the configured private
archive. The scheduled latest report remains on the broad assessment. Email,
Web App publishing, and workspace artifacts are outside the separate drift lane.
The runner restores the process environment and cleans the stage before
publication. See [the input contract](drift-input-contract.md) and
[the offline checks](maester-300-qualification.md).
