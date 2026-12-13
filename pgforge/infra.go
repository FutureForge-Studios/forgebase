package main

import (
	"log"
	"os"
	"os/exec"
	"regexp"
	"strings"
)

// infraRev marks the revision of on-box infrastructure (scripts/, systemd/)
// this binary expects. The self-updater only swaps the binary, so after an
// update the box's scripts and units can be stale; on boot, if the recorded
// revision differs, the reconciler runs scripts/apply-infra.sh --safe from the
// repo checkout to bring them current. Bump this whenever scripts/ or systemd/
// change in a release.
const infraRev = "14"

// reconcileInfra runs apply-infra.sh --safe when the box's installed infra is
// out of date, then applies zero-downtime Postgres safety settings. Runs in a
// goroutine after boot so it never delays serving.
func (a *app) reconcileInfra() {
	repoDir := ""
	if b, err := os.ReadFile("/opt/pgforge/repo_dir"); err == nil {
		repoDir = strings.TrimSpace(string(b))
	}
	if repoDir != "" {
		cur, _ := os.ReadFile("/opt/pgforge/infra_rev")
		if strings.TrimSpace(string(cur)) != infraRev {
			script := repoDir + "/scripts/apply-infra.sh"
			if _, err := os.Stat(script); err == nil {
				if out, err := exec.Command("sh", script, "--safe").CombinedOutput(); err != nil {
					log.Printf("infra reconcile failed: %v: %s", err, tail(string(out), 400))
				} else {
					// record the binary's expectation, superseding the git sha the
					// script wrote, so this only runs again after the next bump.
					os.WriteFile("/opt/pgforge/infra_rev", []byte(infraRev+"\n"), 0o644)
					log.Printf("infra reconciled to rev %s", infraRev)
				}
			}
		}
	}

	// The panel is the source of truth for retention. backup.sh reads
	// /opt/pgforge/<key>, the panel writes the settings row, and until now a box
	// where nobody ever opened the Backups form ran backup.sh's own hardcoded
	// defaults while the panel displayed different numbers. Worse, a box where the
	// form HAD been saved kept the old value forever, so changing a default here
	// silently did nothing. Mirroring on every boot deletes that whole class.
	for _, k := range []string{"retention_days", "dump_keep_daily", "dump_keep_weekly",
		"basebackup_keep", "offbox_keep_days"} {
		var v string
		if a.db.QueryRow(`SELECT value FROM settings WHERE key=$1`, k).Scan(&v) == nil && v != "" {
			os.WriteFile("/opt/pgforge/"+k, []byte(v), 0o644)
		}
	}

	// One-time sweep: dumps whose database no longer exists move to .trash
	// (7-day grace). Runs once per box (marker file), because after this,
	// dropProjectFully handles it at delete time.
	if _, err := os.Stat("/opt/pgforge/orphan_sweep_done"); err != nil {
		a.sweepOrphanDumps()
		os.WriteFile("/opt/pgforge/orphan_sweep_done", []byte("done\n"), 0o644)
	}

	// WAL safety settings. ALTER SYSTEM (not compose -c flags, which would
	// override it) so this works on every existing box with zero downtime -
	// all three are reloadable. Prevents a repeat of the 2026-08-22 disk-full
	// crash: bounded pg_wal, compressed WAL, small idle floor.
	if _, err := a.db.Exec(`ALTER SYSTEM SET min_wal_size = '128MB'`); err != nil {
		log.Printf("infra: min_wal_size: %v", err)
	}
	// zstd compresses full-page images far better than pglz ('on'). Measured
	// 2026-12-13 by freezing identical copies of 60k real rows after one
	// checkpoint: 125 MB of WAL uncompressed, 101 MB pglz, 94 MB lz4, 75 MB
	// zstd. A quarter less WAL means a smaller pg_wal and archive for the same
	// history. Builds without zstd reject the value; they keep pglz.
	if _, err := a.db.Exec(`ALTER SYSTEM SET wal_compression = 'zstd'`); err != nil {
		log.Printf("infra: wal_compression zstd unavailable (%v), using pglz", err)
		a.db.Exec(`ALTER SYSTEM SET wal_compression = 'on'`)
	}
	// max_wal_size is a ceiling, not a target, so raising it costs nothing until
	// the box is actually busy - and on a write-heavy box a low ceiling forces
	// checkpoints far more often than necessary. Only write it while it is still
	// untouched: an operator who raised it for a reason must not have it reset
	// on every boot. (Same rule apply-infra.sh uses for max_connections.)
	var src string
	if err := a.db.QueryRow(`SELECT source FROM pg_settings WHERE name = 'max_wal_size'`).Scan(&src); err == nil && src == "default" {
		if _, err := a.db.Exec(`ALTER SYSTEM SET max_wal_size = '1GB'`); err != nil {
			log.Printf("infra: max_wal_size: %v", err)
		}
	}
	a.db.Exec(`SELECT pg_reload_conf()`)
}

// sweepOrphanDumps moves dump files whose database no longer exists into
// dumps/.trash. A deleted project used to leave its dumps behind invisibly
// until the age ceiling; the grace-period trash makes the cleanup observable
// and reversible for a week.
func (a *app) sweepOrphanDumps() {
	const dumps = "/opt/pgforge-backups/dumps"
	ents, err := os.ReadDir(dumps)
	if err != nil {
		return
	}
	live := map[string]bool{}
	if rows, err := a.db.Query(`SELECT datname FROM pg_database WHERE NOT datistemplate`); err == nil {
		for rows.Next() {
			var d string
			rows.Scan(&d)
			live[d] = true
		}
		rows.Close()
	}
	if len(live) == 0 {
		return // never sweep on a failed query
	}
	re := regexp.MustCompile(`^(.+)-\d{4}-\d{2}-\d{2}(-\d{6})?\.dump$`)
	moved := map[string]bool{}
	for _, e := range ents {
		m := re.FindStringSubmatch(e.Name())
		if e.IsDir() || m == nil || live[m[1]] {
			continue
		}
		os.MkdirAll(dumps+"/.trash", 0o755)
		if os.Rename(dumps+"/"+e.Name(), dumps+"/.trash/"+e.Name()) == nil && !moved[m[1]] {
			moved[m[1]] = true
			a.auditRaw("system", "-", "orphan-dumps-trashed", m[1])
		}
	}
}

func tail(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[len(s)-n:]
}
