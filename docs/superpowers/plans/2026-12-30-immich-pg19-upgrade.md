# Immich CNPG PostgreSQL 19 Upgrade Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Prepare the Immich CNPG cluster and repo automation for an in-place PostgreSQL 18 → 19 upgrade using the CNPG `standard-bookworm` operand and `pgsty/cnpg/vchord:1.5.0-19`, with drift guards and an operator runbook, delivered in one draft PR.

**Architecture:** Change only `immich/cluster.immich.yaml` to the PG19 operand image, attach `pgsty/cnpg/vchord` as a CNPG image-volume extension, and rename the barman `serverName` to `immich-pg19`. Add a CI/pre-commit guard and tests for image/extension/serverName drift, update Renovate/Mergify policy for the new `VERSION-PGMAJOR` tag format, and document pre-merge/post-upgrade steps. No live cluster changes are executed in this PR.

**Tech Stack:** ArgoCD/CNPG v1 (`postgresql.cnpg.io/v1`), CloudNativePG 1.31 image-volume extensions, `ghcr.io/cloudnative-pg/postgresql:19.0-standard-bookworm`, `ghcr.io/pgsty/cnpg/vchord:1.5.0-19`, barman-cloud plugin, Renovate JSON rules, Mergify, Woodpecker, pre-commit, kubeconform/pluto/yq/jq.

**Spec:** `docs/superpowers/specs/2026-12-30-immich-pg19-upgrade-design.md`. Read it first; this plan implements its decisions.

**Status:** implementation complete on branch `feat/immich-pg19-upgrade`; draft PR opening is tracked in Task 4 Step 4.

## Execution record

- **Branch/worktree:** `feat/immich-pg19-upgrade` in `.worktrees/immich-pg19-upgrade` (based on `origin/main` `5cd51f7`).
- **Commits:**
  - `767d5bd` — `feat(immich): prepare CNPG PostgreSQL 19 upgrade` (Task 1).
  - `7d48d04` — `ci(immich): run PG19 extension drift guard` (Task 2).
  - `9c3b130` — `chore(ci): track pgsty vchord and guard Immich CNPG upgrades` (Task 3).
  - `e0c7160` — `docs(immich): add PG19 upgrade runbook` (Task 4).
- **Draft PR:** [#2137](https://github.com/nijave/vmubtkube-a/pull/2137) (`feat/immich-pg19-upgrade`, draft).
- **Implementation correction:** the guard also requires the `Database` `vchord` entry to have `ensure: present` (per the design spec); the plan's sample script below has been updated to match. No other command/assertion corrections were needed.
- **Verification (orchestrator re-run):**
  - `sh .ci/test/immich-extension-versions.sh` — exit 0; all five `ok:` lines (PG major 19, vchord 1.5.0 for PG19, preload, Database vchord, barman serverName `immich-pg19`).
  - `sh .ci/test/immich-extension-versions-test.sh` — exit 0; real manifest passes and all four negative fixtures rejected for the expected reasons.
  - `jq empty renovate.json` and `yq -e '.' .mergify.yml >/dev/null` — exit 0; Task 3 jq policy assertion printed `true`; `vchord-update`/`postgres-major` labels present; no `tensorchord/cloudnative-vectorchord` refs in `renovate.json`/`.mergify.yml`.
  - `yq -e '.steps.immich-static-checks.commands | length == 2' .woodpecker.yaml` — printed `true`; pre-commit `immich-extension-versions` hook query exited 0.
  - `sh .ci/validate.sh` (repo cache/schema mirror paths) — `All manifests valid.` (hand-written: 743 resources in 274 files, 742 valid, 0 invalid, 0 errors, 1 skipped; all kustomize overlays and vendored bases valid).
  - `sh .ci/validate-pluto.sh` (repo cache/schema mirror paths) — `No removed APIs for target version.`
  - `sh .ci/test/weknora-extension-versions.sh` — unchanged and passes.
  - `git diff --check` — exit 0.
- **Live migration:** intentionally not executed. No kubectl mutations, manifest applies, merges, or pushes to `main` were performed. Task 4 Step 4 opens the single draft PR.

## Global Constraints

- **Draft only:** Do not merge, apply to the cluster, run `kubectl apply`, edit live secrets, or create migration jobs. All work stays in the git worktree on branch `feat/immich-pg19-upgrade` off `origin/main`; open one draft PR only.
- **Exact target values:**
  - `imageName: ghcr.io/cloudnative-pg/postgresql:19.0-standard-bookworm`
  - `postgresql.shared_preload_libraries: ["vchord.so"]`
  - `postgresql.extensions` entry `vchord` with `image.reference: ghcr.io/pgsty/cnpg/vchord:1.5.0-19` (default paths, no overrides)
  - barman plugin `serverName: immich-pg19`
  - Keep `Database` extension entries (`cube`, `earthdistance`, `vector`, `vchord`) as `ensure: present` with no version pins.
- **Scope:** Modify only `immich/cluster.immich.yaml`, `renovate.json`, `.mergify.yml`, `.ci/test/immich-extension-versions.sh`, `.ci/test/immich-extension-versions-test.sh`, `.pre-commit-config.yaml`, `.woodpecker.yaml`, and `docs/immich-pg19-major-upgrade-runbook.md` (plus this plan's checkboxes/record). Leave `immich/application.immich.yaml`, ObjectStore/ScheduledBackup, resources, storage, Istio labels/env, and all other clusters untouched.
- **Old-image cleanup:** Remove the obsolete `ghcr.io/tensorchord/cloudnative-vectorchord` Renovate rule and Mergify title exclusions. Do not leave references to the old image except historical docs outside this plan's files.
- **Labels:** Every `ghcr.io/pgsty/cnpg/vchord` update gets label `vchord-update`; PG-major updates of either `ghcr.io/cloudnative-pg/postgresql` or `ghcr.io/pgsty/cnpg/vchord` get `postgres-major`; Mergify must not auto-queue either. Remove the old tensorchord title exclusions.
- **Secrets:** Never print, save, or commit secrets. Runbook commands reference `kubectl`/`psql` without embedding credentials.
- **Validation:** Stage explicit paths only; use the existing cached chart/schema paths when running repo validators locally (`KUBECONFORM_CACHE=... SCHEMA_MIRROR=... sh .ci/validate.sh`). Do not run `git commit`, `git push`, or `gh` inside an implementer run; the orchestrator commits and opens the PR.

## Review Focus

1. **PG19 operand and extension image mismatch:** if the target image tag is bookworm but the extension tag is `1.5.0-18` (or the operand tag says 18.x), the in-place upgrade cannot start or `vchord.so` is built for another major. `.ci/test/immich-extension-versions.sh` checks the PG major in both tags and `.ci/test/immich-extension-versions-test.sh` exercises mismatch rejection.
2. **Barman archive collision:** if `serverName` stays `immich-pg18`, post-upgrade timeline-1 WAL can overwrite the PG18 archive. The guard checks `serverName` ends in `-pg19`; the runbook requires a fresh base backup after upgrade.
3. **Renovate/Mergify silently auto-merging a vchord or next PG-major bump:** the new tag format has the PG major as the suffix; wrong versioning/labels can let Renovate trigger an unreviewed PG-major upgrade off-hours. Verify the `vchord-update` and `postgres-major` labels/rules and Mergify exclusions.
4. **Extension preload/paths regression:** `shared_preload_libraries` must still load `vchord.so`, and the extension image must use CNPG default `/lib` + `/share/extension` paths (no legacy tensorchord path overrides). The guard checks preload; runbook validates post-upgrade `extversion` and server startup.
5. **Operator skips post-upgrade extension/reindex SQL:** `Database` leaves `ensure: present` without versions, so post-upgrade `ALTER EXTENSION vchord UPDATE TO '1.5.0'` plus index reindexing and `immich-admin schema-check` are mandatory. The runbook spells out exact SQL and verification commands, and the draft PR description must highlight this.

---

## File Structure

| File | Responsibility |
|---|---|
| `immich/cluster.immich.yaml` | PG19 CNPG operand, `pgsty/cnpg/vchord` image-volume extension, `serverName: immich-pg19` |
| `.ci/test/immich-extension-versions.sh` | Guard: imageName PG major, vchord extension tag PG major, preload library, Database vchord presence, barman serverName suffix |
| `.ci/test/immich-extension-versions-test.sh` | Self-test: real file passes; temp copies mutated for each guard failure mode fail with clear messages |
| `.pre-commit-config.yaml` | Local hook running the guard/test when `immich/cluster.immich.yaml` or guard files change |
| `.woodpecker.yaml` | `immich-static-checks` step running the guard and self-test in CI |
| `renovate.json` | Remove obsolete tensorchord rule; add Immich CNPG group, pgsty regex versioning, `vchord-update` label, extended `postgres-major` rule |
| `.mergify.yml` | Remove old title regexes; block `vchord-update` and `postgres-major` labels from Renovate auto-queue |
| `docs/immich-pg19-major-upgrade-runbook.md` | Operator pre-merge, post-merge SQL, verification, rollback, and archive cleanup runbook |

---

## Task 1: Update the Immich CNPG manifest and add the extension/version guard

**Files:**
- Modify: `immich/cluster.immich.yaml`
- Create: `.ci/test/immich-extension-versions.sh`
- Create: `.ci/test/immich-extension-versions-test.sh`

**Interfaces:**
- Consumes: existing CNPG `Cluster/immich` and `Database/postgres-immich` documents in `immich/cluster.immich.yaml`; repo `yq` (mikefarah v4 syntax) and POSIX `sh`.
- Produces: `.ci/test/immich-extension-versions.sh [cluster-file]`, exit 0 on matching PG19 configuration and non-zero with `FAIL:` lines on mismatch; `.ci/test/immich-extension-versions-test.sh`, exit 0 only if the real file passes and the four negative fixtures fail.

- [x] **Step 1: Write the guard script and failing self-test**

Create executable `.ci/test/immich-extension-versions.sh` with this behavior:

```sh
#!/bin/sh
# Fail when the Immich CNPG Cluster's PostgreSQL major, vchord extension image,
# preload library, Database entry, or barman serverName disagree.
# Run: sh .ci/test/immich-extension-versions.sh [cluster-file]
set -eu
cd "$(dirname "$0")/../.."
f=${1:-immich/cluster.immich.yaml}
rc=0

image=$(yq ea 'select(.kind == "Cluster") | .spec.imageName' "$f")
major=$(printf '%s\n' "$image" | sed -nE 's/^.*:([0-9]+)(\.[0-9]+)*(-[a-z0-9-]+)?$/\1/p')
if [ -z "$major" ]; then
  echo "FAIL: cannot read the PostgreSQL major from imageName '$image'" >&2
  exit 1
fi
echo "ok: imageName PostgreSQL major $major"

ref=$(yq ea 'select(.kind == "Cluster") | .spec.postgresql.extensions[] | select(.name == "vchord") | .image.reference' "$f")
ext_version=$(printf '%s\n' "$ref" | sed -nE 's/^.*:([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)$/\1/p')
ext_major=$(printf '%s\n' "$ref" | sed -nE 's/^.*:([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)$/\2/p')
if [ -z "$ext_version" ] || [ -z "$ext_major" ]; then
  echo "FAIL: cannot read vchord extension image reference '$ref'" >&2
  rc=1
elif [ "$ext_major" != "$major" ]; then
  echo "FAIL: vchord image '$ref' is for PostgreSQL '$ext_major' but imageName is $major" >&2
  rc=1
else
  echo "ok: vchord $ext_version for PostgreSQL $major"
fi

preload=$(yq ea 'select(.kind == "Cluster") | .spec.postgresql.shared_preload_libraries[]' "$f" | tr '\n' ' ')
case " $preload " in
  *" vchord "*|*" vchord.so "*)
    echo "ok: vchord is in shared_preload_libraries" ;;
  *)
    echo "FAIL: shared_preload_libraries does not include vchord" >&2
    rc=1 ;;
esac

db_ext=$(yq ea 'select(.kind == "Database") | .spec.extensions[] | select(.name == "vchord") | .name' "$f")
db_ensure=$(yq ea 'select(.kind == "Database") | .spec.extensions[] | select(.name == "vchord") | .ensure' "$f")
if [ "$db_ext" != "vchord" ] || [ "$db_ensure" != "present" ]; then
  echo "FAIL: Database does not declare the vchord extension with ensure: present" >&2
  rc=1
else
  echo "ok: Database vchord extension declared"
fi

server=$(yq ea 'select(.kind == "Cluster") | .spec.plugins[] | select(.name == "barman-cloud.cloudnative-pg.io") | .parameters.serverName' "$f")
case "$server" in
  *-pg"$major")
    echo "ok: barman serverName $server" ;;
  *)
    echo "FAIL: barman serverName '$server' does not end in -pg$major" >&2
    rc=1 ;;
esac

exit "$rc"
```

Create executable `.ci/test/immich-extension-versions-test.sh` that:

1. Resolves `tmp=$(mktemp -d)` with `trap 'rm -rf "$tmp"' EXIT`.
2. Runs `sh .ci/test/immich-extension-versions.sh` against the real file and requires exit 0.
3. Defines a helper `expect_fail` that runs the guard against a temp copy and requires non-zero exit plus output matching a specific failure phrase.
4. Copies `immich/cluster.immich.yaml` to `$tmp/...` and produces four failing fixtures:
   - `sed 's|postgresql:19.0-standard-bookworm|postgresql:18.6-standard-bookworm|'` → guard reports PG major mismatch between imageName and vchord extension.
   - `sed 's|pgsty/cnpg/vchord:1.5.0-19|pgsty/cnpg/vchord:1.5.0-18|'` → guard reports vchord image built for PostgreSQL 18 but imageName is 19.
   - `sed 's|"vchord.so"|"other.so"|'` → guard reports shared_preload_libraries missing vchord.
   - `sed 's|serverName: immich-pg19|serverName: immich-pg18|'` → guard reports serverName does not end in `-pg19`.
5. Exits 0 only when the real file passes and all four fixtures fail for the expected reason.

- [x] **Step 2: Run the self-test and confirm it fails on the current manifest**

Run: `sh .ci/test/immich-extension-versions-test.sh`
Expected before the manifest change: FAIL because `immich/cluster.immich.yaml` still points at `tensorchord/cloudnative-vectorchord:18-1.1.1`, has no `postgresql.extensions` vchord entry, and still has `serverName: immich-pg18`.

- [x] **Step 3: Update `immich/cluster.immich.yaml`**

Modify only the `Cluster` document in `immich/cluster.immich.yaml`:

- Replace the old Renovate annotation and `imageName` with:

  ```yaml
    # renovate: datasource=docker depName=ghcr.io/cloudnative-pg/postgresql
    imageName: ghcr.io/cloudnative-pg/postgresql:19.0-standard-bookworm
  ```

- Under `spec.postgresql`, keep the existing `parameters`, `shared_preload_libraries`, and add:

  ```yaml
      extensions:
        - name: vchord
          image:
            # renovate: datasource=docker depName=ghcr.io/pgsty/cnpg/vchord
            reference: ghcr.io/pgsty/cnpg/vchord:1.5.0-19
  ```

- Change barman plugin parameter `serverName: immich-pg18` to `serverName: immich-pg19` and update the preceding comment's `pg17 archive` wording to `pg18 archive`, keeping the explanation that `serverName` tracks the current PG major.

Leave `shared_preload_libraries: ["vchord.so"]`, `Database` extensions, `ObjectStore`, `ScheduledBackup`, instances, storage, resources, and all other documents unchanged.

- [x] **Step 4: Run the guard and self-test until green**

Run:

```sh
sh .ci/test/immich-extension-versions.sh
sh .ci/test/immich-extension-versions-test.sh
```

Expected: guard prints `ok: imageName PostgreSQL major 19`, `ok: vchord 1.5.0 for PostgreSQL 19`, `ok: vchord is in shared_preload_libraries`, `ok: Database vchord extension declared`, `ok: barman serverName immich-pg19` and exits 0; self-test exits 0.

- [x] **Step 5: Validate the manifest and commit Task 1**

Run with the repo cache/schema paths:

```sh
git -C /home/nick/Documents/workspace/infra/k8s-manifests/vmubtkube-a/.worktrees/immich-pg19-upgrade diff --check
env KUBECONFORM_CACHE=/home/nick/Documents/workspace/infra/k8s-manifests/vmubtkube-a/.tmp/kubeconform-cache \
  SCHEMA_MIRROR=/home/nick/Documents/workspace/infra/k8s-manifests/vmubtkube-a/.tmp/schemas \
  sh .ci/validate.sh
```

Expected: `All manifests valid.` Commit with explicit paths:

```sh
git add immich/cluster.immich.yaml .ci/test/immich-extension-versions.sh .ci/test/immich-extension-versions-test.sh
git commit -m "feat(immich): prepare CNPG PostgreSQL 19 upgrade"
```

---

## Task 2: Wire the Immich guard into pre-commit and Woodpecker

**Files:**
- Modify: `.pre-commit-config.yaml`
- Modify: `.woodpecker.yaml`

**Interfaces:**
- Consumes: `.ci/test/immich-extension-versions.sh` and `.ci/test/immich-extension-versions-test.sh` from Task 1.
- Produces: local pre-commit hook `immich-extension-versions` and CI step `immich-static-checks` that run both scripts.

- [x] **Step 1: Add the pre-commit hook**

In `.pre-commit-config.yaml`, after the existing `weknora-extension-versions` hook, add a local hook:

```yaml
      - id: immich-extension-versions
        name: Immich CNPG image, vchord extension, and serverName match PG major (no network)
        entry: sh .ci/test/immich-extension-versions-test.sh
        language: system
        files: ^(immich/cluster\.immich\.yaml|\.ci/test/immich-extension-versions(-test)?\.sh)$
        pass_filenames: false
```

The hook runs the self-test (which runs the real guard plus negative fixtures) and is fast/no-network.

- [x] **Step 2: Add the Woodpecker step**

In `.woodpecker.yaml`, add an `immich-static-checks` step after the existing `weknora-static-checks` step (keeping all existing steps unchanged):

```yaml
  immich-static-checks:
    # renovate: datasource=docker depName=alpine/k8s
    image: alpine/k8s:1.38.0
    commands:
      - sh .ci/test/immich-extension-versions.sh
      - sh .ci/test/immich-extension-versions-test.sh
```

- [x] **Step 3: Verify hook/CI wiring**

Run:

```sh
sh .ci/test/immich-extension-versions.sh
sh .ci/test/immich-extension-versions-test.sh
yq -e '.steps.immich-static-checks.commands | length == 2' .woodpecker.yaml
yq -e '.repos[] | .hooks[] | select(.id == "immich-extension-versions")' .pre-commit-config.yaml
```

Expected: both scripts exit 0; yq checks return `true`/printed hooks without errors. Commit explicit paths:

```sh
git add .pre-commit-config.yaml .woodpecker.yaml
git commit -m "ci(immich): run PG19 extension drift guard"
```

---

## Task 3: Update Renovate and Mergify policy for the new vchord image

**Files:**
- Modify: `renovate.json`
- Modify: `.mergify.yml`

**Interfaces:**
- Consumes: Task 1 image references (`ghcr.io/cloudnative-pg/postgresql:19.0-standard-bookworm` and `ghcr.io/pgsty/cnpg/vchord:1.5.0-19`) and annotations.
- Produces: JSON/YAML rules that group Immich CNPG updates, apply `vchord-update` to every vchord bump, apply `postgres-major` to PG-major bumps of either image, and keep both labels blocked in Mergify.

- [x] **Step 1: Replace the old VectorChord rule and add Immich grouping**

In `renovate.json`:

- In the `packageRules` list, insert an Immich group rule near the WeKnora CNPG group:

  ```json
  {
    "description": "Immich CNPG: bump the PostgreSQL operand and pgsty vchord extension images together; the extension guard and runbook require the image, extension major, and barman serverName to stay aligned.",
    "matchFileNames": ["immich/cluster.immich.yaml"],
    "matchPackageNames": [
      "ghcr.io/cloudnative-pg/postgresql",
      "ghcr.io/pgsty/cnpg/vchord"
    ],
    "groupName": "immich-postgres"
  }
  ```

- Change the existing `postgres-major` rule to match both packages and update its description (replace "see the cloudnative-vectorchord rule" wording):

  ```json
  {
    "description": "PostgreSQL major bumps on any CNPG cluster are offline pg_upgrades, not rolling restarts: extension images must match the new major, the barman serverName must change in the same PR, and the cluster needs a fresh base backup afterwards. The postgres-major label keeps Mergify from auto-queueing them.",
    "matchPackageNames": ["ghcr.io/cloudnative-pg/postgresql", "ghcr.io/pgsty/cnpg/vchord"],
    "matchUpdateTypes": ["major"],
    "labels": ["postgres-major"]
  }
  ```

- Remove the obsolete `cloudnative-vectorchord` package rule under the versioning rules and replace it with:

  ```json
  {
    "description": "pgsty/cnpg/vchord tags are VCMAJOR.VCMINOR.VCPATCH-PGMAJOR (e.g. 1.5.0-19); default docker versioning treats the PG-major suffix as a compatibility suffix, so map all four components with the PG major in the Renovate `major` slot (consistent with the old PGMAJOR-VCMAJOR.VCMINOR.VCPATCH mapping). Every vchord bump needs manual ALTER EXTENSION vchord UPDATE + REINDEX, so label all of them `vchord-update`; PG-major bumps are also labeled `postgres-major`.",
    "matchPackageNames": ["ghcr.io/pgsty/cnpg/vchord"],
    "versioning": "regex:^(?<minor>\\d+)\\.(?<patch>\\d+)\\.(?<build>\\d+)-(?<major>\\d+)$",
    "labels": ["vchord-update"]
  }
  ```

- Check for any lingering `tensorchord`/`cloudnative-vectorchord` references in `renovate.json` (should be none except optionally unchanged historical docs; comments that describe old rule must be updated).

- [x] **Step 2: Update `.mergify.yml` exclusions**

Replace the old tensorchord title-regex block with a label-based block:

```yaml
      # Never auto-queue vchord extension bumps: every VectorChord update needs
      # manual ALTER EXTENSION vchord UPDATE + REINDEX, and PG-major bumps are
      # offline pg_upgrades (also blocked by the postgres-major label below).
      - -label=vchord-update
      # Istio minor/major chart bumps need a human; patch bumps auto-queue.
      - -label=istio-minor
      # PostgreSQL major bumps are offline pg_upgrades that need extension
      # images and the barman serverName changed with them (renovate.json).
      - -label=postgres-major
```

Keep the queue rule and all other conditions unchanged.

- [x] **Step 3: Validate JSON/YAML and policy assertions**

Run:

```sh
jq empty renovate.json
yq -e '.' .mergify.yml >/dev/null
jq -e '
  ([.packageRules[] | select(.groupName == "immich-postgres")] | length == 1) and
  ([.packageRules[] | select(.matchPackageNames? | type == "array" and index("ghcr.io/pgsty/cnpg/vchord")) | select(.labels? // [] | index("vchord-update"))] | length == 1) and
  ([.packageRules[] | select(.labels? // [] | index("postgres-major")) | .matchUpdateTypes? // [] | index("major")] | all)
' renovate.json
grep -q -- '-label=vchord-update' .mergify.yml
grep -q -- '-label=postgres-major' .mergify.yml
! grep -R 'tensorchord/cloudnative-vectorchord' renovate.json .mergify.yml
```

Expected: all commands exit 0, JSON/YAML valid, assertions true, no old tensorchord references. Commit explicit paths:

```sh
git add renovate.json .mergify.yml
git commit -m "chore(ci): track pgsty vchord and guard Immich CNPG upgrades"
```

---

## Task 4: Add the operator runbook and run final verification

**Files:**
- Create: `docs/immich-pg19-major-upgrade-runbook.md`
- Modify: `docs/superpowers/plans/2026-12-30-immich-pg19-upgrade.md` (check off completed steps and record verification)

**Interfaces:**
- Consumes: Task 1 manifest, Task 2 guard, Task 3 Renovate/Mergify rules, and existing PG18 runbook `docs/immich-pg18-major-upgrade-2026-08-15.md`.
- Produces: operator runbook with pre-merge, post-merge, verification, rollback, and cleanup steps; checked plan and final validation evidence.

- [x] **Step 1: Write `docs/immich-pg19-major-upgrade-runbook.md`**

Document these sections with exact commands and expected observations:

1. **Scope and warning:** This change performs an offline CNPG `pg_upgrade --link` from PG18 to PG19; do not merge until pre-merge checks pass and the window is scheduled.
2. **Pre-merge checks:** confirm CNPG `1.31.0`; latest daily barman backup `completed`; `immich-admin schema-check` clean; capture pre-change values (`imageName`, `serverName`, ext versions); verify `ghcr.io/cloudnative-pg/postgresql:19.0-standard-bookworm` and `ghcr.io/pgsty/cnpg/vchord:1.5.0-19` are pullable; confirm bookworm distro match; create immediate pre-change `Backup` `immich-pre-pg19` (plugin/barman) and run restore drill into scratch cluster following `docs/immich-pg18-major-upgrade-2026-08-15.md`, then delete scratch cluster/PVC. Do not delete the existing `immich-pg18` archive.
3. **Merge and upgrade:** after merge, Argo syncs; CNPG stops both instances and runs `pg_upgrade --link`; watch `kubectl -n immich get cluster immich -w` and upgrade job/pods; expect ~5–10 min outage, then replica re-clone; verify new operand image and `serverName: immich-pg19`.
4. **Post-upgrade SQL:** run against the primary (`kubectl -n immich exec immich-2 -c postgres -- psql -U postgres -d immich` or discovered primary): apply pg_upgrade's `update_extensions.sql`/`ALTER EXTENSION vector UPDATE;` and `pg_stat_statements` updates in every database that has them, then:

   ```sql
   ALTER EXTENSION vchord UPDATE TO '1.5.0';
   REINDEX INDEX face_index;
   REINDEX INDEX clip_index;
   ANALYZE;
   ```

   Verify `SELECT extversion FROM pg_extension WHERE extname IN ('vchord','vector');` and confirm vector search queries work (remember `SET vchordrq.probes=N` for manual psql).
5. **Post-upgrade backups/verification:** create immediate base backup `immich-post-pg19-base`; confirm `kubectl -n immich get backups` completes and WAL archiving succeeds under `serverName: immich-pg19`; verify ArgoCD Synced/Healthy, pods Running/Ready, `immich-admin schema-check` clean, Immich startup logs, smart/face search smoke; note pg_upgrade OID-collision false positive possibility and check for actual new drift.
6. **Rollback and cleanup:** if PG19 cannot be recovered, restore `immich-pre-pg19` backup into a fresh PG18 cluster/PVC and revert manifest; do not attempt to restore the old PVC in place after `pg_upgrade`; keep `s3://cnpg-immich/immich-pg18/` untouched until PG19 is proven, then delete manually; note VolSync `immich-1` replica snapshot discontinuity.

- [x] **Step 2: Check off plan steps and record verification**

Update this plan's checkboxes to `[x]` after each task passes; add a short execution record at the top noting the draft PR branch, commit(s), scripts run, and that the live migration was intentionally not executed. Do not claim live upgrade completion.

- [x] **Step 3: Run final branch verification**

Run:

```sh
git diff --check
sh .ci/test/immich-extension-versions.sh
sh .ci/test/immich-extension-versions-test.sh
jq empty renovate.json
yq -e '.' .mergify.yml >/dev/null
env KUBECONFORM_CACHE=/home/nick/Documents/workspace/infra/k8s-manifests/vmubtkube-a/.tmp/kubeconform-cache \
  SCHEMA_MIRROR=/home/nick/Documents/workspace/infra/k8s-manifests/vmubtkube-a/.tmp/schemas \
  sh .ci/validate.sh
env KUBECONFORM_CACHE=/home/nick/Documents/workspace/infra/k8s-manifests/vmubtkube-a/.tmp/kubeconform-cache \
  SCHEMA_MIRROR=/home/nick/Documents/workspace/infra/k8s-manifests/vmubtkube-a/.tmp/schemas \
  sh .ci/validate-pluto.sh
git status --short
```

Expected: every command exits 0, `All manifests valid.`, no deprecated API output, and git status shows only the files listed in Task 1–4 (no `cert00`/`cert01` or other main-worktree files; the worktree is isolated). Commit explicit paths:

```sh
git add docs/immich-pg19-major-upgrade-runbook.md docs/superpowers/plans/2026-12-30-immich-pg19-upgrade.md
git commit -m "docs(immich): add PG19 upgrade runbook"
```

- [x] **Step 4: Open one draft PR (orchestrator only)**

Opened as draft PR [#2137](https://github.com/nijave/vmubtkube-a/pull/2137).

Push branch `feat/immich-pg19-upgrade` and open one **draft** PR via `gh pr create --draft`. The PR body must state:

- Summary of cluster config, CI guard, Renovate/Mergify policy, and runbook.
- Verification evidence from this plan.
- Explicit warning: **do not mark ready/merge until pre-merge backup + restore drill pass; post-merge SQL (`ALTER EXTENSION vchord UPDATE TO '1.5.0'`, `REINDEX`, `ANALYZE`, fresh base backup) is mandatory; no live cluster changes were applied by the PR.**
