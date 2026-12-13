package main

import (
	"context"
	"database/sql"
	"errors"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"html/template"
	"log"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/bcrypt"
)

func ctxWith(r *http.Request, k ctxKey, v string) context.Context {
	return context.WithValue(r.Context(), k, v)
}

// ----------------------------------------------------------------- sessions
//
// Cookie value: base64(name) . exp . hmac("session:"+exp+":"+b64name). The name
// is display-only; the HMAC is what authorises. A separate break-glass path
// accepts the env PANEL_USER/PANEL_PASS so we can never be locked out.

func (a *app) sign(msg string) string {
	m := hmac.New(sha256.New, a.cfg.secret)
	m.Write([]byte(msg))
	return hex.EncodeToString(m.Sum(nil))
}

// setSession fails (and sets no cookie) when the session row cannot be stored:
// a cookie with no row behind it is rejected on the very next request, which
// is a login that silently bounces straight back to the login page.
func (a *app) setSession(w http.ResponseWriter, r *http.Request, name string, remember bool) error {
	ttl := 12 * time.Hour
	if remember {
		ttl = 7 * 24 * time.Hour // "remember me" on a trusted device
	}
	// Sessions are HMAC cookies AND server-side rows: the row is what makes
	// "sign out that device" possible, and its absence kills a stolen cookie.
	sid := randHex(16)
	ua := r.UserAgent()
	if len(ua) > 200 {
		ua = ua[:200]
	}
	if _, err := a.db.Exec(`INSERT INTO panel_sessions(id, user_name, ip, ua, expires_at)
		VALUES ($1,$2,$3,$4,$5)`, sid, name, clientIP(r), ua, time.Now().Add(ttl)); err != nil {
		return err
	}
	exp := strconv.FormatInt(time.Now().Add(ttl).Unix(), 10)
	b64 := base64.RawURLEncoding.EncodeToString([]byte(name))
	val := b64 + "." + exp + "." + sid + "." + a.sign("session:"+exp+":"+b64+":"+sid)
	http.SetCookie(w, &http.Cookie{
		Name: "pgforge_session", Value: val, Path: "/",
		// Secure only when the request is actually HTTPS, so the cookie works
		// behind Caddy (production) and on a plain-HTTP dev/test box alike.
		HttpOnly: true, Secure: requestIsHTTPS(r), SameSite: http.SameSiteLaxMode, MaxAge: int(ttl.Seconds()),
	})
	return nil
}

// dbUnavailable answers when the panel's own database cannot be queried. It
// must never look like "signed out" or "wrong password". On 2026-12-13 a full
// data disk made every NEW Postgres connection fail: the session lookup read
// the error as "no session", the user-exists check then cleared the cookie,
// and logins that hit the error were logged as FAILED LOGIN until fail2ban
// banned the owner's IP. Nothing is changed and no cookie is touched here.
func (a *app) dbUnavailable(w http.ResponseWriter, r *http.Request, err error) {
	log.Printf("panel db unavailable on %s %s: %v", r.Method, r.URL.Path, err)
	w.Header().Set("Retry-After", "10")
	if !strings.Contains(r.Header.Get("Accept"), "text/html") {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"message": "panel database unavailable, retry shortly"})
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusServiceUnavailable)
	authTmpl.Execute(w, map[string]any{
		"Title":    "Database unavailable",
		"Subtitle": "ForgeBase could not reach its own database just now.",
		"Body": template.HTML(`<p class="muted" style="font-size:13px;margin:0 0 1rem">This request was not processed and nothing was changed. You have not been signed out. ` +
			`Try again in a moment. If it keeps happening, the data disk may be full.</p>` +
			`<a class="btn btn-primary" href="/">Try again</a>`),
		"Brand": brandBurst(true),
	})
}

// hashPassword bcrypts a password, rejecting inputs over bcrypt's 72-byte limit
// (x/crypto returns an error there; discarding it stored an empty hash and
// locked the account out permanently).
func hashPassword(pw string) (string, error) {
	if len(pw) > 72 {
		return "", bcrypt.ErrPasswordTooLong
	}
	b, err := bcrypt.GenerateFromPassword([]byte(pw), bcrypt.DefaultCost)
	return string(b), err
}

// sessionName returns the signed-in user. err is set only when the panel
// database could not answer: that is "unknown", never "signed out" (see
// dbUnavailable), so callers that gate access must not treat it as !ok.
func (a *app) sessionName(r *http.Request) (string, bool, error) {
	c, err := r.Cookie("pgforge_session")
	if err != nil {
		return "", false, nil
	}
	parts := strings.SplitN(c.Value, ".", 4)
	if len(parts) == 3 {
		// legacy cookie (pre session-rows): honored until it expires
		b64, exp, sig := parts[0], parts[1], parts[2]
		e, err := strconv.ParseInt(exp, 10, 64)
		if err != nil || time.Now().Unix() > e {
			return "", false, nil
		}
		if subtle.ConstantTimeCompare([]byte(a.sign("session:"+exp+":"+b64)), []byte(sig)) != 1 {
			return "", false, nil
		}
		nb, _ := base64.RawURLEncoding.DecodeString(b64)
		return string(nb), true, nil
	}
	if len(parts) != 4 {
		return "", false, nil
	}
	b64, exp, sid, sig := parts[0], parts[1], parts[2], parts[3]
	e, err := strconv.ParseInt(exp, 10, 64)
	if err != nil || time.Now().Unix() > e {
		return "", false, nil
	}
	if subtle.ConstantTimeCompare([]byte(a.sign("session:"+exp+":"+b64+":"+sid)), []byte(sig)) != 1 {
		return "", false, nil
	}
	// the server-side row is the revocation switch: no row, no session
	var live bool
	if err := a.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM panel_sessions WHERE id=$1 AND expires_at > now())`, sid).Scan(&live); err != nil {
		return "", false, err
	}
	if !live {
		return "", false, nil
	}
	a.db.Exec(`UPDATE panel_sessions SET last_seen=now(), ip=$2
		WHERE id=$1 AND last_seen < now() - interval '5 minutes'`, sid, clientIP(r))
	nb, _ := base64.RawURLEncoding.DecodeString(b64)
	return string(nb), true, nil
}

// sessionID returns the current request's session row id ("" for legacy or
// API-key auth) so the Account page can mark "this device".
func (a *app) sessionID(r *http.Request) string {
	c, err := r.Cookie("pgforge_session")
	if err != nil {
		return ""
	}
	parts := strings.SplitN(c.Value, ".", 4)
	if len(parts) != 4 {
		return ""
	}
	return parts[2]
}

// currentUser reads the display name off the request (set by middleware).
type ctxKey int

const userKey ctxKey = 0

func currentUser(r *http.Request) string {
	if v, ok := r.Context().Value(userKey).(string); ok {
		return v
	}
	return ""
}

func (a *app) auth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		name, ok, err := a.sessionName(r)
		if err != nil {
			a.dbUnavailable(w, r, err)
			return
		}
		if !ok {
			// Personal API keys authenticate programmatic callers (the CLI):
			// Authorization: Bearer fbk_<token>, matched by stored hash.
			if tok := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer "); strings.HasPrefix(tok, "pgf_") {
				sum := sha256.Sum256([]byte(tok))
				var email string
				if a.db.QueryRow(`SELECT owner_email FROM user_api_keys WHERE token_hash=$1`,
					hex.EncodeToString(sum[:])).Scan(&email) == nil {
					a.db.Exec(`UPDATE user_api_keys SET last_used=now() WHERE token_hash=$1`, hex.EncodeToString(sum[:]))
					var uname string
					if a.db.QueryRow(`SELECT name FROM users WHERE email=$1`, email).Scan(&uname) == nil {
						r = r.WithContext(ctxWith(r, userKey, uname))
						next(w, r)
						return
					}
				}
				writeJSON(w, 401, map[string]string{"message": "invalid API key"})
				return
			}
			http.Redirect(w, r, "/login", http.StatusSeeOther)
			return
		}
		// A valid HMAC isn't enough: confirm the account still exists, so a
		// removed member's outstanding 12h cookie stops working immediately
		// instead of retaining full access. The break-glass env admin has no DB
		// row and is exempt.
		if name != a.cfg.panelUser {
			var exists bool
			if err := a.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM users WHERE name=$1)`, name).Scan(&exists); err != nil {
				a.dbUnavailable(w, r, err) // NOT "no such user": that branch deletes the cookie
				return
			}
			if !exists {
				http.SetCookie(w, &http.Cookie{Name: "pgforge_session", Value: "", Path: "/", MaxAge: -1})
				http.Redirect(w, r, "/login", http.StatusSeeOther)
				return
			}
		}
		// Legacy cookie (pre session-rows, 3 parts): upgrade it in place by
		// minting a session row + a fresh cookie, so this device shows up in
		// Devices & sessions and becomes individually revocable. One-time
		// per device - every device upgrades on its next request.
		if c, cerr := r.Cookie("pgforge_session"); cerr == nil && strings.Count(c.Value, ".") == 2 &&
			r.Method == http.MethodGet && strings.Contains(r.Header.Get("Accept"), "text/html") {
			remember := false
			if parts := strings.SplitN(c.Value, ".", 3); len(parts) == 3 {
				if e, perr := strconv.ParseInt(parts[1], 10, 64); perr == nil {
					remember = time.Until(time.Unix(e, 0)) > 24*time.Hour
				}
			}
			a.setSession(w, r, name, remember)
		}
		r = r.WithContext(ctxWith(r, userKey, name))
		next(w, r)
	}
}

// ----------------------------------------------------------------- login

func (a *app) loginPage(w http.ResponseWriter, r *http.Request) {
	if _, ok, _ := a.sessionName(r); ok {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	var n int
	a.db.QueryRow(`SELECT count(*) FROM users`).Scan(&n)
	a.renderAuth(w, "Welcome back", "Sign in to your ForgeBase dashboard",
		renderContent(loginForm, map[string]any{"Err": r.URL.Query().Get("m"), "NoUsers": n == 0}))
}

func (a *app) loginSubmit(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	if a.rateLimited(ip) {
		a.renderAuth(w, "Slow down", "", renderContent(loginForm, map[string]any{"Err": "Too many attempts. Wait 10 minutes."}))
		return
	}
	id := strings.TrimSpace(r.FormValue("email"))
	pass := r.FormValue("pass")
	remember := r.FormValue("remember") == "on"

	// Break-glass env admin FIRST, and never subject to the account lockout:
	// otherwise 5 junk attempts against the (guessable) PANEL_USER would lock
	// the emergency door for 15 minutes. Wrong break-glass creds still fall
	// through to the normal failure path (IP limits, delays, fail2ban).
	if subtle.ConstantTimeCompare([]byte(id), []byte(a.cfg.panelUser)) == 1 &&
		subtle.ConstantTimeCompare([]byte(pass), []byte(a.cfg.panelPass)) == 1 {
		if err := a.setSession(w, r, a.cfg.panelUser, remember); err != nil {
			a.dbUnavailable(w, r, err)
			return
		}
		a.auditRaw(a.cfg.panelUser, ip, "login", "panel (admin)")
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}

	// Resolve the account BEFORE the lockout check, and key the lockout by the
	// canonical email - an account is reachable by email OR name, so keying on
	// the raw submitted id would give an attacker two alias keys per account.
	// A lookup ERROR is not a wrong password: counting it as one logs FAILED
	// LOGIN, and three of those get the user's IP banned by fail2ban.
	var name, email, hash string
	err := a.db.QueryRow(`SELECT name, email, pass_hash FROM users
		WHERE lower(email)=lower($1) OR lower(name)=lower($1)`, id).
		Scan(&name, &email, &hash)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		a.dbUnavailable(w, r, err)
		return
	}
	found := err == nil
	lockKey := id
	if found {
		lockKey = email
	}
	// Per-ACCOUNT lockout: 5 failed attempts within 15 minutes lock the
	// account for the window, even with the right password afterward. This is
	// what per-IP limits cannot do against one-attempt-per-IP botnets.
	if a.acctLocked(lockKey) {
		a.auditRaw(id, ip, "login-locked", "panel")
		a.renderAuth(w, "Locked", "", renderContent(loginForm, map[string]any{"Err": "This account is temporarily locked after repeated failed attempts. Try again in 15 minutes."}))
		return
	}
	if found && bcrypt.CompareHashAndPassword([]byte(hash), []byte(pass)) == nil {
		// fail CLOSED: an unreadable 2FA flag must not mean "no 2FA"
		sec, on, err := a.userTOTP(name)
		if err != nil {
			a.dbUnavailable(w, r, err)
			return
		}
		if on && sec != "" {
			a.auditRaw(name, ip, "login-2fa-pending", "panel")
			a.renderAuth(w, "Two-factor code", "Enter the 6-digit code from your authenticator app.",
				renderContent(totpForm, map[string]any{"Token": a.preauthToken(name, remember)}))
			return
		}
		if err := a.setSession(w, r, name, remember); err != nil {
			a.dbUnavailable(w, r, err)
			return
		}
		a.auditRaw(name, ip, "login", "panel")
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	a.recordAttempt(ip)
	a.recordAcctFail(lockKey)
	a.auditRaw(id, ip, "login-failed", "panel")
	log.Printf("FAILED LOGIN ip=%s user=%q", ip, id) // parseable for fail2ban
	// Slow bots down: every failure costs a second, and during a platform-wide
	// failure surge (distributed attack) it costs four. Also fires a Discord
	// alert (max one per hour) so the operator sees the attack live.
	delay := time.Second
	if a.loginSurge() {
		delay = 4 * time.Second
	}
	time.Sleep(delay)
	a.renderAuth(w, "Welcome back", "", renderContent(loginForm, map[string]any{"Err": "Wrong email or password."}))
}

// acctLocked reports whether an account id has >=5 failed logins in 15 min.
func (a *app) acctLocked(id string) bool {
	key := strings.ToLower(strings.TrimSpace(id))
	a.mu.Lock()
	defer a.mu.Unlock()
	cut := time.Now().Add(-15 * time.Minute)
	keep := a.acctFails[key][:0]
	for _, t := range a.acctFails[key] {
		if t.After(cut) {
			keep = append(keep, t)
		}
	}
	if len(keep) == 0 {
		delete(a.acctFails, key)
	} else {
		a.acctFails[key] = keep
	}
	return len(keep) >= 5
}

func (a *app) recordAcctFail(id string) {
	key := strings.ToLower(strings.TrimSpace(id))
	a.mu.Lock()
	a.acctFails[key] = append(a.acctFails[key], time.Now())
	a.mu.Unlock()
}

// loginSurge reports whether the platform as a whole is seeing a brute-force
// wave (>=15 failed logins across all IPs in 10 min) and, at most once an
// hour, pushes a Discord alert about it.
func (a *app) loginSurge() bool {
	a.mu.Lock()
	total := 0
	cut := time.Now().Add(-10 * time.Minute)
	for _, ts := range a.attempts {
		for _, t := range ts {
			if t.After(cut) {
				total++
			}
		}
	}
	ips := len(a.attempts)
	alert := total >= 15 && time.Since(a.surgeAlertAt) > time.Hour
	if alert {
		a.surgeAlertAt = time.Now()
	}
	a.mu.Unlock()
	if alert {
		go a.notifyDiscord(fmt.Sprintf(
			"⚠️ ForgeBase: %d failed panel logins in the last 10 minutes from ~%d IPs. Lockouts, slowdowns and fail2ban are active - review the audit log.",
			total, ips))
	}
	return total >= 15
}

func (a *app) logout(w http.ResponseWriter, r *http.Request) {
	if sid := a.sessionID(r); sid != "" {
		a.db.Exec(`DELETE FROM panel_sessions WHERE id=$1`, sid)
	}
	http.SetCookie(w, &http.Cookie{Name: "pgforge_session", Value: "", Path: "/", MaxAge: -1})
	http.Redirect(w, r, "/login", http.StatusSeeOther)
}

// ----------------------------------------------------------------- register

func (a *app) registerPage(w http.ResponseWriter, r *http.Request) {
	if _, ok, _ := a.sessionName(r); ok {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	var n int
	a.db.QueryRow(`SELECT count(*) FROM users`).Scan(&n)
	if n > 0 {
		// invite-only: registration is closed once the first owner exists
		a.renderAuth(w, "Invite only", "Registration is closed",
			renderContent(closedForm, nil))
		return
	}
	a.renderAuth(w, "Create your account", "Set up the first owner of your ForgeBase platform",
		renderContent(registerForm, map[string]any{"Err": r.URL.Query().Get("m")}))
}

func (a *app) registerSubmit(w http.ResponseWriter, r *http.Request) {
	name := strings.TrimSpace(r.FormValue("name"))
	email := strings.ToLower(strings.TrimSpace(r.FormValue("email")))
	pass := r.FormValue("pass")
	fail := func(msg string) {
		a.renderAuth(w, "Create your account", "",
			renderContent(registerForm, map[string]any{"Err": msg, "Name": name, "Email": email}))
	}
	// invite-only: only the very first account may self-register (becomes owner);
	// everyone else must be invited by an owner from the Team page.
	var existing int
	a.db.QueryRow(`SELECT count(*) FROM users`).Scan(&existing)
	if existing > 0 {
		a.renderAuth(w, "Invite only", "Registration is closed", renderContent(closedForm, nil))
		return
	}
	if name == "" || !strings.Contains(email, "@") || len(pass) < 8 {
		fail("Enter a name, a valid email, and a password of at least 8 characters.")
		return
	}
	var exists bool
	a.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM users WHERE lower(email)=$1)`, email).Scan(&exists)
	if exists {
		fail("An account with that email already exists.")
		return
	}
	hash, err := hashPassword(pass)
	if err != nil {
		fail("Password is too long (max 72 characters).")
		return
	}
	// Atomic first-owner insert: only succeeds while the users table is still
	// empty, so two concurrent registrations on a fresh deploy can't both become
	// owner (the second inserts 0 rows).
	res, err := a.db.Exec(`INSERT INTO users(name,email,pass_hash,role)
		SELECT $1,$2,$3,'owner' WHERE NOT EXISTS (SELECT 1 FROM users)`,
		name, email, string(hash))
	if err != nil {
		fail("Could not create account: " + err.Error())
		return
	}
	if n, _ := res.RowsAffected(); n == 0 {
		a.renderAuth(w, "Invite only", "Registration is closed", renderContent(closedForm, nil))
		return
	}
	a.auditRaw(email, clientIP(r), "register", name)
	a.setSession(w, r, name, false)
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

// ----------------------------------------------------------------- invites

// parseInvite validates a signed invite token and returns the email if valid.
func (a *app) parseInvite(token string) (string, bool) {
	payload, ok := a.verifyState(token)
	if !ok {
		return "", false
	}
	f := strings.Split(payload, "|")
	if len(f) != 3 || f[0] != "invite" {
		return "", false
	}
	exp, err := strconv.ParseInt(f[2], 10, 64)
	if err != nil || time.Now().Unix() > exp {
		return "", false
	}
	return f[1], true
}

func (a *app) invitePage(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	email, ok := a.parseInvite(token)
	if !ok {
		a.renderAuth(w, "Invite expired", "This invite link is invalid or has expired",
			renderContent(closedForm, nil))
		return
	}
	a.renderAuth(w, "Set your password", "Finish joining as "+email,
		renderContent(inviteForm, map[string]any{"Token": token, "Email": email}))
}

func (a *app) inviteSubmit(w http.ResponseWriter, r *http.Request) {
	token := r.FormValue("token")
	email, ok := a.parseInvite(token)
	if !ok {
		a.renderAuth(w, "Invite expired", "", renderContent(closedForm, nil))
		return
	}
	pass := r.FormValue("pass")
	if len(pass) < 8 {
		a.renderAuth(w, "Set your password", "Finish joining as "+email,
			renderContent(inviteForm, map[string]any{"Token": token, "Email": email, "Err": "Password must be at least 8 characters."}))
		return
	}
	var name string
	var pending bool
	if a.db.QueryRow(`SELECT name, invite_pending FROM users WHERE lower(email)=$1`, email).Scan(&name, &pending) != nil {
		a.renderAuth(w, "Invite expired", "", renderContent(closedForm, nil))
		return
	}
	// One-time: once accepted, the invite link is dead (it was reusable for its
	// whole 7-day life and could reset the member's password repeatedly).
	if !pending {
		a.renderAuth(w, "Invite already used", "This invite has already been accepted. Use the login page.",
			renderContent(closedForm, nil))
		return
	}
	hash, err := hashPassword(pass)
	if err != nil {
		a.renderAuth(w, "Set your password", "Finish joining as "+email,
			renderContent(inviteForm, map[string]any{"Token": token, "Email": email, "Err": "Password is too long (max 72 characters)."}))
		return
	}
	a.db.Exec(`UPDATE users SET pass_hash=$1, invite_pending=false WHERE lower(email)=$2`, string(hash), email)
	a.auditRaw(email, clientIP(r), "invite-accept", "")
	a.setSession(w, r, name, false)
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

// ----------------------------------------------------------------- account

func (a *app) accountPage(w http.ResponseWriter, r *http.Request) {
	name := currentUser(r)
	var email, first, last string
	hasRow := a.db.QueryRow(`SELECT email, coalesce(first_name,''), coalesce(last_name,'') FROM users WHERE name=$1`, name).
		Scan(&email, &first, &last) == nil

	type keyRow struct{ ID, Name, Prefix, Created, LastUsed string }
	var keys []keyRow
	if email != "" {
		rows, _ := a.db.Query(`SELECT id, name, token_prefix, to_char(created_at,'Mon DD, YYYY'),
			coalesce(to_char(last_used,'Mon DD, YYYY'),'never') FROM user_api_keys WHERE owner_email=$1 ORDER BY created_at DESC`, email)
		if rows != nil {
			for rows.Next() {
				var k keyRow
				rows.Scan(&k.ID, &k.Name, &k.Prefix, &k.Created, &k.LastUsed)
				keys = append(keys, k)
			}
			rows.Close()
		}
	}
	aiBase, _, aiModel := a.aiConfigFor(name)
	var aiHasKey bool
	a.db.QueryRow(`SELECT ai_key_enc IS NOT NULL FROM users WHERE name=$1`, name).Scan(&aiHasKey)
	totpSec, totpOn, _ := a.userTOTP(name)
	// authenticator label: the EMAIL identifies the account (owner request);
	// the display name only as a fallback when no email is set
	totpLabel := email
	if totpLabel == "" {
		totpLabel = name
	}
	type sessRow struct {
		ID, IP, UA, Created, LastSeen string
		Current                       bool
	}
	var sessions []sessRow
	curSID := a.sessionID(r)
	if srows, err := a.db.Query(`SELECT id, ip, ua, to_char(created_at,'Mon DD, HH24:MI'),
			to_char(last_seen,'Mon DD, HH24:MI') FROM panel_sessions
			WHERE user_name=$1 AND expires_at > now() ORDER BY last_seen DESC`, name); err == nil {
		for srows.Next() {
			var s sessRow
			srows.Scan(&s.ID, &s.IP, &s.UA, &s.Created, &s.LastSeen)
			s.Current = s.ID == curSID
			if len(s.UA) > 70 {
				s.UA = s.UA[:70] + "..."
			}
			sessions = append(sessions, s)
		}
		srows.Close()
	}
	content := renderContent(accountBody, map[string]any{
		"User": name, "Email": email, "First": first, "Last": last,
		"HasRow": hasRow, "Keys": keys, "NewKey": r.URL.Query().Get("k"),
		"TOTPSecret": totpSec, "TOTPOn": totpOn,
		"AIBase": aiBase, "AIModel": aiModel, "AIHasKey": aiHasKey,
		"Sessions": sessions,
		"TOTPUri":  "otpauth://totp/ForgeBase:" + url.PathEscape(totpLabel) + "?secret=" + totpSec + "&issuer=ForgeBase",
	})
	a.renderShell(w, r, shellData{Title: "Account", Nav: "account",
		Crumbs: []crumb{{Label: "Account"}}}, content)
}

func (a *app) updateProfile(w http.ResponseWriter, r *http.Request) {
	name := currentUser(r)
	first := strings.TrimSpace(r.FormValue("first"))
	last := strings.TrimSpace(r.FormValue("last"))
	if _, err := a.db.Exec(`UPDATE users SET first_name=$1, last_name=$2 WHERE name=$3`, first, last, name); err != nil {
		redirectErr(w, r, "/account", "Could not save profile.")
		return
	}
	a.audit(r, "profile-update", name)
	redirectMsg(w, r, "/account", "Profile saved.")
}

func (a *app) changeEmail(w http.ResponseWriter, r *http.Request) {
	name := currentUser(r)
	email := strings.ToLower(strings.TrimSpace(r.FormValue("email")))
	if !strings.Contains(email, "@") {
		redirectErr(w, r, "/account", "Enter a valid email.")
		return
	}
	if _, err := a.db.Exec(`UPDATE users SET email=$1 WHERE name=$2`, email, name); err != nil {
		redirectErr(w, r, "/account", "That email is already in use.")
		return
	}
	a.audit(r, "change-email", email)
	redirectMsg(w, r, "/account", "Email updated.")
}

func (a *app) createAPIKey(w http.ResponseWriter, r *http.Request) {
	name := currentUser(r)
	label := strings.TrimSpace(r.FormValue("name"))
	if label == "" {
		label = "api key"
	}
	var email string
	if a.db.QueryRow(`SELECT email FROM users WHERE name=$1`, name).Scan(&email) != nil {
		redirectErr(w, r, "/account", "The built-in admin login cannot own API keys; register an account first.")
		return
	}
	token := "pgf_" + randHex(24)
	sum := sha256.Sum256([]byte(token))
	a.db.Exec(`INSERT INTO user_api_keys(owner_email,name,token_prefix,token_hash) VALUES ($1,$2,$3,$4)`,
		email, label, token[:12], hex.EncodeToString(sum[:]))
	a.audit(r, "apikey-create", label)
	redirectMsg(w, r, "/account?k="+token, "API key created - copy it now, it won't be shown again.")
}

func (a *app) revokeAPIKey(w http.ResponseWriter, r *http.Request) {
	name := currentUser(r)
	id := r.FormValue("id")
	var email string
	a.db.QueryRow(`SELECT email FROM users WHERE name=$1`, name).Scan(&email)
	a.db.Exec(`DELETE FROM user_api_keys WHERE id=$1 AND owner_email=$2`, id, email)
	a.audit(r, "apikey-revoke", email)
	redirectMsg(w, r, "/account", "API key revoked.")
}

func (a *app) changePassword(w http.ResponseWriter, r *http.Request) {
	name := currentUser(r)
	cur := r.FormValue("current")
	next := r.FormValue("new")
	if len(next) < 8 {
		redirectErr(w, r, "/account", "New password must be at least 8 characters.")
		return
	}
	var hash string
	err := a.db.QueryRow(`SELECT pass_hash FROM users WHERE name=$1`, name).Scan(&hash)
	if err != nil {
		// env break-glass account has no DB row; tell them to register
		redirectErr(w, r, "/account", "This is the built-in admin login; create a real account on the register page to manage a password.")
		return
	}
	if bcrypt.CompareHashAndPassword([]byte(hash), []byte(cur)) != nil {
		redirectErr(w, r, "/account", "Current password is incorrect.")
		return
	}
	nh, err := hashPassword(next)
	if err != nil {
		redirectErr(w, r, "/account", "New password is too long (max 72 characters).")
		return
	}
	a.db.Exec(`UPDATE users SET pass_hash=$1 WHERE name=$2`, string(nh), name)
	a.audit(r, "change-password", "")
	redirectMsg(w, r, "/account", "Password updated.")
}

// renderAuth renders a standalone auth page (login/register) with the aurora shell.
func (a *app) renderAuth(w http.ResponseWriter, title, subtitle string, body template.HTML) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	authTmpl.Execute(w, map[string]any{
		"Title": title, "Subtitle": subtitle, "Body": body, "Brand": brandBurst(true),
	})
}

// revokePanelSession signs one of the CURRENT user's devices out; with
// others=1 it revokes every session except the one making the request.
func (a *app) revokePanelSession(w http.ResponseWriter, r *http.Request) {
	user := currentUser(r)
	cur := a.sessionID(r)
	if r.FormValue("others") == "1" {
		a.db.Exec(`DELETE FROM panel_sessions WHERE user_name=$1 AND id <> $2`, user, cur)
		a.audit(r, "sessions-revoke-others", user)
		redirectMsg(w, r, "/account", "Signed out everywhere else.")
		return
	}
	id := r.FormValue("id")
	a.db.Exec(`DELETE FROM panel_sessions WHERE user_name=$1 AND id=$2`, user, id)
	a.audit(r, "session-revoke", user)
	if id == cur {
		http.SetCookie(w, &http.Cookie{Name: "pgforge_session", Value: "", Path: "/", MaxAge: -1})
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	redirectMsg(w, r, "/account", "That device is signed out.")
}
