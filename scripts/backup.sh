#!/bin/sh
#
# ForgeBase nightly backups. Three layers every night:
#   1. logical:  pg_dump -Fc -Z zstd:level=9,long of every database + globals.
#                "long" = long-distance matching, a 128MB window instead of 4MB,
#                so JSON payloads repeated across far-apart rows are stored once.
#                Measured 2026-12-13 on fact_listing_health_daily_y2026m11:
#                235.2 MB -> 157.9 MB (-33%) and faster (141s vs 157s). Plain
#                pg_restore and the stock zstd CLI read it (window = 2^27).
#                -> /opt/pgforge-backups/dumps/, TIERED retention: the newest
#                dump_keep_daily (default 5) dumps per database plus the newest
#                dump per ISO week for dump_keep_weekly (default 0) weeks, with
#                retention_days as a hard age ceiling. The local set is
#                deliberately SHALLOW; depth lives off-box under weekly/, which
#                the sync below never touches. See offbox_keep_days.
#   2. physical: pg_basebackup (tar+zstd) -> /opt/pgforge-backups/physical/,
#                newest basebackup_keep (default 2) kept. Combined with the
#                continuous WAL archive this gives PITR over that window;
#                anything older restores from the logical dumps.
#   3. files:    storage + edge functions archives, same tiered policy.
# WAL is pruned to what the oldest kept basebackup needs (pg_archivecleanup),
# with an emergency prune at 85% disk so the archive can never fill the box.
# Retention runs BOTH before and after the backup work, so a failed dump or a
# full disk can never prevent pruning (a full disk once crash-looped Postgres
# here - pruning must always get its chance first).
# Optional off-box sync: put an rclone remote path in
# /opt/pgforge/backup_remote and install rclone.
#
set -e
CONT=pgforge-db
OUT=/opt/pgforge-backups

# worst_used_pct - the highest "% used" across every filesystem ForgeBase
# actually stores something on, not the one the backup root happens to sit on.
#
# This exists because of the 2026-09-28 outage. The backup tree was moved onto a
# block volume as three bind mounts (wal, physical, dumps) while the parent
# /opt/pgforge-backups stayed on the root disk. Every space check here pointed at
# that parent, so for 25 days the guard read a near-empty root filesystem (33%)
# while the volume holding the live cluster AND the backups climbed to 100%. The
# 85% emergency prune never fired, Postgres could not write pg_wal/xlogtemp, and
# it crash-looped until a human noticed. Measure where the bytes are, and measure
# EVERY such place: one path cannot speak for the others once bind mounts put
# them on different devices.
worst_used_pct() {
  _worst=0
  for _p in /opt/pgforge/data /opt/pgforge-backups /opt/pgforge-backups/wal             /opt/pgforge-backups/physical /opt/pgforge-backups/dumps; do
    [ -d "$_p" ] || continue
    _u="$(df --output=pcent "$_p" 2>/dev/null | tail -1 | tr -dc '0-9')"
    [ -n "$_u" ] || continue
    [ "$_u" -gt "$_worst" ] && _worst="$_u"
  done
  echo "$_worst"
}

# data_used_pct - usage of the filesystem holding the live cluster. This is the
# one that decides whether Postgres stays up: it can run with no backup space at
# all, but a full data filesystem stops it dead mid-transaction.
data_used_pct() {
  df --output=pcent /opt/pgforge/data 2>/dev/null | tail -1 | tr -dc '0-9'
}
DATE="$(date -u +%F)"

# num FILE DEFAULT - read a positive integer from FILE, else DEFAULT. An empty
# or garbage file must never produce an empty value: `find -mtime "+"` errors
# and (under set -e) used to abort the whole script before any pruning ran.
# The readability test is not redundant with the redirect: when the file is
# absent, the SHELL reports "cannot open ... No such file" while setting up the
# redirection, before the command whose stderr is silenced ever runs. Unset
# retention keys are the normal case, so that noise filled the backup log with
# four errors every night and gave a real failure somewhere to hide.
num() {
  v=""
  [ -r "$1" ] && v="$(tr -dc 0-9 < "$1" 2>/dev/null || true)"
  [ -n "$v" ] && echo "$v" || echo "$2"
}
RETENTION_DUMPS="${RETENTION_DUMPS:-$(num /opt/pgforge/retention_days 30)}"
# Local depth is a working set, not an archive: 5 days of no-network recovery.
# The weekly concept moved off-box (weekly/ on the remote), where space is cheap
# and depth is actually wanted, so KEEP_WEEKLY defaults to 0 here. tier_prune
# needs no change for that: with 0, everything past index KEEP_DAILY falls to its
# default branch and "0 < 0" is false, so it is removed.
KEEP_DAILY="$(num /opt/pgforge/dump_keep_daily 5)"
KEEP_WEEKLY="$(num /opt/pgforge/dump_keep_weekly 0)"
OFFBOX_KEEP_DAYS="$(num /opt/pgforge/offbox_keep_days 35)"
KEEP_BASE="${RETENTION_BASE:-$(num /opt/pgforge/basebackup_keep 2)}"
[ "$KEEP_BASE" -lt 1 ] && KEEP_BASE=1
# The age ceiling must always reach past the weekly tier, or it would silently
# delete the weekly keepers the tier just decided to keep.
MIN_CEIL=$(( KEEP_DAILY + KEEP_WEEKLY * 7 + 7 ))
[ "$RETENTION_DUMPS" -lt "$MIN_CEIL" ] && RETENTION_DUMPS=$MIN_CEIL

echo "== pgforge backup $(date -u '+%F %T') UTC =="
mkdir -p "$OUT/dumps" "$OUT/dumps/.state" "$OUT/physical" "$OUT/files"
FORCE_DAYS="$(num /opt/pgforge/force_dump_days 7)"

# tier_prune DIR GLOB - keep the newest $KEEP_DAILY files matching GLOB, plus
# the newest file per ISO week for up to $KEEP_WEEKLY older weeks; delete the
# rest. retention_days stays as a hard age ceiling applied separately.
tier_prune() {
  dir="$1"; glob="$2"
  # shellcheck disable=SC2012
  ls -1t "$dir"/$glob 2>/dev/null | {
    i=0; weeks=""; nweeks=0
    while IFS= read -r f; do
      i=$((i+1))
      if [ "$i" -le "$KEEP_DAILY" ]; then continue; fi
      wk="$(date -u -r "$f" +%G-%V 2>/dev/null || echo x)"
      case " $weeks " in
        *" $wk "*) rm -f "$f" ;;              # this week already has its keeper
        *) if [ "$nweeks" -lt "$KEEP_WEEKLY" ]; then
             weeks="$weeks $wk"; nweeks=$((nweeks+1))   # newest of a new week
           else
             rm -f "$f"                        # past the weekly window
           fi ;;
      esac
    done
  }
}

prune_all() {
  # dumps: tiered per database prefix, then the age ceiling
  for pre in $(ls -1 "$OUT/dumps"/*.dump 2>/dev/null | sed -E 's|.*/||; s/-[0-9]{4}-[0-9]{2}-[0-9]{2}[^/]*\.dump$//' | sort -u); do
    tier_prune "$OUT/dumps" "$pre-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*.dump"
  done
  tier_prune "$OUT/dumps" "globals-*.sql"
  find "$OUT/dumps" -maxdepth 1 -type f -mtime "+$RETENTION_DUMPS" -delete 2>/dev/null || true
  # deleted-project dumps land in .trash for a 7-day grace period
  find "$OUT/dumps/.trash" -type f -mtime +7 -delete 2>/dev/null || true
  # signature files for databases that no longer produce dumps age out too
  find "$OUT/dumps/.state" -type f -name '*.sig' -mtime +60 -delete 2>/dev/null || true

  # files: same tiered policy per archive kind
  tier_prune "$OUT/files" "storage-*.tgz"
  tier_prune "$OUT/files" "functions-*.tgz"
  find "$OUT/files" -maxdepth 1 -type f -mtime "+$RETENTION_DUMPS" -delete 2>/dev/null || true

  # physical: count-based - keep the newest $KEEP_BASE VALID basebackups. A
  # dir without backup_manifest is a crashed partial: it must never count toward
  # the keep quota (that could evict every good backup) and gets removed once
  # it is clearly not in progress anymore.
  # The marker is backup_manifest, NOT base.tar.*, for two measured reasons.
  # It is codec-independent, so the gzip-to-zstd switch cannot turn good backups
  # into "partials" and this coupling never comes back. And a pg_basebackup
  # killed mid-stream leaves no manifest at all (verified 2026-09-28 by killing
  # one), so the manifest existing means the backup finished. Note its mtime can
  # be a millisecond EARLIER than the tar, so test for PRESENCE, never ordering.
  ls -1dt "$OUT"/physical/base-* 2>/dev/null | {
    kept=0
    while IFS= read -r d; do
      if [ -f "$d/backup_manifest" ]; then
        kept=$((kept + 1))
        [ "$kept" -gt "$KEEP_BASE" ] && rm -rf "$d" && echo "  pruned basebackup $(basename "$d")"
      else
        find "$d" -maxdepth 0 -mmin +120 -exec rm -rf {} + 2>/dev/null           && echo "  removed partial basebackup $(basename "$d")"
      fi
    done
  }

  # PITR working files: restored dumps older than 2 days, stale scratch dirs
  find "$OUT/pitr" -maxdepth 1 -type f -name '*.dump' -mtime +2 -delete 2>/dev/null || true
  find /opt/pgforge/pitr -maxdepth 1 -type d -name 'scratch-*' -mtime +1 -exec rm -rf {} + 2>/dev/null || true

  # WAL archive hygiene: compress strays, drop stale temp files
  find "$OUT/wal" -maxdepth 1 -type f -name '0*' ! -name '*.gz' ! -name '*.part' \
    -mmin +10 -exec gzip -f {} \; 2>/dev/null || true
  find "$OUT/wal" -maxdepth 1 -type f -name '*.part' -mmin +10 -delete 2>/dev/null || true

  # Prune WAL to exactly what PITR needs: everything logically older than the
  # START segment of the oldest kept basebackup is useless without that backup.
  OLDEST_DIR="$(ls -d "$OUT"/physical/base-* 2>/dev/null | sort | head -1)" || true
  CUTSEG="$([ -n "$OLDEST_DIR" ] && wal_cutoff "$OLDEST_DIR")" || true
  if [ -n "$CUTSEG" ]; then
    docker exec "$CONT" pg_archivecleanup -x .gz /wal-archive "$CUTSEG" 2>/dev/null \
      && echo "  ok wal pruned to $CUTSEG (oldest basebackup $(basename "$OLDEST_DIR"))"
  fi

  # Emergency guard: at >=85% disk keep only the WAL the NEWEST basebackup needs.
  USED_PCT="$(worst_used_pct)"
  if [ "${USED_PCT:-0}" -ge 85 ]; then
    NEWEST_DIR="$(ls -d "$OUT"/physical/base-* 2>/dev/null | sort | tail -1)" || true
    CUTSEG="$([ -n "$NEWEST_DIR" ] && wal_cutoff "$NEWEST_DIR")" || true
    [ -n "$CUTSEG" ] && docker exec "$CONT" pg_archivecleanup -x .gz /wal-archive "$CUTSEG" 2>/dev/null
    echo "  ! disk at ${USED_PCT}% - emergency WAL prune to newest basebackup ($(basename "${NEWEST_DIR:-?}"))"
  fi
}

# wal_cutoff BASE_DIR - echoes the basebackup's START WAL segment name from its
# own backup_manifest. Never key this by date: on 2026-08-22 two basebackups
# shared one date, a date-grep matched the older history file, and pruning
# anchored a day early while 15GB of dead WAL accumulated.
wal_cutoff() {
  python3 - "$1/backup_manifest" <<'PYEOF' 2>/dev/null
import json, sys
m = json.load(open(sys.argv[1]))
r = m["WAL-Ranges"][0]
hi, lo = r["Start-LSN"].split("/")
print("%08X%08X%08X" % (int(r["Timeline"]), int(hi, 16), int(lo, 16) >> 24))
PYEOF
}

# ---- backup depth yields to database uptime. The tiered policy keeps roughly
# eleven copies of every database, which was fine when the largest dump was
# 106MB and became 8GB for one database once it grew to 738MB. Backups and the
# live cluster share a filesystem here, so "keep more history" and "keep
# Postgres running" compete directly, and uptime wins: a shallower local
# history is recoverable, a database that cannot start is an outage. Off-box
# copies keep whatever depth the remote retains.
DATA_PCT="$(data_used_pct)"
if [ "${DATA_PCT:-0}" -ge 85 ]; then
  echo "  ! database filesystem at ${DATA_PCT}% - reducing local backup depth for this run"
  echo "    dumps: $KEEP_DAILY daily + $KEEP_WEEKLY weekly -> 2 + 0; basebackups -> 1"
  KEEP_DAILY=2
  KEEP_WEEKLY=0
  KEEP_BASE=1
  MIN_CEIL=$(( KEEP_DAILY + KEEP_WEEKLY * 7 + 7 ))
  [ "$RETENTION_DUMPS" -lt "$MIN_CEIL" ] || RETENTION_DUMPS="$MIN_CEIL"
fi

# ---- retention FIRST: free space before writing anything, and guarantee that
# a failure later in the script can never mean "no pruning happened today".
prune_all || echo "  ! pre-prune had errors (continuing)"

# ---- layer 1: logical dumps (pgforge_restore_test is the monthly restore
# drill's scratch database - never worth backing up, and a stranded one would
# otherwise be dumped at full size nightly)
docker exec "$CONT" pg_dumpall -U postgres --globals-only > "$OUT/dumps/globals-$DATE.sql"
for db in $(docker exec "$CONT" psql -U postgres -tAc \
    "select datname from pg_database where not datistemplate and datname <> 'pgforge_restore_test'"); do
  # Skip-unchanged: a database whose data counters AND schema are identical to
  # its last successful dump is not re-dumped - sleeping/idle projects stop
  # costing a full dump every night. The signature is captured BEFORE dumping
  # (writes racing the dump bump the counters and force a fresh dump tomorrow -
  # the safe direction). stats_reset changing (crash, failover) also forces a
  # dump. Safety valve: always dump when the newest dump is older than
  # FORCE_DAYS, so a broken detector can never leave only stale backups.
  sig="$(docker exec "$CONT" psql -U postgres -tAc "select coalesce(extract(epoch from stats_reset)::bigint,0)||'|'||tup_inserted||'|'||tup_updated||'|'||tup_deleted from pg_stat_database where datname='$db'" 2>/dev/null)"
  # awk drops psql meta-command lines (the ones starting with a backslash):
  # modern pg_dump embeds a randomized restrict token in every run, which would
  # make the schema hash differ each night and defeat skip-unchanged entirely.
  # Do not write that token's real spelling here - the backslash-r ahead of it
  # is what broke this script once already, see the note at the top of the file.
  schemasum="$(docker exec "$CONT" pg_dump -U postgres -s -d "$db" 2>/dev/null | awk 'substr($0,1,1)!="\\"' | sha256sum | cut -d' ' -f1)"
  sig="$sig|$schemasum"
  newest="$(ls -1t "$OUT/dumps/$db"-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*.dump 2>/dev/null | head -1)"
  if [ -n "$newest" ] && [ "$(cat "$OUT/dumps/.state/$db.sig" 2>/dev/null)" = "$sig" ] \
     && [ -n "$(find "$newest" -mtime -"$FORCE_DAYS" 2>/dev/null)" ]; then
    echo "  == $db unchanged, skipped"
    continue
  fi
  if docker exec "$CONT" pg_dump -U postgres -Fc -Z zstd:level=9,long -d "$db" > "$OUT/dumps/$db-$DATE.dump" 2>"$OUT/.err"; then
    echo "  ok dump $db ($(wc -c < "$OUT/dumps/$db-$DATE.dump") bytes)"
    printf '%s' "$sig" > "$OUT/dumps/.state/$db.sig"
  else
    echo "  ! dump $db failed: $(head -1 "$OUT/.err")"
    rm -f "$OUT/dumps/$db-$DATE.dump"
    HAD_FAIL=1
  fi
done
rm -f "$OUT/.err"

# ---- layer 1b: dedicated-instance projects (own containers, not in the shared
# cluster). Only RUNNING instances are dumped - a stopped instance has had no
# writes since it stopped, so its last dump is by definition still current
# (the skip-unchanged logic would skip it anyway).
IROOT=/opt/pgforge/instances
if [ -d "$IROOT" ]; then
  for d in "$IROOT"/*/; do
    s2=$(basename "$d" 2>/dev/null); [ "$s2" = "*" ] && continue
    [ -n "$(docker ps -q -f name=^pgi-$s2$ 2>/dev/null)" ] || continue
    iuser="$(cat "$IROOT/.user-$s2" 2>/dev/null || echo postgres)"
    isig="$(docker exec "pgi-$s2" psql -U "$iuser" -tAc "select coalesce(extract(epoch from stats_reset)::bigint,0)||'|'||tup_inserted||'|'||tup_updated||'|'||tup_deleted from pg_stat_database where datname='$s2'" 2>/dev/null)"
    ischema="$(docker exec "pgi-$s2" pg_dump -U "$iuser" -s -d "$s2" 2>/dev/null | awk 'substr($0,1,1)!="\\"' | sha256sum | cut -d' ' -f1)"
    isig="$isig|$ischema"
    inewest="$(ls -1t "$OUT/dumps/$s2"-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*.dump 2>/dev/null | head -1)"
    if [ -n "$inewest" ] && [ "$(cat "$OUT/dumps/.state/$s2.sig" 2>/dev/null)" = "$isig" ]        && [ -n "$(find "$inewest" -mtime -"$FORCE_DAYS" 2>/dev/null)" ]; then
      echo "  == $s2 (instance) unchanged, skipped"
      continue
    fi
    if docker exec "pgi-$s2" pg_dump -U "$iuser" -Fc -Z zstd:level=9,long -d "$s2" > "$OUT/dumps/$s2-$DATE.dump" 2>"$OUT/.err"; then
      echo "  ok dump $s2 (instance, $(wc -c < "$OUT/dumps/$s2-$DATE.dump") bytes)"
      printf '%s' "$isig" > "$OUT/dumps/.state/$s2.sig"
    else
      echo "  ! dump $s2 (instance) failed: $(head -1 "$OUT/.err")"
      rm -f "$OUT/dumps/$s2-$DATE.dump"
      HAD_FAIL=1
    fi
  done
fi
rm -f "$OUT/.err"

# ---- layer 2: physical basebackup (for PITR together with the WAL archive)
if docker exec "$CONT" sh -c "rm -rf /physical/base-$DATE && pg_basebackup -U postgres -D /physical/base-$DATE -Ft -Z client-zstd:level=9,long -X none" 2>"$OUT/.err"; then
  echo "  ok basebackup base-$DATE"
else
  echo "  ! basebackup failed: $(head -1 "$OUT/.err")"; rm -f "$OUT/.err"
  HAD_FAIL=1
fi

# ---- layer 3: file plane (storage objects + edge functions) so a restore can
# rebuild the whole platform, not just the databases.
[ -d /opt/pgforge-storage ] && tar -czf "$OUT/files/storage-$DATE.tgz" -C /opt pgforge-storage 2>/dev/null && echo "  ok storage archive"
[ -d /opt/pgforge-functions ] && tar -czf "$OUT/files/functions-$DATE.tgz" -C /opt pgforge-functions 2>/dev/null && echo "  ok functions archive"

# ---- retention AGAIN now that today's artifacts exist (prunes yesterday's
# out-of-tier files and trims WAL to the fresh basebackup's cutoff)
prune_all || echo "  ! post-prune had errors (continuing)"

# ---- housekeeping: keep the box clean
journalctl --vacuum-time=7d --vacuum-size=200M >/dev/null 2>&1 || true
apt-get clean >/dev/null 2>&1 || true
docker image prune -f >/dev/null 2>&1 || true
docker builder prune -f --filter until=168h >/dev/null 2>&1 || true
rm -f /root/pgforge-src.tar.gz /tmp/pgforged.upd 2>/dev/null || true
# Deno module cache (edge functions with remote imports) - wipe past 500MB,
# Deno re-fetches on demand
for dc in /opt/pgforge/deno-cache /root/.cache/deno; do
  if [ -d "$dc" ] && [ "$(du -sm "$dc" 2>/dev/null | cut -f1)" -gt 500 ] 2>/dev/null; then
    rm -rf "$dc"/* 2>/dev/null && echo "  pruned deno cache $dc"
  fi
done

# ---- disaster kit: everything a REPLACEMENT box needs beyond the data -
# stack config incl. secrets (.env holds SESSION_SECRET, which decrypts the
# stored project passwords and keys), proxy/pooler config, TLS certs and the
# rclone remote name. Encrypted (AES-256, pbkdf2) with a recovery passphrase
# generated once and kept root-only at /opt/pgforge/recovery.pass - the owner
# must store a copy of that passphrase OFF this server, or the kit is useless
# exactly when it is needed. The encrypted kit syncs off-box with the rest.
if [ ! -f /opt/pgforge/recovery.pass ]; then
  head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' > /opt/pgforge/recovery.pass
  chmod 600 /opt/pgforge/recovery.pass
  echo "  disaster kit: NEW recovery passphrase generated - copy /opt/pgforge/recovery.pass somewhere safe OFF this server"
fi
KIT=/tmp/forgebase-kit-$$.tar.gz
tar czf "$KIT" -C / \
  opt/pgforge/stack \
  opt/pgforge/certs \
  opt/pgforge/pgbouncer \
  opt/pgforge/caddy \
  opt/pgforge/backup_remote \
  opt/pgforge/repo_dir \
  root/.config/rclone/rclone.conf \
  2>/dev/null || true
openssl enc -aes-256-cbc -pbkdf2 -salt -pass file:/opt/pgforge/recovery.pass \
  -in "$KIT" -out "$OUT/disaster-kit.tar.gz.enc" 2>/dev/null \
  && echo "  disaster kit refreshed ($(du -h "$OUT/disaster-kit.tar.gz.enc" | cut -f1))" \
  || echo "  disaster kit: openssl encryption failed"
rm -f "$KIT"

# ---- off-box (optional). pitr/ holds transient restore products and .trash
# holds deleted projects' grace-period dumps - neither belongs off-box.
REMOTE="$(cat /opt/pgforge/backup_remote 2>/dev/null || true)"
if [ -n "$REMOTE" ] && command -v rclone >/dev/null 2>&1; then
  # Tier 1, the working-set mirror. Stays a sync, deliberately: that is what
  # keeps the remote from growing without bound as local retention prunes.
  #
  # ###################################################################
  # THE --exclude 'weekly/**' BELOW IS LOAD BEARING. DO NOT REMOVE IT.
  # weekly/ lives under $REMOTE and has NO counterpart under $OUT, so a sync
  # without this exclude sees the whole deep archive as "deleted locally" and
  # removes every weekly snapshot from the remote. rclone applies filters to
  # BOTH sides of a sync, so an excluded destination path is never a deletion
  # candidate. Verify with:
  #   rclone sync "$OUT" "$REMOTE" --dry-run --exclude 'weekly/**' | grep -i weekly
  # which must print nothing.
  # ###################################################################
  #
  # The exit status is CHECKED, not discarded: local retention is shallow now,
  # so an expired S3 key quietly stopping the off-box copy would be a double
  # failure. Route it into the existing HAD_FAIL alert instead.
  if rclone sync "$OUT" "$REMOTE" --transfers 4 \
       --exclude 'pitr/**' --exclude 'dumps/.trash/**' \
       --exclude 'weekly/**' 2>&1 | tail -2; then
    echo "  off-box: synced to $REMOTE"
  else
    echo "  ! off-box sync FAILED (check the rclone remote and its credentials)"
    HAD_FAIL=1
  fi

  # Tier 2, the deep archive: one COMPLETE dump set per week, server-side copied
  # from the mirror just uploaded, so nothing is uploaded twice and it costs no
  # bandwidth. This is where depth lives now that the local set is shallow.
  #
  # Built from the NEWEST dump per database, never from --max-age: skip-unchanged
  # means an idle database wrote no dump tonight, and a snapshot missing a
  # database is not a snapshot.
  if [ "$(date -u +%u)" = 7 ] || [ -n "$OFFBOX_WEEKLY_NOW" ]; then
    snap=0
    for pre in $(ls -1 "$OUT/dumps"/*.dump 2>/dev/null \
         | sed -E 's|.*/||; s/-[0-9]{4}-[0-9]{2}-[0-9]{2}[^/]*[.]dump$//' | sort -u); do
      f="$(basename "$(ls -1t "$OUT/dumps/$pre"-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*.dump 2>/dev/null | head -1)")"
      [ -n "$f" ] || continue
      rclone copyto "$REMOTE/dumps/$f" "$REMOTE/weekly/$DATE/$f" 2>/dev/null && snap=$((snap + 1))
    done
    rclone copyto "$REMOTE/dumps/globals-$DATE.sql" "$REMOTE/weekly/$DATE/globals-$DATE.sql" 2>/dev/null || true
    echo "  off-box: weekly snapshot weekly/$DATE ($snap databases)"
  fi
  # The ONLY thing that ever deletes from weekly/. An S3 lifecycle rule on the
  # weekly/ prefix at roughly double offbox_keep_days is a sensible extra
  # ceiling, but it cannot express this knob, so it belongs in the provider
  # console as a failsafe rather than here. See docs/DISASTER-RECOVERY.md.
  rclone delete "$REMOTE/weekly" --min-age "${OFFBOX_KEEP_DAYS}d" 2>/dev/null || true
  rclone rmdirs "$REMOTE/weekly" --leave-root 2>/dev/null || true
else
  echo "  off-box: NOT CONFIGURED (echo '<rclone-remote>:<path>' > /opt/pgforge/backup_remote)"
fi
if [ "${HAD_FAIL:-0}" = "1" ]; then
  sh /opt/pgforge/bin/alert-notify.sh "WARNING ForgeBase: last night's backup completed WITH ERRORS - check the backup log on the server." || true
fi
echo "== done; usage: $(du -sh "$OUT" | cut -f1) =="
