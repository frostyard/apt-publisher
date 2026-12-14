# Tool behavior the publisher relies on

Index: [docs/README.md](../README.md).
Living document. Rationale: [ADR-0001](../adr/0001-aptly-single-writer.md),
[ADR-0003](../adr/0003-keep-the-newest-versions-of-a-producer.md),
[ADR-0004](../adr/0004-pin-the-signer-workflow-of-attested-producers.md).
Contracts: [specs/producer-interface.md](../specs/producer-interface.md).
Context: [overview.md](overview.md).

## Overview

The publisher drives aptly, rclone, apt, `gh`, Cloudflare and R2 through the
scripts in `scripts/`. Each fact below was verified against the pinned tool
and is the reason a script is written the way it is. Re-check these if a
pinned version changes (`mise.toml`, `mise.lock`).

## Design

### aptly 1.6.3

- It reads a local pool file only when a snapshot references a package the
  bucket lacks, so an object with the same MD5 is skipped.
- `publish switch`, `publish update` and `publish snapshot` call `Publish`
  before they update or add the publication in the database. A failed
  `Publish` leaves that database entry unchanged. For `publish update`, the
  staged source revision stays in the database.
- A failed `Publish` prints `ERROR: unable to publish:` on stderr and exits
  1. Only a failed `Publish` is an R2 error that a repeat can fix. Errors
  before `Publish` also leave the database unchanged, but must not retry.
  These include `unable to switch:`, `unable to update:` and signer
  initialization. `publish snapshot` also uses `unable to publish:` for
  snapshot-load errors before `Publish`; those have no transient marker.
  Retry only transient R2 errors on that line, never errors after `Publish`
  (`unable to save to DB:`).
- Re-publication (`publish switch` and `publish update`) writes indexes with
  a `.tmp` suffix, then renames them at the end (`deb/publish.go`,
  `rePublishing`). A first `publish snapshot` writes final names directly;
  nothing is live yet. Pool uploads skip objects with the same MD5.
  Repeating the same publish command with the same snapshots converges, as
  pending-marker recovery does. `publish source add/update` change the
  database before publication; repeating the whole staging path is not safe.
- S3 uploads are a single `PutObject` with `Md5` metadata. That is why
  `verify --deep` can trust the R2 ETag as the MD5.
- A database-only state (no pool) broke the import-then-publish flow and
  failure recovery, which is why the state bucket also holds the pool.
- `aptly snapshot show` exits 1 once the snapshot's source repository has
  been dropped. Use `snapshot_exists`, which is `snapshot list -raw`.
- aptly writes `snapshot list` one line per `write` call. Piped into
  `grep -q` under `pipefail`, aptly could die of SIGPIPE, so an existing
  snapshot was reported missing: 107 of 300 calls with both processes on one
  CPU. It surfaced as an intermittent CI failure, "no snapshot named
  forky-...". `snapshot_exists` now reads the whole list first. Do the same
  with any reader of aptly output that stops early.
- `aptly repo drop -force` keeps snapshots.
- `repo create NAME from snapshot S` rebuilds a repo from a snapshot.
- aptly's `Packages` stanzas do not put `Architecture` after `Version`, so
  parse whole stanzas (paragraph mode, as `stanzas_tsv` does).
- `publish switch -skip-cleanup` never deletes pool files. Without it, aptly
  deletes unreferenced files under `pool/main` at the prefix.

### rclone 1.76.1

- rclone's high-level `--retries` (default 3) repeats sync, copy and move
  operations. Other commands, such as `cat` and `lsf`, get only low-level
  retries (`--low-level-retries`, default 10), typically for one HTTP
  request. The aptly retry helper does not wrap rclone. The local
  `rclone help flags` confirms both defaults; the installed `rclone.1`
  manual describes high-level retries as repeating the entire sync. Both
  were re-checked against 1.76.1 on 2026-12-14.
- `rclone serve s3` quirks (tests only): it livelocks intermittently with
  `--dir-cache-time 0s`, so keep the default; auth keys `AK,SK` were
  rejected, while `testaccesskey,testsecretkey123` works. Re-checked on
  1.76.1: `AK,SK` still gets `InvalidAccessKeyId`, the long test key still
  works, and the intermittent livelock was not reproduced in that pass.

### apt

- `apt-get download` over `file://` verifies hashes, which is why the canary
  corruption test is meaningful.
- In a `debian:trixie` container (apt 3.0, `sqv`), apt reads a `Signed-By`
  keyring as its `_apt` user: a mode 0600 keyring fails with "Permission
  denied" and the source counts as unsigned. The install canary writes it
  with mode 0644 (seen on 2026-11-13).
- The `debian:trixie` and `debian:forky` images have no `ca-certificates`,
  so an `https` source fails until it is installed from the Debian archive.
  They ship a `policy-rc.d` that exits 101; the install canary writes its own
  anyway.
- A `postinst` that runs `systemctl` without a guard fails in a container
  where systemd is not PID 1 ("System has not been booted with systemd").
  The install canary therefore fails such a package (`kapsule` 0.1.1 on
  2026-11-13).

### gh

- `gh attestation verify` prints nothing when stdout is not a terminal; only
  the exit status matters. On updex v2.0.1, the genuine `.deb` gives 0, while
  a tampered copy or the wrong `--source-ref` tag gives 1.

### actionlint 1.7.12

- The pinned 1.7.12 still rejects the concurrency `queue` key with
  `unexpected key "queue" for "concurrency" section`, hence the ignore in
  `.github/actionlint.yaml`. Re-checked with a workflow that sets
  `queue: max` on 2026-12-14.

### shellcheck 0.12.0

- 0.12.0 adds SC2336 (`cp -r` is implementation-defined; use `cp -R`) and
  SC2337 (a `grep -q` pipeline under `pipefail` races with SIGPIPE; give
  grep a here-string or process substitution instead). `make lint` runs it
  on every script, so the tests use `cp -R` and scripts avoid piping into
  `grep -q`.

### jq 1.8.2

- 1.8.2 is a security patch over 1.8.1. The filters the scripts and checks
  use (`-n --arg`, `-r`, `-e`, `@tsv`, `// empty`, `$ARGS.positional`) keep
  their behaviour under the gate on 2026-12-14.

### Cloudflare

- An active token without Cache Purge on the zone gets "Authentication
  error", not a permission error. `check-secrets.sh` reports the token's
  status alongside it to tell the cases apart.
- The zone accepts a purge of 30 URLs in one request.
- `repository.frostyard.org` serves any bucket prefix: `/debian-test/`
  worked with no setup.
- Without a rule, every response was `cf-cache-status: DYNAMIC`, the
  immutable `by-hash` indexes included (checked 2026-10-02).
- Cloudflare's "Ignore cache-control header and use this TTL" applies to
  every status code. A 404 is cached for the full TTL unless a Status code
  TTL exempts it. Status code TTLs accept `no-store` and work on every plan.

### R2

- aptly's S3 publishing works with `region: auto` and `acl: none`, and
  rclone's `Cloudflare` provider restores and saves the state.
- `verify --deep` passed against real R2, so R2 ETags are MD5s for aptly's
  uploads.

### Review history

A Codex review raised five findings plus one gap. All six were reproduced
against the local S3 setup before fixing, and each fix has a test in
`tests/run.sh`:

| Finding | Fix | Test (search tests/run.sh) |
| --- | --- | --- |
| Default concurrency queue cancels pending runs | `queue: max` on all writer workflows, enforced by `tests/check-config.sh`; nightly report-only audit | `check-config.sh`; "the audit reports an unpublished release" |
| Older DB silently drops newer packages | `reconcile_state`: bucket package set must equal the DB's published or pending snapshot | "an older database is refused" |
| Rollback undone by the next unrelated release | `rebuild_repo` from the snapshot during rollback | "the rollback survives an unrelated publication" |
| Import publishes leftovers in `--work` | Add exact manifest paths; two-run import pinned by manifest SHA256 | "import ignores files outside the manifest" |
| Interrupted first publication cannot be retried | Pending marker in `txn/` before publish; reconcile completes it | "retrying converges", "another producer's run completes it" |
| Verify checks metadata only | Per-package SHA256 on publish, `--deep` MD5 of the whole pool, apt canary through the public URL | "verify checks a named package's bytes", "deep verify finds...", "the canary refuses..." |

The check names above are in `tests/run.sh`, which `make verify` runs.

## Operational notes

- A pinned tool upgrade is a change to the publishing path: it touches
  `mise.toml` and `mise.lock`, which are on the risk path list. Run
  `make verify` and, for aptly or rclone, the R2 trial in
  [runbooks/operations.md](../runbooks/operations.md).

## References

- Rationale: [ADR-0001](../adr/0001-aptly-single-writer.md),
  [ADR-0003](../adr/0003-keep-the-newest-versions-of-a-producer.md),
  [ADR-0004](../adr/0004-pin-the-signer-workflow-of-attested-producers.md)
- Context: [overview.md](overview.md)
- Contracts: [specs/producer-interface.md](../specs/producer-interface.md)
