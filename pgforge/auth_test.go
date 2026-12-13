package main

import (
	"bytes"
	"database/sql"
	"encoding/base64"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Regression for the 2026-12-13 outage: the data disk filled, every NEW
// Postgres connection failed, and the panel read those errors as "signed out"
// (clearing the cookie) and as "wrong password" (logging FAILED LOGIN, which
// fail2ban turned into a ban of the owner's IP). A panel DB error must answer
// 503 and touch neither the cookie nor the failed-login counters.
func downApp(t *testing.T) *app {
	t.Helper()
	// port 1 refuses connections: every query errors, like a full disk did
	db, err := sql.Open("postgres", "host=127.0.0.1 port=1 user=x dbname=x sslmode=disable connect_timeout=2")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	return &app{
		cfg:       config{secret: []byte("test-secret"), panelUser: "breakglass", panelPass: "breakglass-pass"},
		db:        db,
		attempts:  map[string][]time.Time{},
		acctFails: map[string][]time.Time{},
	}
}

func TestAuthDBErrorIsNotALogout(t *testing.T) {
	a := downApp(t)
	b64 := base64.RawURLEncoding.EncodeToString([]byte("Saurabh"))
	exp := strconv.FormatInt(time.Now().Add(time.Hour).Unix(), 10)
	sid := "abc123"
	cookie := b64 + "." + exp + "." + sid + "." + a.sign("session:"+exp+":"+b64+":"+sid)

	called := false
	h := a.auth(func(w http.ResponseWriter, r *http.Request) { called = true })
	req := httptest.NewRequest("POST", "/delete", strings.NewReader("slug=x&confirm=x"))
	req.Header.Set("Accept", "text/html")
	req.AddCookie(&http.Cookie{Name: "pgforge_session", Value: cookie})
	rec := httptest.NewRecorder()
	h(rec, req)

	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("status = %d (Location %q), want 503", rec.Code, rec.Header().Get("Location"))
	}
	if called {
		t.Fatal("handler ran although the session could not be verified")
	}
	if sc := rec.Header().Get("Set-Cookie"); sc != "" {
		t.Fatalf("cookie was touched on a DB error: %q", sc)
	}
	// authTmpl.Execute's error is ignored, so a broken page would still be a 503
	if !strings.Contains(rec.Body.String(), "You have not been signed out") {
		t.Fatal("the 503 page did not render its message")
	}
}

func TestLoginDBErrorIsNotAFailedLogin(t *testing.T) {
	a := downApp(t)
	var logs bytes.Buffer
	log.SetOutput(&logs)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })

	form := url.Values{"email": {"owner@example.test"}, "pass": {"right-password"}}
	req := httptest.NewRequest("POST", "/login", strings.NewReader(form.Encode()))
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "text/html")
	rec := httptest.NewRecorder()
	a.loginSubmit(rec, req)

	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want 503", rec.Code)
	}
	if strings.Contains(logs.String(), "FAILED LOGIN") {
		t.Fatal("DB error was logged as FAILED LOGIN - fail2ban would ban this IP")
	}
	if len(a.attempts) != 0 || len(a.acctFails) != 0 {
		t.Fatalf("DB error counted as a failed attempt: attempts=%v acctFails=%v", a.attempts, a.acctFails)
	}
}
