#!/usr/bin/env bash
# Logical backup of the three CloudNativePG databases, with verification.
#
# Per database it writes (to OUT_DIR):
#   <cluster>.dump          pg_dump custom format (restore with pg_restore)
#   <cluster>-globals.sql   roles/grants (pg_dumpall --globals-only)
#   <cluster>.rowcounts.tsv exact row count per table, to compare after the restore
#   SHA256SUMS
#
# Why it is built this way: streaming a big dump through one `kubectl exec` connection
# dies when the link to the API server hiccups (seen from WSL2). So:
#   1. pg_dump runs INSIDE the pod (matching server version, local socket, no password)
#      into the pod's scratch emptyDir (/controller/tmp) - NOT the data volume - detached
#      from the exec session, so a dropped connection cannot kill it;
#   2. we poll until it finishes, then verify it in-pod (exit code, pg_restore --list, sha256);
#   3. the file is pulled down in resumable chunks and the sha256 must match the in-pod one.
#
# Needs an admin kubeconfig (the read-only MCP one cannot exec).
# Usage:  OUT_DIR=<dir outside the repo> ./scripts/dump-dbs.sh
set -euo pipefail

OUT_DIR=${OUT_DIR:-./db-dumps/$(date +%Y%m%d-%H%M%S)}
REMOTE_TMP=${REMOTE_TMP:-/controller/tmp}   # emptyDir in CNPG pods; never the PGDATA volume
MAX_WAIT=${MAX_WAIT:-3600}                  # seconds to wait for one pg_dump
# namespace  cluster  database
DBS=(
  "immich         immich-db      immich"
  "paperless-ngx  paperless-db   paperless"
  "wardrowbe      wardrowbe-db   wardrowbe"
)
mkdir -p "$OUT_DIR"
cd "$OUT_DIR"
echo "writing to $(pwd)"

ROWCOUNT_SQL="select table_schema||'.'||table_name,
  (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text
  from information_schema.tables
  where table_type='BASE TABLE' and table_schema not in ('pg_catalog','information_schema')
  order by 1"

die() { echo "FAIL $*" >&2; exit 1; }

for row in "${DBS[@]}"; do
  read -r ns cluster db <<<"$row"
  pod=$(kubectl -n "$ns" get pod -l "cnpg.io/cluster=$cluster,cnpg.io/instanceRole=primary" \
        --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  [[ -n "$pod" ]] || die "$cluster: no running primary pod in $ns"
  D="$REMOTE_TMP/dump-$cluster"

  # kubectl exec with retries for the short commands (transient API/network errors).
  rx() {
    local i
    for i in 1 2 3 4 5 6; do
      kubectl -n "$ns" exec "$pod" -c postgres -- "$@" && return 0
      echo "   (exec failed, retry $i/6)" >&2; sleep 5
    done
    return 1
  }

  echo "== $cluster ($pod, db=$db)"

  # 1) start pg_dump detached inside the pod
  kubectl -n "$ns" exec -i "$pod" -c postgres -- sh -s -- "$D" "$db" <<'EOF' || die "$cluster: could not start dump"
D=$1; DB=$2
mkdir -p "$D"; rm -f "$D/db.dump" "$D/rc" "$D/err"
nohup sh -c 'pg_dump -U postgres -Fc "$1" > "$2/db.dump" 2> "$2/err"; echo $? > "$2/rc"' _ "$DB" "$D" </dev/null >/dev/null 2>&1 &
EOF

  # 2) wait for it
  waited=0; rc=running
  while [[ "$rc" == running ]]; do
    (( waited < MAX_WAIT )) || die "$cluster: dump still running after ${MAX_WAIT}s"
    sleep 10; waited=$((waited + 10))
    rc=$(rx sh -c 'cat "$1/rc" 2>/dev/null || echo running' _ "$D" | tr -d '[:space:]')
  done
  if [[ "$rc" != 0 ]]; then rx cat "$D/err" >&2 || true; die "$cluster: pg_dump exited $rc"; fi

  # small things, streamed directly
  rx pg_dumpall -U postgres --globals-only > "$cluster-globals.sql"
  rx psql -U postgres -d "$db" -AtF $'\t' -c "$ROWCOUNT_SQL" > "$cluster.rowcounts.tsv"
  [[ -s "$cluster-globals.sql" && -s "$cluster.rowcounts.tsv" ]] || die "$cluster: globals/rowcounts empty"

  # 3) verify in the pod
  tocs=$(rx sh -c 'pg_restore --list "$1/db.dump" | wc -l' _ "$D" | tr -d '[:space:]')
  (( tocs > 10 )) || die "$cluster: archive TOC looks empty ($tocs entries)"
  remote_size=$(rx stat -c %s "$D/db.dump" | tr -d '[:space:]')
  remote_sha=$(rx sha256sum "$D/db.dump" | cut -d' ' -f1)

  # 4) resumable download
  : > "$cluster.dump.part"
  for attempt in $(seq 1 60); do
    have=$(stat -c %s "$cluster.dump.part")
    (( have >= remote_size )) && break
    kubectl -n "$ns" exec "$pod" -c postgres -- tail -c +"$((have + 1))" "$D/db.dump" >> "$cluster.dump.part" \
      || { echo "   (download interrupted at $(stat -c %s "$cluster.dump.part")/$remote_size bytes, resuming)" >&2; sleep 5; }
  done
  [[ "$(stat -c %s "$cluster.dump.part")" == "$remote_size" ]] || die "$cluster: download incomplete"
  local_sha=$(sha256sum "$cluster.dump.part" | cut -d' ' -f1)
  [[ "$local_sha" == "$remote_sha" ]] || die "$cluster: checksum mismatch (pod $remote_sha vs local $local_sha)"
  mv "$cluster.dump.part" "$cluster.dump"

  rx rm -rf "$D" || echo "   (warning: could not clean $D in the pod)" >&2
  echo "   dump $(du -h "$cluster.dump" | cut -f1), $(wc -l < "$cluster.rowcounts.tsv") tables, $tocs TOC entries, sha256 verified"
done

sha256sum ./*.dump ./*-globals.sql ./*.rowcounts.tsv > SHA256SUMS
sha256sum -c SHA256SUMS >/dev/null && echo "OK: all dumps written and verified in $(pwd)"
