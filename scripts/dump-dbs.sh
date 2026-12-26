#!/usr/bin/env bash
# Logical backup of the three CloudNativePG databases, with verification.
#
# Per database it writes (to OUT_DIR):
#   <cluster>.dump          pg_dump custom format (restorable with pg_restore, any Postgres >= source)
#   <cluster>-globals.sql   roles/grants (pg_dumpall --globals-only)
#   <cluster>.rowcounts.tsv exact row count per table, to compare after the restore
#   SHA256SUMS              checksums of all of the above
# It then checks every dump is readable (pg_restore --list, run inside the pod so no
# local Postgres client is needed) and aborts non-zero on any failure.
#
# Runs pg_dump INSIDE the primary pod over the local socket, so it uses the same
# major version as the server and needs no password. Needs an admin kubeconfig
# (the read-only MCP one cannot exec).
#
# Usage:  OUT_DIR=./db-dumps/$(date +%F) ./scripts/dump-dbs.sh
# Then copy OUT_DIR to the NAS (outside /volume1/k8s-storage) AND to your laptop.
set -euo pipefail

OUT_DIR=${OUT_DIR:-./db-dumps/$(date +%Y%m%d-%H%M%S)}
# namespace  cluster  database
DBS=(
  "immich         immich-db      immich"
  "paperless-ngx  paperless-db   paperless"
  "wardrowbe      wardrowbe-db   wardrowbe"
)
mkdir -p "$OUT_DIR"
cd "$OUT_DIR"

ROWCOUNT_SQL="select table_schema||'.'||table_name,
  (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text
  from information_schema.tables
  where table_type='BASE TABLE' and table_schema not in ('pg_catalog','information_schema')
  order by 1"

for row in "${DBS[@]}"; do
  read -r ns cluster db <<<"$row"
  # Find the current primary instead of assuming <cluster>-1.
  pod=$(kubectl -n "$ns" get pod -l "cnpg.io/cluster=$cluster,cnpg.io/instanceRole=primary" \
        --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  [[ -n "$pod" ]] || { echo "FAIL $cluster: no running primary pod in $ns (still hibernated?)" >&2; exit 1; }
  x() { kubectl -n "$ns" exec "$pod" -c postgres -- "$@"; }

  echo "== $cluster ($pod, db=$db)"
  x pg_dump -U postgres -Fc "$db" > "$cluster.dump"
  x pg_dumpall -U postgres --globals-only > "$cluster-globals.sql"
  x psql -U postgres -d "$db" -AtF $'\t' -c "$ROWCOUNT_SQL" > "$cluster.rowcounts.tsv"

  [[ -s "$cluster.dump" ]] || { echo "FAIL $cluster: empty dump" >&2; exit 1; }
  [[ -s "$cluster.rowcounts.tsv" ]] || { echo "FAIL $cluster: no row counts" >&2; exit 1; }
  # Readability check: parse the archive's table of contents inside the pod.
  tocs=$(kubectl -n "$ns" exec -i "$pod" -c postgres -- pg_restore --list < "$cluster.dump" | grep -c .)
  (( tocs > 10 )) || { echo "FAIL $cluster: archive TOC looks empty ($tocs entries)" >&2; exit 1; }
  echo "   dump $(du -h "$cluster.dump" | cut -f1), $(wc -l < "$cluster.rowcounts.tsv") tables, $tocs TOC entries"
done

sha256sum ./*.dump ./*-globals.sql ./*.rowcounts.tsv > SHA256SUMS
sha256sum -c SHA256SUMS >/dev/null && echo "OK: all dumps written and verified in $(pwd)"
