#!/bin/sh
#
# ForgeBase hourly WAL hygiene. The nightly backup.sh already prunes the WAL
# archive with pg_archivecleanup, but only once a day at 03:30. A single heavy
# operation during the day (a project clone, a big import) can write many GB of
# WAL in minutes; on a small disk that can reach 100% long before the nightly
# prune runs, and a full disk crash-loops Postgres ("could not write lock file
# postmaster.pid: No space left on device" - this took the box down on
# 2026-08-22). This job runs hourly and applies the same safe pruning logic, so
# a burst is cleaned up within the hour instead of within the day.
#
# Safe by construction: WAL is only removed up to the START segment of the
# oldest kept basebackup - exactly what pg_archivecleanup guarantees - so every
# kept basebackup always retains the WAL it needs for PITR.
set -e
CONT=pgforge-db
OUT=/opt/pgforge-backups

# Same retention knob and reader the nightly backup uses, so the two cannot
# disagree about how many basebackups to keep. See the note in backup.sh about
# why the readability test is not redundant with the redirect.
num() {
  v=""
  [ -r "$1" ] && v="$(tr -dc 0-9 < "$1" 2>/dev/null || true)"
  [ -n "$v" ] && echo "$v" || echo "$2"
}
KEEP_BASE="${RETENTION_BASE:-$(num /opt/pgforge/basebackup_keep 2)}"
[ "$KEEP_BASE" -lt 1 ] && KEEP_BASE=1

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

# A basebackup's exact start segment comes from its own backup_manifest - the
# only authoritative source. Keying by START TIME date proved WRONG on
# 2026-08-22: two basebackups landed on one date, the date-grep matched the
# OLDER one's history file, and the prune anchored a whole day too early while
# 15GB of dead WAL piled up.
manifest_cutseg() { # $1 = base-<date> dir path; echoes the start SEGMENT name
  python3 - "$1/backup_manifest" <<'PYEOF' 2>/dev/null
import json, sys
m = json.load(open(sys.argv[1]))
r = m["WAL-Ranges"][0]
hi, lo = r["Start-LSN"].split("/")
print("%08X%08X%08X" % (int(r["Timeline"]), int(hi, 16), int(lo, 16) >> 24))
PYEOF
}

# A basebackup can only be restored with the WAL from its own START segment on
# (they are taken with -X none). The burst guard, the compaction path and
# backup.sh's emergency prune all cut the archive to the NEWEST basebackup, and
# that silently turned every older one into dead weight that was still kept: on
# 2026-12-13, base-2026-12-09 held 5.1 GB of a 95%-full data volume and could not
# have been restored. Rule, applied after every prune whichever path did it:
# drop a COMPLETE basebackup whose start segment is older than the oldest
# segment still archived. Never the newest complete one (if the archive is
# broken it is still the best there is), never a partial (no manifest: backup.sh
# owns those), and nothing while the archive holds no segments. Order comes from
# the manifests, not directory names: base-2026-12-13 (nightly, 21:55) sorts
# BEFORE base-2026-12-13-121946 (auto, 12:19) although it is newer.
seg_lt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort | head -1)" = "$1" ]; }
drop_unrestorable_basebackups() {
  _oldest="$(ls "$OUT/wal" 2>/dev/null | grep -E '^[0-9A-F]{24}\.gz$' | sort | head -1 | cut -c1-24)" || true
  [ -n "$_oldest" ] || return 0
  _newest=""
  for _d in "$OUT"/physical/base-*; do
    [ -f "$_d/backup_manifest" ] || continue
    _s="$(manifest_cutseg "$_d")" || continue
    [ -n "$_s" ] || continue
    if [ -z "$_newest" ] || seg_lt "$_newest" "$_s"; then _newest="$_s"; fi
  done
  for _d in "$OUT"/physical/base-*; do
    [ -f "$_d/backup_manifest" ] || continue
    _s="$(manifest_cutseg "$_d")" || continue
    [ -n "$_s" ] && [ "$_s" != "$_newest" ] || continue
    if seg_lt "$_s" "$_oldest"; then
      rm -rf "$_d"
      echo "wal-prune: removed $(basename "$_d") - its WAL from $_s is no longer archived, so it could not be restored"
    fi
  done
}

# wal-prune.sh --selftest: offline check of drop_unrestorable_basebackups on fake
# manifests in a temp dir. Touches nothing real. Exit 0 = all hold.
if [ "${1:-}" = "--selftest" ]; then
  T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; OUT="$T"; rc=0
  mk() { mkdir -p "$T/physical/$1"; [ -z "${2:-}" ] || printf '{"WAL-Ranges":[{"Timeline":1,"Start-LSN":"%s","End-LSN":"0/0"}]}' "$2" > "$T/physical/$1/backup_manifest"; }
  wal() { for s in "$@"; do : > "$T/wal/00000001000000000000000$s.gz"; done; }
  reset() { rm -rf "$T/physical" "$T/wal"; mkdir -p "$T/physical" "$T/wal"; }
  has() { [ -d "$T/physical/$1" ] && r=yes || r=no; [ "$r" = "$2" ] && echo "ok   $3" || { echo "FAIL $3"; rc=1; }; }
  # 1. archive re-anchored to the new auto basebackup: the old one is dead weight
  reset; mk base-2026-12-09 0/A000028; mk base-2026-12-13-121946 0/C000028; mk base-2026-12-14
  wal B C D; : > "$T/wal/00000001000000000000000A.00000028.backup.gz"
  drop_unrestorable_basebackups >/dev/null
  has base-2026-12-09 no "drops a basebackup whose start WAL was pruned"
  has base-2026-12-13-121946 yes "keeps the basebackup the archive is anchored to"
  has base-2026-12-14 yes "never touches a partial (no manifest)"
  # 2. name order lies: the nightly base-2026-12-13 is newer than ...-121946
  reset; mk base-2026-12-13-121946 0/C000028; mk base-2026-12-13 0/E000028; wal E F
  drop_unrestorable_basebackups >/dev/null
  has base-2026-12-13 yes "orders by manifest, keeps the truly newest"
  has base-2026-12-13-121946 no "drops the older one despite its later-sorting name"
  # 3. empty archive: no evidence, no deletions
  reset; mk base-2026-12-09 0/A000028; mk base-2026-12-13 0/C000028
  drop_unrestorable_basebackups >/dev/null
  has base-2026-12-09 yes "deletes nothing while the archive is empty"
  # 4. broken archive (newer than every backup): the newest still survives
  reset; mk base-2026-12-09 0/A000028; mk base-2026-12-13 0/C000028; wal F
  drop_unrestorable_basebackups >/dev/null
  has base-2026-12-13 yes "never drops the newest complete basebackup"
  # 5. routine state: both backups covered by the archive, both kept
  reset; mk base-2026-12-09 0/A000028; mk base-2026-12-13 0/C000028; wal A B C D
  drop_unrestorable_basebackups >/dev/null
  has base-2026-12-09 yes "keeps an older basebackup whose WAL is still archived"
  [ "$rc" = 0 ] && echo "selftest: all hold" || echo "selftest: FAILURES above"
  exit "$rc"
fi

# 1) routine prune: drop WAL older than the oldest kept basebackup needs.
OLDEST_DIR="$(ls -d "$OUT"/physical/base-* 2>/dev/null | sort | head -1)" || true
CUTSEG="$([ -n "$OLDEST_DIR" ] && manifest_cutseg "$OLDEST_DIR")" || true
if [ -n "$CUTSEG" ]; then
  docker exec "$CONT" pg_archivecleanup -x .gz /wal-archive "$CUTSEG" 2>/dev/null || true
fi

# 2) burst guard: if the disk is at/above 80%, tighten to the NEWEST basebackup.
#    Older days stay restorable from their nightly logical dumps.
USED_PCT="$(worst_used_pct)"
if [ "${USED_PCT:-0}" -ge 80 ]; then
  NEWEST_DIR="$(ls -d "$OUT"/physical/base-* 2>/dev/null | sort | tail -1)" || true
  CUTSEG="$([ -n "$NEWEST_DIR" ] && manifest_cutseg "$NEWEST_DIR")" || true
  if [ -n "$CUTSEG" ]; then
    docker exec "$CONT" pg_archivecleanup -x .gz /wal-archive "$CUTSEG" 2>/dev/null || true
    echo "wal-prune: disk was ${USED_PCT}%, pruned WAL to newest basebackup ($(basename "$NEWEST_DIR"))"
  fi
  # drop stale .part temp files from interrupted archiving
  find "$OUT/wal" -maxdepth 1 -type f -name '*.part' -mmin +10 -delete 2>/dev/null || true
fi

# 2b) hard size cap -> COMPACTION, not amputation. Above WAL_ARCHIVE_MAX_GB
# (default 8) the archive is no longer blindly trimmed: we take a FRESH
# basebackup and re-anchor the WAL archive to it, so point-in-time recovery
# stays CONTINUOUS (recent base + small tail) and the archive collapses.
# A busy-but-honest tenant writing hundreds of MB of WAL per hour then costs
# one automatic basebackup every day or two instead of a shrinking PITR
# window and an alert. Guards: at most one auto-basebackup per 12h, and only
# with 3GB+ free disk. Only if compaction cannot run - or the archive is
# STILL over the cap afterwards (true runaway) - does the old trim-oldest
# path fire, loudly.
CAP_GB="${WAL_ARCHIVE_MAX_GB:-8}"
WAL_KB="$(du -sk "$OUT/wal" 2>/dev/null | cut -f1)"
CAP_KB=$((CAP_GB * 1024 * 1024))
# compact proactively from 75% of the cap - waiting for a hard overrun just
# leaves the archive hovering at the cap with hourly trims and alerts
if [ "${WAL_KB:-0}" -gt $((CAP_KB * 3 / 4)) ]; then
  STAMP=/opt/pgforge/last_auto_basebackup
  NOW="$(date +%s)"
  LAST="$(cat "$STAMP" 2>/dev/null || echo 0)"
  FREE_KB="$(df --output=avail "$OUT/physical" 2>/dev/null | tail -1 | tr -dc '0-9')"
  if [ $((NOW - LAST)) -ge 43200 ] && [ "${FREE_KB:-0}" -gt $((3 * 1024 * 1024)) ]; then
    BB="base-$(date -u +%F-%H%M%S)"
    echo "wal-prune: archive over ${CAP_GB}GB - compacting (fresh basebackup $BB + re-anchor)"
    if docker exec "$CONT" sh -c "rm -rf /physical/$BB && pg_basebackup -U postgres -D /physical/$BB -Ft -Z client-zstd:level=9,long -X none" 2>/dev/null; then
      echo "$NOW" > "$STAMP"
      # Keep the newest $KEEP_BASE VALID basebackups. This hardcoded 2 while
      # claiming to use "the same rule as the nightly retention", and it counted
      # directories with no backup_manifest, so a crashed partial could evict a
      # good basebackup. Both fixed: honour the knob, and count only completed
      # backups (pg_basebackup writes the manifest last). The $BB just created
      # always has one, since we are inside its success branch.
      for d in $(ls -d "$OUT"/physical/base-* 2>/dev/null | sort); do
        [ -f "$d/backup_manifest" ] && echo "$d"
      done | head -n -"$KEEP_BASE" | while read -r r; do rm -rf "$r"; done
      NEWSEG="$(manifest_cutseg "$OUT/physical/$BB")" || true
      [ -n "$NEWSEG" ] && docker exec "$CONT" pg_archivecleanup -x .gz /wal-archive "$NEWSEG" 2>/dev/null || true
      WAL_KB="$(du -sk "$OUT/wal" | cut -f1)"
      echo "wal-prune: compacted - archive now $((WAL_KB / 1024))MB, PITR continuous from $BB"
      sh /opt/pgforge/bin/alert-notify.sh "ForgeBase: WAL archive auto-compacted (fresh basebackup, PITR stays continuous). A tenant is writing heavily - see per-project Usage pages." || true
    else
      echo "wal-prune: auto-basebackup FAILED - falling back to trim"
    fi
  fi
fi
if [ "${WAL_KB:-0}" -gt "$CAP_KB" ]; then
  for f in $(ls "$OUT"/wal/0*.gz 2>/dev/null | sort); do
    rm -f "$f"
    WAL_KB="$(du -sk "$OUT/wal" | cut -f1)"
    [ "$WAL_KB" -le "$CAP_KB" ] && break
  done
  echo "wal-prune: archive exceeded ${CAP_GB}GB cap - oldest segments dropped (PITR window shortened)"
  mkdir -p /opt/pgforge/alerts
  if [ ! -f /opt/pgforge/alerts/wal_cap ]; then
    # NAME the churner: sample per-database write counters 15s apart and report
    # the database generating the most rows right now (the 2026-08-23 lesson:
    # a generic "a tenant is churning" alert costs a manual investigation).
    # Two separate sessions on purpose - inside ONE transaction pg_stat_*
    # views are snapshot-frozen and every delta reads as zero.
    W1="$(docker exec pgforge-db psql -U postgres -Atc "SELECT datname||'|'||(tup_inserted+tup_updated+tup_deleted) FROM pg_stat_database WHERE datname IS NOT NULL" 2>/dev/null)"
    sleep 15
    W2="$(docker exec pgforge-db psql -U postgres -Atc "SELECT datname||'|'||(tup_inserted+tup_updated+tup_deleted) FROM pg_stat_database WHERE datname IS NOT NULL" 2>/dev/null)"
    CHURNER="$(printf '%s\n%s\n' "$W1" "$W2" | awk -F'|' '
      $1=="" { next }
      !($1 in seen) { seen[$1]=$2; next }
      { d=$2-seen[$1]; if (d>best) { best=d; name=$1 } }
      END { if (name!="") printf "%s (+%d rows/15s)", name, best }')"
    [ -n "$CHURNER" ] || CHURNER="unknown - see the Usage page per project"
    echo "WAL archive exceeded ${CAP_GB}GB and was cut to the cap - point-in-time recovery reaches less far back today. Top writer right now: ${CHURNER}. Check that project's Usage page and Advisors." > /opt/pgforge/alerts/wal_cap
    sh /opt/pgforge/bin/alert-notify.sh "WARNING ForgeBase: WAL archive hit the ${CAP_GB}GB cap and was trimmed. Top writer right now: ${CHURNER}." || true
  fi
else
  rm -f /opt/pgforge/alerts/wal_cap 2>/dev/null || true
fi

# 2c) never keep a basebackup the archive can no longer restore (see the function)
drop_unrestorable_basebackups

# 3) watchdogs. Each writes an alert file (System page shows a red banner while
# one exists) and pings Discord ONCE per episode - on the healthy->unhealthy
# transition, not every hour. Cleared automatically when healthy again.
ALERTS=/opt/pgforge/alerts
NOTIFY=/opt/pgforge/bin/alert-notify.sh
mkdir -p "$ALERTS"

# pg_wal inside the data dir: if it exceeds 2GB (double max_wal_size) the
# archiver is lagging or wedged - the exact chain that once filled the disk.
WALDIR_MB="$(docker exec "$CONT" psql -U postgres -tAc \
  "SELECT coalesce(sum(size),0)/1024/1024 FROM pg_ls_waldir()" 2>/dev/null | cut -d. -f1)"
if [ "${WALDIR_MB:-0}" -ge 2048 ]; then
  if [ ! -f "$ALERTS/pg_wal" ]; then
    { echo "pg_wal is ${WALDIR_MB}MB (limit 2048MB) - WAL archiving is lagging or stuck."
      docker exec "$CONT" psql -U postgres -tAc \
        "SELECT 'last_archived='||coalesce(last_archived_wal,'-')||' failed_count='||failed_count FROM pg_stat_archiver" 2>/dev/null
    } > "$ALERTS/pg_wal"
    sh "$NOTIFY" "WARNING ForgeBase: pg_wal is ${WALDIR_MB}MB - WAL archiving looks stuck. The System page has details." || true
  else
    # refresh contents so the banner shows current numbers, no re-notify
    sed -i "1s/.*/pg_wal is ${WALDIR_MB}MB (limit 2048MB) - WAL archiving is lagging or stuck./" "$ALERTS/pg_wal" 2>/dev/null || true
  fi
else
  [ -f "$ALERTS/pg_wal" ] && rm -f "$ALERTS/pg_wal" \
    && sh "$NOTIFY" "RESOLVED ForgeBase: pg_wal back to ${WALDIR_MB}MB - archiving healthy." || true
fi

# disk usage: warn at 85% (the emergency pruning kicks in at the same line)
if [ "${USED_PCT:-0}" -ge 85 ]; then
  if [ ! -f "$ALERTS/disk" ]; then
    { echo "A ForgeBase filesystem is ${USED_PCT}% full - emergency backup pruning is active."
      df -h /opt/pgforge/data /opt/pgforge-backups /opt/pgforge-backups/wal \n            /opt/pgforge-backups/physical /opt/pgforge-backups/dumps 2>/dev/null | sort -u
    } > "$ALERTS/disk"
    sh "$NOTIFY" "WARNING ForgeBase: disk at ${USED_PCT}% - emergency backup pruning is active. Check the System page." || true
  fi
else
  [ -f "$ALERTS/disk" ] && rm -f "$ALERTS/disk" \
    && sh "$NOTIFY" "RESOLVED ForgeBase: disk back to ${USED_PCT}%." || true
fi

# The data filesystem gets its own watchdog, separate from the one above, and it
# is the one that matters most: Postgres survives having no backup space at all,
# but a full data filesystem stops it mid-transaction and then it cannot even
# finish crash recovery, because recovery itself has to write WAL. That is
# exactly how 2026-09-28 went: "could not write to file pg_wal/xlogtemp.27: No
# space left on device", in a restart loop, until space was freed by hand.
# Warn early at 80 so there is time to act, and shout at 90.
DATA_PCT="$(data_used_pct)"
if [ "${DATA_PCT:-0}" -ge 80 ]; then
  LEVEL=WARNING
  [ "${DATA_PCT:-0}" -ge 90 ] && LEVEL=CRITICAL
  if ! grep -q "^$LEVEL " "$ALERTS/data_disk" 2>/dev/null; then
    { echo "$LEVEL the database filesystem is ${DATA_PCT}% full."
      echo "At 100% Postgres cannot even restart: crash recovery needs to write WAL."
      df -h /opt/pgforge/data | tail -1
      echo "Largest consumers:"
      du -sh /opt/pgforge/data /opt/pgforge-backups/wal /opt/pgforge-backups/physical              /opt/pgforge-backups/dumps 2>/dev/null | sort -rh | head -4
    } > "$ALERTS/data_disk"
    sh "$NOTIFY" "$LEVEL ForgeBase: the DATABASE filesystem is ${DATA_PCT}% full. At 100% Postgres cannot restart at all. See the System page." || true
  fi
else
  [ -f "$ALERTS/data_disk" ] && rm -f "$ALERTS/data_disk"     && sh "$NOTIFY" "RESOLVED ForgeBase: database filesystem back to ${DATA_PCT}%." || true
fi

# Guard coverage: the 2026-09-28 outage happened because a storage path moved
# onto a filesystem no space check was looking at. That can recur the moment
# someone adds another bind mount, so verify it directly rather than trusting the
# hardcoded list: every device holding a ForgeBase storage path must be one the
# guard actually measures. This is the check that would have caught the original
# bug on day one.
COVERED="$(for p in /opt/pgforge/data /opt/pgforge-backups /opt/pgforge-backups/wal \
                    /opt/pgforge-backups/physical /opt/pgforge-backups/dumps; do
  [ -d "$p" ] && df --output=source "$p" 2>/dev/null | tail -1
done | sort -u)"
UNCOVERED=""
for p in /opt/pgforge/data /opt/pgforge/instances /opt/pgforge-backups/*; do
  [ -d "$p" ] || continue
  d="$(df --output=source "$p" 2>/dev/null | tail -1)"
  [ -n "$d" ] || continue
  # Loop-backed mounts (the btrfs image behind dedicated instances) are not a
  # separate capacity risk: their bytes are the image FILE, which is already
  # counted on whichever real filesystem holds it. Flagging them would be noise.
  case "$d" in /dev/loop*) continue ;; esac
  echo "$COVERED" | grep -qxF "$d" || UNCOVERED="$UNCOVERED$p ($d)  "
done
if [ -n "$UNCOVERED" ]; then
  if [ ! -f "$ALERTS/guard_blindspot" ]; then
    { echo "A ForgeBase storage path sits on a filesystem no disk guard is watching."
      echo "Unwatched: $UNCOVERED"
      echo "Add it to worst_used_pct in wal-prune.sh and backup.sh, or it fills up unnoticed."
    } > "$ALERTS/guard_blindspot"
    sh "$NOTIFY" "WARNING ForgeBase: a storage path is on an unmonitored filesystem ($UNCOVERED). This is how the 2026-09-28 outage happened." || true
  fi
else
  rm -f "$ALERTS/guard_blindspot" 2>/dev/null || true
fi

# One line per run recording what the guards actually measured, so a wrong
# reading shows up in the log instead of only in an outage.
echo "wal-prune: space data=$(data_used_pct)% worst=$(worst_used_pct)% (data on $(df --output=source /opt/pgforge/data 2>/dev/null | tail -1), dumps on $(df --output=source /opt/pgforge-backups/dumps 2>/dev/null | tail -1))"

# stale backups: the nightly run failed silently from 2026-08-27 to 2026-09-03
# because one corrupted comment line in backup.sh exited 127 before any dump ran.
# Nothing noticed, because the only evidence was a systemd unit failure nobody
# reads. This watchdog does not care WHY dumping stopped - it only asks whether
# a dump landed recently, which is the property that actually matters. 48h, so
# a single skipped night (reboot, long restore drill) is not an alert.
NEWEST_DUMP="$(find "$OUT/dumps" -maxdepth 1 -name '*.dump' -newermt '-48 hours' 2>/dev/null | head -1)"
if [ -z "$NEWEST_DUMP" ]; then
  if [ ! -f "$ALERTS/backup_stale" ]; then
    { AGE="$(find "$OUT/dumps" -maxdepth 1 -name '*.dump' -printf '%TY-%Tm-%Td %TH:%TM %p\n' 2>/dev/null | sort | tail -1)"
      echo "No database dump has completed in the last 48 hours - backups are not running."
      echo "Newest dump on disk: ${AGE:-none at all}"
      echo "Last run: $(systemctl show -p Result --value pgforge-backup.service 2>/dev/null || echo unknown). Run 'sh /opt/pgforge/bin/backup.sh' to see the error."
    } > "$ALERTS/backup_stale"
    sh "$NOTIFY" "WARNING ForgeBase: no database dump in 48h - backups are not running. See the System page." || true
  fi
else
  [ -f "$ALERTS/backup_stale" ] && rm -f "$ALERTS/backup_stale" \
    && sh "$NOTIFY" "RESOLVED ForgeBase: nightly dumps are landing again." || true
fi
