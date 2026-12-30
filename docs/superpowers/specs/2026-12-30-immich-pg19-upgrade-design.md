# Immich CNPG PostgreSQL 19 upgrade — design

Status: draft PR; config/automation/runbook only. The live CNPG major upgrade
is not executed by this change and must not be merged until the pre-merge
checks in `docs/immich-pg19-major-upgrade-runbook.md` pass.

Implementation plan: `docs/superpowers/plans/2026-12-30-immich-pg19-upgrade.md`

## Purpose

Move the Immich CNPG cluster from PostgreSQL 18 on the monolithic
`ghcr.io/tensorchord/cloudnative-vectorchord` image to PostgreSQL 19 on the
CloudNativePG `standard-bookworm` image plus the maintained
`ghcr.io/pgsty/cnpg/vchord` extension image. Update the repo automation that
tracks and guards those images so a future Renovate bump cannot silently mount
the wrong PostgreSQL major, overwrite the current archive, or bypass the
manual extension-update/reindex step.

## Current state (verified 2026-12-30)

| Item | Current state |
|---|---|
| Immich app | `v4.0.1` server and `v4.0.1-openvino` ML, chart `0.14.0` |
| CNPG operator / plugin | `cloudnative-pg:1.31.0`, plugin-barman-cloud `v0.16.0` |
| Cluster | `immich/cluster.immich.yaml`: 2 instances, primary `immich-2`, healthy |
| Operand image | `ghcr.io/tensorchord/cloudnative-vectorchord:18-1.1.1` (Debian bookworm, PostgreSQL 18.6) |
| Extensions | `vchord=1.1.1`, `vector=0.8.3` (default available `0.8.6`), `cube`, `earthdistance`, `pg_stat_statements` |
| Barman | plugin `barman-cloud.cloudnative-pg.io`, `serverName: immich-pg18`, `s3://cnpg-immich/`, retention `90d`; daily backups completing |
| DB | `223 MB`; `immich-admin schema-check` reports migrations up to date and no schema drift |
| Repo guards | No Immich extension/serverName guard; Renovate tracks the old VectorChord tag format; Mergify excludes old `tensorchord` title patterns |

## Requirements and constraints

- Immich v4 supports PostgreSQL `>=14,<20` and VectorChord `>=0.4,<2`
  (pgvector `>=0.7,<2`). PG19 is optional in v4; Immich v5 is expected to
  deprecate PG <18.
- The current `ghcr.io/tensorchord/cloudnative-vectorchord` image has no PG19
  tags (latest PG tags are 18.x); upstream
  `tensorchord/cloudnative-vectorchord#115` is open and its maintainer points
  users to `pgsty/vchord`.
- `immich-charts` `0.14.0` recommends
  `ghcr.io/pgsty/cnpg/vchord`; its CloudNativePG example uses
  `ghcr.io/cloudnative-pg/postgresql:19.0-standard-trixie` with
  `ghcr.io/pgsty/cnpg/vchord:1.5.0-19`.
- The current operand image is Debian **bookworm**. CNPG in-place major
  upgrades (`pg_upgrade --link`) require source and target operands on the
  same distribution; use the bookworm PG19 tag rather than upstream's trixie
  example.
- CNPG 1.31 supports image-volume extensions and mounts both the old and new
  extension sets in the major-upgrade job. The cluster already satisfies the
  PostgreSQL/CNPG/Kubernetes requirements (WeKnora uses the same image-volume
  extension mechanism).
- `ghcr.io/pgsty/cnpg/vchord:1.5.0-19` is built by pgsty/vchord's own release
  workflow. It is a scratch image with the CNPG default layout (`/lib/vchord.so`,
  `/share/extension/`), requires at most GLIBC 2.34 (bookworm has 2.36), and
  contains the `vchord` update chain from `1.1.1` through `1.5.0`.
- VectorChord `1.5.0` supports PostgreSQL 15–19 and satisfies Immich's
  VectorChord range. The CNPG `standard` image includes pgvector, which vchord
  requires.
- The `pgsty/vchord` Kubernetes docs still say PGSTY does not publish a
  container image and show a build recipe; the published `pgsty/cnpg/vchord`
  tags are what `immich-charts` recommends and are produced by pgsty's own
  workflow. Using the published image is the chosen default; building our own
  extension image remains the fallback if supply-chain policy requires it.

## Approaches considered

| Approach | Decision and trade-off |
|---|---|
| Keep `tensorchord/cloudnative-vectorchord` and wait for PG19 | **Rejected.** No PG19 tags exist, upstream is dormant, and the maintainer recommends migrating away. |
| CNPG `standard-bookworm` + `pgsty/cnpg/vchord` extension image | **Chosen.** Matches Immich upstream chart recommendation; `standard` provides pgvector; only one extension image to track; bookworm matches the current operand for in-place `pg_upgrade`; default extension layout means no path overrides. |
| CNPG `minimal-bookworm` + separate `pgvector` extension image + `pgsty/cnpg/vchord` | **Rejected for this change.** More explicit and mirrors WeKnora, but adds a second extension image/tag whose PostgreSQL major and version must be kept in lockstep; not needed because `standard` already includes pgvector. Could be revisited if the standard image grows problematic. |
| Build a custom PostgreSQL 19 operand image with pgsty's `.deb` | **Rejected.** Adds an image build/rebuild pipeline for a one-time major upgrade; the official pgsty CNPG extension image is already the layout CNPG expects. Keep as fallback if the published image is unavailable or untrusted. |
| Dump/restore or logical replication instead of CNPG in-place `pg_upgrade` | **Rejected.** CNPG 1.31 supports in-place major upgrades and the prior PG17→18 upgrade used it successfully in ~5.5 min for a similarly small DB; restore remains the rollback path. |

## Decisions

### Cluster manifest (`immich/cluster.immich.yaml`)

Change the `Cluster` document only:

```yaml
  # renovate: datasource=docker depName=ghcr.io/cloudnative-pg/postgresql
  imageName: ghcr.io/cloudnative-pg/postgresql:19.0-standard-bookworm
  postgresql:
    ...
    shared_preload_libraries:
    - "vchord.so"
    extensions:
    - name: vchord
      image:
        # renovate: datasource=docker depName=ghcr.io/pgsty/cnpg/vchord
        reference: ghcr.io/pgsty/cnpg/vchord:1.5.0-19
  plugins:
  - enabled: true
    name: barman-cloud.cloudnative-pg.io
    isWALArchiver: true
    parameters:
      barmanObjectName: immich-s3
      # separate archive dir per PG major: pg_upgrade resets the timeline to 1
      # under a new system id and the plugin never splits archives across
      # majors, so post-upgrade timeline-1 WAL would clobber the pg18 archive
      serverName: immich-pg19
```

- Keep `shared_preload_libraries: ["vchord.so"]`, matching upstream
  `immich-charts` and the current manifest.
- Keep the extension image default paths; `pgsty/cnpg/vchord` uses CNPG's
  default `/lib` and `/share/extension` layout.
- Keep `Database` extension entries as `ensure: present` without version pins.
  The operator/runbook explicitly updates `vchord` and `vector` after
  `pg_upgrade`; pinning the Database version would also require a separate
  Renovate handling path for the version field vs the image tag.
- Do not change the `ObjectStore`, `ScheduledBackup`, retention, storage size,
  resource requests/limits, Istio labels/env, or the `Database` extension list
  (`cube`, `earthdistance`, `vector`, `vchord`).

### Renovate policy (`renovate.json`)

- Remove the obsolete `ghcr.io/tensorchord/cloudnative-vectorchord` rule and
  its tag-format description.
- Add an Immich CNPG group for `immich/cluster.immich.yaml` containing
  `ghcr.io/cloudnative-pg/postgresql` and `ghcr.io/pgsty/cnpg/vchord` so the
  operand and extension image bump together in one PR.
- Add a package rule for `ghcr.io/pgsty/cnpg/vchord` with regex versioning for
  tags of the form `VCMAJOR.VCMINOR.VCPATCH-PGMAJOR` (for example
  `1.5.0-19`). Map the PostgreSQL major to the `major` version component and
  the VectorChord semver to `minor`/`patch`/`build`, matching the old
  `PGMAJOR-VCMAJOR.VCMINOR.VCPATCH` ordering semantics:
  `regex:^(?<minor>\d+)\.(?<patch>\d+)\.(?<build>\d+)-(?<major>\d+)$`.
  This makes a PG-major tag change a Renovate `major` update and gives every
  vchord bump the `vchord-update` label, preventing auto-merge.
- Extend the existing `postgres-major` label rule to match both
  `ghcr.io/cloudnative-pg/postgresql` and `ghcr.io/pgsty/cnpg/vchord` major
  updates.
- Update the comments/descriptions that still reference the old
  `cloudnative-vectorchord` rule; keep the WeKnora grouping rules unchanged.

### Mergify policy (`.mergify.yml`)

- Remove the obsolete `tensorchord/cloudnative-vectorchord` title-regex
  exclusions.
- Add `-label=vchord-update` to the Renovate queue conditions with a comment
  that every vchord update needs manual `ALTER EXTENSION vchord UPDATE` and
  index reindexing.
- Keep `-label=postgres-major` as the guard for offline PG-major upgrades.
  All vchord updates remain excluded from auto-queue.

### Extension/version drift guard

Add `.ci/test/immich-extension-versions.sh` (default
`immich/cluster.immich.yaml`, optional path argument), analogous to the
WeKnora guard:

1. Read the PostgreSQL major from the `Cluster` `imageName` (`19`).
2. Require a `postgresql.extensions` entry named `vchord` with an image
   reference whose tag is `VERSION-PGMAJOR`; require its PG major to match the
   operand major and print the extension version.
3. Require `shared_preload_libraries` to include `vchord` or `vchord.so`.
4. Require a `Database` extension entry named `vchord` with `ensure: present`.
5. Require the barman plugin `serverName` to end in `-pg<PGMAJOR>`.

Add `.ci/test/immich-extension-versions-test.sh` that runs the guard against
the real cluster file (must pass) and against temporary copies mutated to
prove failures for: operand major mismatch, vchord image major mismatch,
missing preload library, and barman serverName mismatch. It uses `mktemp -d`
and removes the temp directory on exit.

Wire the guard/test into `.pre-commit-config.yaml` and add an
`immich-static-checks` Woodpecker step using the existing `alpine/k8s:1.38.0`
image (with the standard Renovate image annotation).

### Operator runbook

Add `docs/immich-pg19-major-upgrade-runbook.md` with:

- Pre-merge checks: cluster/operator health, latest barman backup success,
  immediate pre-change backup, restore drill (following the PG17→18 runbook),
  scratch validation of the PG19 operand + `pgsty/vchord` extension image if
  practical, confirmation of bookworm compatibility and the current archive
  name.
- Merge/upgrade expectations: ArgoCD auto-sync, CNPG offline `pg_upgrade
  --link`, both instances down during upgrade, replica re-cloned, expected
  outage ~5–10 minutes.
- Post-upgrade SQL: apply pg_upgrade's `update_extensions.sql` (including
  `pg_stat_statements` in all databases that have it and `ALTER EXTENSION
  vector UPDATE`), then run:

  ```sql
  ALTER EXTENSION vchord UPDATE TO '1.5.0';
  REINDEX INDEX face_index;
  REINDEX INDEX clip_index;
  ANALYZE;
  ```

- Verification: `immich-admin schema-check`, server startup/reindex logs,
  smart-search/face-search smoke queries, extension versions, WAL archiving
  under `serverName: immich-pg19`, fresh `immich-post-pg19-base` base backup,
  and ArgoCD/pod health.
- Rollback/cleanup: restore from the pre-change barman backup to a PG18
  cluster if the PG19 upgrade fails; keep the old
  `s3://cnpg-immich/immich-pg18/` archive untouched until PG19 is proven,
  then delete it manually; note the VolSync `immich-1` replica snapshot
  discontinuity after replica re-cloning.

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| PG18 operand and PG19 operand on different distros breaks in-place `pg_upgrade` | Use `19.0-standard-bookworm`, matching the current bookworm image; do not copy the upstream trixie example verbatim. |
| `vchord` extension image cannot load or is missing pgvector | Use `ghcr.io/pgsty/cnpg/vchord:1.5.0-19` with default layout; `standard` image supplies pgvector; verify `vchord.so`/glibc compatibility before merge; scratch restore test. |
| `pg_upgrade` fails or cluster is unhealthy | Pre-change backup + restore drill; if upgrade fails, restore pre-change backup to PG18; keep old archive separate under `immich-pg18`. |
| Barman archive overwrite under new timeline | Change `serverName` to `immich-pg19` in the same PR; verify archiving and take a fresh base backup before deleting old archive. |
| Extension catalog remains at 1.1.1 with 1.5.0 binaries | Run `ALTER EXTENSION vchord UPDATE TO '1.5.0'` + `REINDEX` after upgrade; verify `vchord` extversion = 1.5.0. |
| Renovate auto-merges a future PG-major or vchord bump | Group image/extension updates, label all vchord updates `vchord-update`, label PG-major updates `postgres-major`, and block both in Mergify; add CI guard. |
| `schema-check` false positive after pg_upgrade | Re-run `immich-admin schema-check`; known OID-collision false positive is documented in the PG18 runbook; distinguish new drift before acting. |
| VolSync snapshots a replica destroyed during upgrade | Treat barman as the authoritative backup; document snapshot discontinuity; do not rely on VolSync for rollback. |
| Live migration accidentally applied from a draft PR | Keep PR as draft; do not merge until runbook preconditions are satisfied; no live cluster commands in this implementation. |

## Out of scope

- Applying the manifest change to the live cluster or merging the draft PR.
- Changing Immich server/ML versions or the Helm chart; `immich/application.immich.yaml`
  remains unchanged.
- Changing VolSync, ObjectStore, retention, or backup bucket configuration.
- Upgrading WeKnora or any other CNPG cluster.
- Deleting the existing PG18 archive.
- Changing Istio policies, resource requests, or storage size.

## Validation

Static checks before opening the draft PR:

- `sh .ci/test/immich-extension-versions.sh` and its negative test script.
- `sh .ci/validate.sh` and `sh .ci/validate-pluto.sh`.
- `jq empty renovate.json`; YAML parse for `.mergify.yml` and manifests.
- Verify no references remain to the obsolete `tensorchord/cloudnative-vectorchord`
  rule/image, and that `vchord-update`/`postgres-major` rules and Mergify
  conditions are present.

Live verification after merge is defined in the runbook.
