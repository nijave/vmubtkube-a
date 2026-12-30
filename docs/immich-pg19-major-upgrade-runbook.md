# Immich CNPG PostgreSQL 18 → 19 major upgrade runbook

## 1. Scope and warning

This change moves the `immich` CloudNativePG cluster from the monolithic
`ghcr.io/tensorchord/cloudnative-vectorchord` PostgreSQL 18 image to the
CloudNativePG `standard-bookworm` PostgreSQL 19 operand plus the
`ghcr.io/pgsty/cnpg/vchord:1.5.0-19` extension image, and moves the barman
archive to `serverName: immich-pg19`.

With CNPG ≥ 1.26, changing the PostgreSQL major in `spec.imageName` is an
**offline in-place `pg_upgrade --link`** on the primary PVC, not a rolling
restart. The operator stops both instances, runs the upgrade, then destroys
and re-clones the replicas. Expect roughly 5–10 minutes of database outage.

**Do not merge** the change until every pre-merge check in section 2 passes and
an upgrade window is scheduled. Merging auto-syncs through ArgoCD. No live
cluster changes are applied by the draft PR itself.

## 2. Pre-merge checks

Run these before merging; attach the outputs to the PR.

### 2.1 Operator, cluster, and schema health

```sh
kubectl -n cnpg-system get deployment cnpg-controller-manager \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
# Expected: ghcr.io/cloudnative-pg/cloudnative-pg:1.31.0 (>= 1.26 is required)

kubectl -n immich get cluster immich
kubectl -n immich get pods -l cnpg.io/cluster=immich
# Expected: Cluster healthy, two instances Running/Ready, one primary (immich-2)

kubectl -n immich get backups --sort-by=.metadata.creationTimestamp
# Expected: the latest daily barman backup is COMPLETED

kubectl -n immich exec deploy/immich-server -- immich-admin schema-check
# Expected: migrations up to date and no schema drift. Note the known
# pg_upgrade OID-collision false positive documented in
# docs/immich-pg18-major-upgrade-2026-08-15.md; record any warning present
# before the upgrade so new drift is distinguishable afterwards.
```

### 2.2 Capture pre-change values

```sh
kubectl -n immich get cluster immich -o jsonpath='{.spec.imageName}{"\n"}{.spec.plugins[?(@.name=="barman-cloud.cloudnative-pg.io")].parameters.serverName}{"\n"}'
# Expected: ghcr.io/tensorchord/cloudnative-vectorchord:18-1.1.1
#           immich-pg18

PRIMARY=$(kubectl -n immich get cluster immich -o jsonpath='{.status.currentPrimary}')
kubectl -n immich exec "$PRIMARY" -c postgres -- psql -U postgres -d immich \
  -c "SELECT extname, extversion FROM pg_extension WHERE extname IN ('vchord','vector','cube','earthdistance','pg_stat_statements') ORDER BY extname;"
# Expected: vchord=1.1.1, vector=0.8.3 (or current patch), cube, earthdistance,
# pg_stat_statements.
```

### 2.3 Verify target images, distro match, and bookworm compatibility

The source operand (`ghcr.io/tensorchord/cloudnative-vectorchord:18-1.1.1`)
and target operand must be on the same distro for `pg_upgrade --link`. The
target tag is bookworm; the current operand is bookworm too. Do **not** use
the upstream `-trixie` example.

```sh
regctl image config ghcr.io/cloudnative-pg/postgresql:19.0-standard-bookworm >/dev/null
regctl image config ghcr.io/pgsty/cnpg/vchord:1.5.0-19 >/dev/null
# Expected: both resolve (or use equivalent skopeo/crane commands).

# If you need to confirm the distro explicitly, inspect /etc/os-release in
# both images with any local container runtime, e.g.:
# docker run --rm --entrypoint cat ghcr.io/cloudnative-pg/postgresql:19.0-standard-bookworm /etc/os-release
# Expected: Debian GNU/Linux 12 (bookworm) for both source and target.
```

`ghcr.io/pgsty/cnpg/vchord:1.5.0-19` is a scratch image using the CNPG
default extension layout (`/lib/vchord.so`, `/share/extension/`), requires
GLIBC ≤ 2.34 (bookworm provides 2.36), and contains the `vchord` update chain
from 1.1.1 to 1.5.0. The CNPG `standard` operand includes pgvector, which
`vchord` requires.

### 2.4 Immediate pre-change backup and restore drill

Create a fresh base backup under the current `immich-pg18` archive and wait
for it to complete:

```sh
kubectl apply -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: immich-pre-pg19
  namespace: immich
spec:
  cluster:
    name: immich
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF

kubectl -n immich get backup immich-pre-pg19 -w
# Expected: STATUS completed.
```

Run a restore drill from `immich-pre-pg19` into a scratch cluster and delete
the scratch cluster and PVC afterwards. Follow the restore shape in
`docs/immich-pg18-major-upgrade-2026-08-15.md`:

- `bootstrap.recovery.source` references an `externalClusters` plugin entry
  (plugin-barman-cloud requires the externalCluster shape; `source` must not
  reference the ObjectStore name directly).
- The recovery plugin entry uses `serverName: immich-pg18` and omits
  `isWALArchiver`, so the drill only reads from the archive.
- Confirm the recovered scratch cluster starts and contains the expected
  assets/indexes and pre-change extension versions.
- Delete the scratch `Cluster` and its PVC. **Do not delete the existing
  `s3://cnpg-immich/immich-pg18/` archive.**

## 3. Merge and upgrade

After merging, ArgoCD syncs the updated `immich` Application. CNPG stops both
instances and runs the `pg_upgrade --link` job on the primary PVC, then brings
the primary up on PostgreSQL 19 and re-clones the replica.

Watch progress:

```sh
kubectl -n immich get cluster immich -w
kubectl -n immich get pods,jobs -w
kubectl -n immich get events --sort-by=.lastTimestamp
```

Expected sequence:

- Pods go down for the offline upgrade (~5–10 minutes of database outage).
- The major-upgrade job (for this cluster `immich-2-major-upgrade`) completes
  `pg_upgrade --link`.
- The primary returns Running/Ready on PostgreSQL 19; the old replica PVC is
  destroyed and re-cloned/joined.
- ArgoCD reports the `immich` Application Synced/Healthy.

Verify the applied manifest values:

```sh
kubectl -n immich get cluster immich \
  -o jsonpath='{.spec.imageName}{"\n"}{.spec.plugins[?(@.name=="barman-cloud.cloudnative-pg.io")].parameters.serverName}{"\n"}'
# Expected: ghcr.io/cloudnative-pg/postgresql:19.0-standard-bookworm
#           immich-pg19
```

## 4. Post-upgrade SQL

Run these against the current primary (discover it rather than assuming the
pod name):

```sh
PRIMARY=$(kubectl -n immich get cluster immich -o jsonpath='{.status.currentPrimary}')
kubectl -n immich get pod "$PRIMARY" -o wide
```

First apply pg_upgrade's generated `update_extensions.sql` statements.
In particular, update `pg_stat_statements` and `vector` in every database that
has them (the major-upgrade job logs/emits the generated SQL, just as the PG18
upgrade did). The loop below covers the extension updates across all
connectable databases:

```sh
PRIMARY=$(kubectl -n immich get cluster immich -o jsonpath='{.status.currentPrimary}')
DBS=$(kubectl -n immich exec "$PRIMARY" -c postgres -- \
  psql -U postgres -d postgres -Atc \
  "SELECT datname FROM pg_database WHERE datallowconn AND (NOT datistemplate OR datname = 'template1') ORDER BY datname")
for db in $DBS; do
  for ext in pg_stat_statements vector; do
    if [ "$(kubectl -n immich exec "$PRIMARY" -c postgres -- \
      psql -U postgres -d "$db" -Atc \
      "SELECT count(*) FROM pg_extension WHERE extname = '$ext'")" = "1" ]; then
      kubectl -n immich exec "$PRIMARY" -c postgres -- \
        psql -U postgres -d "$db" -c "ALTER EXTENSION $ext UPDATE;"
    fi
  done
done
```

Then update VectorChord, reindex the Immich vector indexes, and analyze:

```sh
PRIMARY=$(kubectl -n immich get cluster immich -o jsonpath='{.status.currentPrimary}')
kubectl -n immich exec "$PRIMARY" -c postgres -- psql -U postgres -d immich <<'SQL'
ALTER EXTENSION vchord UPDATE TO '1.5.0';
REINDEX INDEX face_index;
REINDEX INDEX clip_index;
ANALYZE;
SQL
```

Verify extension versions:

```sh
PRIMARY=$(kubectl -n immich get cluster immich -o jsonpath='{.status.currentPrimary}')
kubectl -n immich exec "$PRIMARY" -c postgres -- psql -U postgres -d immich \
  -c "SELECT extname, extversion FROM pg_extension WHERE extname IN ('vchord','vector') ORDER BY extname;"
# Expected: vchord=1.5.0, vector at the version shipped by the PG19 standard image (must satisfy Immich's >=0.7,<2 range)
```

Confirm vector search still works (Immich sets `vchordrq.probes` in its own
sessions; manual psql queries need `SET vchordrq.probes = N;` or they fail with
"need 1 probes, but 0 probes provided").

## 5. Post-upgrade backups and verification

Create a fresh base backup in the new archive:

```sh
kubectl apply -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: immich-post-pg19-base
  namespace: immich
spec:
  cluster:
    name: immich
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF

kubectl -n immich get backup immich-post-pg19-base -w
# Expected: STATUS completed.
```

Confirm WAL archiving under `serverName: immich-pg19`:

```sh
kubectl -n immich get cluster immich \
  -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\n"}'
# Expected: True

PRIMARY=$(kubectl -n immich get cluster immich -o jsonpath='{.status.currentPrimary}')
kubectl -n immich exec "$PRIMARY" -c postgres -- psql -U postgres -d immich \
  -c "SELECT archived_count, failed_count FROM pg_stat_archiver;"
kubectl -n immich exec "$PRIMARY" -c postgres -- psql -U postgres -d immich \
  -c "SELECT pg_switch_wal();"
# Re-run the pg_stat_archiver query; archived_count should increment.
```

Finish verification:

```sh
kubectl -n argocd get application immich
# Expected: Synced / Healthy

kubectl -n immich get cluster immich
kubectl -n immich get pods
# Expected: Cluster healthy, pods Running/Ready

kubectl -n immich exec deploy/immich-server -- immich-admin schema-check
# Expected: clean. If the known OID-collision false positive appears (or any
# new drift is reported), investigate before applying any generated SQL: do not
# blindly run the remediation from schema-check.

kubectl -n immich logs deploy/immich-server --tail=200
# Expected: startup version checks/migrations pass, no database or extension errors.
```

Run a smart-search and face-search smoke test in Immich (UI or API) and
confirm results return. Verify the backup list shows both the pre-change and
post-upgrade backups and that WAL archiving failures are not increasing.

## 6. Rollback and cleanup

### Rollback if PostgreSQL 19 cannot be recovered

1. Do **not** attempt to restore the old PVC in place after `pg_upgrade` has
   modified it. Restore the `immich-pre-pg19` backup into a fresh PostgreSQL 18
   cluster/PVC (reuse the `bootstrap.recovery.source` + `externalClusters`
   plugin shape from `docs/immich-pg18-major-upgrade-2026-08-15.md`, reading
   `serverName: immich-pg18`).
2. Revert the manifest change to the pre-change PostgreSQL 18 spec
   (`ghcr.io/tensorchord/cloudnative-vectorchord:18-1.1.1` and
   `serverName: immich-pg18`) so ArgoCD reconciles the restored PG18 state.
3. Point the application at the restored cluster/PVC only after the fresh
   cluster is healthy and its data has been verified.

### Archive cleanup

Keep `s3://cnpg-immich/immich-pg18/` untouched until PostgreSQL 19 is proven
(including the post-upgrade base backup and WAL archiving under
`immich-pg19`, and preferably a successful restore drill from the new archive).
Then delete the old `immich-pg18` archive manually; barman retention only
manages the active `serverName: immich-pg19` directory.

### VolSync note

The `ReplicationSource` in `immich/cluster.immich.yaml` snapshots PVC
`immich-1`, a replica that the major upgrade destroys and re-clones. Its
restic snapshot history therefore has a discontinuity after the upgrade, and
standby-PVC snapshots are only crash-consistent. The barman archive is the
authoritative database backup; do not rely on VolSync for rollback.
