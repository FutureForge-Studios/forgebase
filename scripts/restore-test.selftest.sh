#!/bin/sh
#
# Offline self-test for restore-test.sh. Fake docker + df on PATH, temp dirs:
# it never touches Postgres or a real path, so it is safe to run anywhere,
# including on prod. Asserts the two fixes from the 2026-12-13 disk-full outage:
#   - the space guard measures the CLUSTER filesystem, with an 80% ceiling
#   - a drop that leaves the scratch DB behind is logged AND raised as an alert
# Run: sh scripts/restore-test.selftest.sh   (exit 0 = all hold)
set -u
here=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/out/dumps" "$T/alerts"
head -c 1048576 /dev/zero > "$T/out/dumps/demo-2026-12-01.dump" # 1 MB -> needs 4096 KB

cat > "$T/bin/df" <<'EOF'
#!/bin/sh
echo "df $*" >> "$FAKE_LOG"
echo "1K-blocks Used"
echo "$FAKE_SIZE $FAKE_USED"
EOF
cat > "$T/bin/docker" <<'EOF'
#!/bin/sh
echo "docker $*" >> "$FAKE_LOG"
case "$*" in
  *"from pg_database"*) [ "$FAKE_STUCK" = 1 ] && echo 1 ;;
  *"select count(*)"*) echo 5 ;;
  *"drop database"*) [ "$FAKE_STUCK" = 1 ] && { echo "ERROR: boom" >&2; exit 1; } ;;
esac
exit 0
EOF
chmod +x "$T/bin/df" "$T/bin/docker"

run() {
  : > "$T/calls"; rm -f "$T/out/restore-test.log" "$T/alerts/restore_test_stranded"
  FAKE_LOG="$T/calls" FAKE_SIZE=$1 FAKE_USED=$2 FAKE_STUCK=$3 \
    OUT="$T/out" ALERTS="$T/alerts" PATH="$T/bin:$PATH" sh "$here/restore-test.sh" 2>/dev/null
}
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }

# 1. 100 MB disk, 78 MB used, +4 MB restore = 82% > 80 -> SKIP, nothing restored
run 102400 79872 0
check "guard measures /opt/pgforge/data, not the backup dir" 'grep -q "df .*/opt/pgforge/data" "$T/calls"'
check "skips when the restore would pass 80%" 'grep -q SKIP "$T/out/restore-test.log"'
check "nothing restored on a skip" '! grep -q pg_restore "$T/calls"'

# 2. plenty of room -> restores, PASSes, drops WITH (FORCE), no alert
run 102400 10240 0
check "passes when there is room" 'grep -q PASS "$T/out/restore-test.log"'
check "drops WITH (FORCE)" 'grep -q "with (force)" "$T/calls"'
check "no alert when the drop works" '[ ! -f "$T/alerts/restore_test_stranded" ]'

# 3. the drop fails and the DB stays -> FAIL in the log + alert file
run 102400 10240 1
check "a stuck drop is logged" 'grep -q "FAIL could not drop" "$T/out/restore-test.log"'
check "a stuck drop raises a System-page alert" '[ -s "$T/alerts/restore_test_stranded" ]'

[ "$fail" = 0 ] && echo "selftest: all hold" || echo "selftest: FAILURES above"
exit "$fail"
