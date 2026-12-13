#!/bin/sh
#
# ForgeBase monthly restore-test: prove the newest logical dump actually restores.
# Picks the largest project dump from the newest night, restores it into a
# throwaway DB, counts tables, logs PASS/FAIL, cleans up.
#
set -e
CONT=pgforge-db
OUT=${OUT:-/opt/pgforge-backups}   # overridable only for restore-test.selftest.sh
LOG="$OUT/restore-test.log"
TESTDB=pgforge_restore_test

# The test DB is dropped on EVERY exit path. Without this, a failure between
# restore and cleanup stranded a full-size database in the live cluster forever
# (which the nightly backup would then have dumped at full size every night -
# backup.sh also excludes $TESTDB by name as a second line of defense).
#
# On 2026-12-01 this drop failed with its error sent to /dev/null, and a 7.3 GB
# copy sat in the cluster until the volume filled on 2026-12-13. So: FORCE
# (other sessions cannot block it), then CHECK it is gone, and if not, say so
# in the log AND as a red banner on the System page.
ALERTS=${ALERTS:-/opt/pgforge/alerts}
ALERT="$ALERTS/restore_test_stranded"
cleanup() {
  err=$(docker exec "$CONT" psql -U postgres -tAc "drop database if exists $TESTDB with (force);" 2>&1 >/dev/null) || true
  if docker exec "$CONT" psql -U postgres -tAc "select 1 from pg_database where datname='$TESTDB'" 2>/dev/null | grep -q 1; then
    echo "$(date -u '+%F %T') FAIL could not drop $TESTDB: $err" >> "$LOG"
    mkdir -p "$ALERTS"
    echo "The monthly restore test could not drop its scratch database $TESTDB, so a full-size copy is using space in the live cluster. Drop it with: DROP DATABASE $TESTDB WITH (FORCE). Error: $err" > "$ALERT"
  else
    rm -f "$ALERT"
  fi
}
trap cleanup EXIT
# sh runs the EXIT trap on a normal exit only; turn a stop/kill into an exit
trap 'exit 1' INT TERM HUP

latest="$(ls -1S $(ls -1t "$OUT"/dumps/*.dump 2>/dev/null | head -20) 2>/dev/null | head -1)"
if [ -z "$latest" ]; then
  echo "$(date -u '+%F %T') FAIL no dumps found" >> "$LOG"; exit 1
fi

# Skip (successfully) unless the CLUSTER filesystem can take a restored copy
# and stay at or under 80% (a full data disk stops Postgres for good). Measure
# /opt/pgforge/data: the restore lands in the live cluster on the volume, and
# $OUT is on the root disk. Measuring $OUT is how the 2026-12-01 run checked
# the wrong disk. A zstd:9 dump restores to roughly 3-4x its file size.
DATA=/opt/pgforge/data
set -- $(df --output=size,used "$DATA" 2>/dev/null | tail -1)
size_kb=${1:-0}; used_kb=${2:-0}
need_kb=$(( $(wc -c < "$latest") / 1024 * 4 ))
if [ "$size_kb" -eq 0 ] || [ $(( (used_kb + need_kb) * 100 / size_kb )) -gt 80 ]; then
  echo "$(date -u '+%F %T') SKIP $(basename "$latest"): restoring ~${need_kb}KB would take $DATA past 80% (size ${size_kb}KB, used ${used_kb}KB)" >> "$LOG"
  exit 0
fi

docker exec "$CONT" psql -U postgres -tAc "drop database if exists $TESTDB with (force);" >/dev/null
docker exec "$CONT" psql -U postgres -tAc "create database $TESTDB;" >/dev/null
docker exec -i "$CONT" pg_restore -U postgres -d "$TESTDB" --no-owner --no-acl < "$latest" 2>/dev/null || true
tables=$(docker exec "$CONT" psql -U postgres -d "$TESTDB" -tAc \
  "select count(*) from information_schema.tables where table_schema not in ('pg_catalog','information_schema');")

if [ "${tables:-0}" -gt 0 ]; then
  echo "$(date -u '+%F %T') PASS $(basename "$latest"): $tables tables" >> "$LOG"
else
  echo "$(date -u '+%F %T') FAIL $(basename "$latest"): 0 tables" >> "$LOG"; exit 1
fi
