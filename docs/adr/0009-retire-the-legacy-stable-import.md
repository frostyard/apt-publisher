# 0009 — Retire the legacy stable import

- **Status:** Accepted
- **Date:** 2026-12-28

## Context

The one-time import of repogen's `stable` suite into `trixie` completed on
2026-10-02. `stable` is frozen for clients that still use it. Its indexes
still name versions since withdrawn from `trixie`. The importer does not
read the withdrawal batches, so running it again can restore those versions.

## Decision

Remove `.github/workflows/import-stable.yml` and `scripts/import-stable.sh`.
The configuration check refuses either path. The publisher no longer reads
or writes repogen's legacy indexes, pool files or public key. Leave those
files in place.

This amends four accepted decisions in part:

- **ADR-0001:** The import and its two-run manifest procedure are complete.
  There is no legacy writer path; rollbacks retain the full pool read-back.
- **ADR-0002:** The importer is no longer a caller of the one-component
  check, the publication transaction or the move-marker recovery. Publish
  and move still enforce the one-component rule; publish, withdraw,
  rollback and move still use the transaction and can settle a move marker
  when they reconcile its codename.
- **ADR-0007:** The import is no longer a path that skips the install
  canary. Publish and move still run it; rollback and withdraw do not.
- **ADR-0008:** The importer no longer bypasses the withdrawal batches.
  Moves still add no versions and do not read the batches. The publish
  block is unchanged; old publish reruns and rollbacks to snapshots that
  list withdrawn versions can still restore them.

## Consequences

New publications no longer have a path from the frozen suite. Clients that
still use `stable` see no change, and retiring the importer does not itself
withdraw any version or delete any pool file.

## Alternatives considered

- **Keep the manual import:** the migration is complete, and a repeat run
  can reintroduce versions withdrawn since the migration.

## References

- Amends in part: [ADR-0001](0001-aptly-single-writer.md),
  [ADR-0002](0002-two-components-per-codename.md),
  [ADR-0007](0007-install-new-packages-in-a-throwaway-container.md),
  [ADR-0008](0008-block-withdrawn-versions-from-publication.md)
- Shapes: [design overview](../design/overview.md),
  [operations runbook](../runbooks/operations.md#legacy-stable-suite),
  [security policy](../../SECURITY.md#scope),
  [configuration check](../../tests/check-config.sh)
- Organization decision: core
  [ADR-0055](https://github.com/frostyard/core/blob/main/docs/adr/0055-publish-debian-packages-through-the-apt-publisher.md)
- Evidence: [completed import run](https://github.com/frostyard/apt-publisher/actions/runs/37051548490)
