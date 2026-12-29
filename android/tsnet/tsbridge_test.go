package tsbridge

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"tailscale.com/tsnet"
)

// Direct mode end to end: Start (no deadlock), forward an HTTP request to a
// fake ABS, count bytes, write events; no tailnet node is started.
func TestDirectForward(t *testing.T) {
	abs := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"app":"audiobookshelf"}`)
	})}
	absLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go abs.Serve(absLn)
	defer abs.Close()
	directTargets = []string{absLn.Addr().String()}
	free, _ := net.Listen("tcp", "127.0.0.1:0")
	listenAddr = free.Addr().String()
	free.Close()
	freeCast, _ := net.Listen("tcp", "127.0.0.1:0")
	castListenAddr = freeCast.Addr().String()
	freeCast.Close()

	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "tsbridge-mode"), []byte("direct"), 0o600)
	// Pretend a login exists so Start doesn't bring the node up.
	os.WriteFile(filepath.Join(dir, "tsbridge-loggedin"), []byte("100.64.0.1"), 0o600)
	done := make(chan error, 1)
	go func() { done <- Start(dir, dir, "test") }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Start blocked")
	}
	defer Stop()
	resp, err := http.Get("http://" + listenAddr + "/status")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if !strings.Contains(string(body), "audiobookshelf") {
		t.Fatalf("body %q", body)
	}
	var st map[string]any
	if err := json.Unmarshal([]byte(Status()), &st); err != nil {
		t.Fatal(err)
	}
	if st["route"] != "direct" || st["mode"] != "direct" || st["state"] != "down" || st["bytesDirect"].(float64) <= 0 {
		t.Fatalf("status %v", st)
	}
	time.Sleep(100 * time.Millisecond)
	ev, _ := os.ReadFile(filepath.Join(dir, "tsbridge.jsonl"))
	if !strings.Contains(string(ev), `"event":"listen"`) || !strings.Contains(string(ev), `"event":"route"`) {
		t.Fatalf("events %s", ev)
	}
}

func TestParseInterfaces(t *testing.T) {
	ifs, _ := parseInterfaces("wlan0 30 1500 true true false false true | fe80::2f60:2c82:4163:8389%wlan0/64 10.1.10.131/24\nlo 1 65536 true false true false false | 127.0.0.1/8\n")
	if len(ifs) != 2 || len(ifs[0].AltAddrs) != 2 || !ifs[1].IsLoopback() || ifs[0].Name != "wlan0" {
		t.Fatalf("%+v", ifs)
	}
}

// BSYNC-yrd07l: while Android blocks the app's network, failed direct dials
// must not start the node; connections fail fast with errBlocked.
func TestBlockedNeverStartsNode(t *testing.T) {
	dead, _ := net.Listen("tcp", "127.0.0.1:0")
	deadAddr := dead.Addr().String()
	dead.Close()
	directTargets = []string{deadAddr}
	dir := t.TempDir()
	tb := &bridge{state: "down", mode: "auto", dir: dir, logDir: dir}
	tb.setBlocked(true, "android")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	start := time.Now()
	if _, _, err := tb.dial(ctx, ""); !errors.Is(err, errBlocked) {
		t.Fatalf("dial err %v", err)
	}
	if _, err := tb.ensureUp(ctx); !errors.Is(err, errBlocked) {
		t.Fatalf("ensureUp err %v", err)
	}
	if time.Since(start) > 2*time.Second || tb.srv != nil || tb.wakes != 0 {
		t.Fatalf("node started or slow: srv=%v wakes=%d %v", tb.srv, tb.wakes, time.Since(start))
	}
	// Unblocked at home: the direct route works again.
	abs := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	defer abs.Close()
	directTargets = []string{abs.Listener.Addr().String()}
	tb.setBlocked(false, "")
	c, via, err := tb.dial(ctx, "")
	if err != nil || via != 0 {
		t.Fatalf("unblocked dial via=%d err=%v", via, err)
	}
	c.Close()
	ev, _ := os.ReadFile(filepath.Join(dir, "tsbridge.jsonl"))
	if !strings.Contains(string(ev), `"event":"blocked"`) || !strings.Contains(string(ev), `"event":"unblocked"`) {
		t.Fatalf("events %s", ev)
	}
}

// BSYNC-yrd07l: tsbridge.jsonl is 0660 even under the app's 077 umask and
// when an older 0600 file exists.
func TestLogFileMode(t *testing.T) {
	old := syscall.Umask(0o077)
	defer syscall.Umask(old)
	dir := t.TempDir()
	p := filepath.Join(dir, "tsbridge.jsonl")
	tb := &bridge{logDir: dir}
	tb.event("x", "")
	if fi, _ := os.Stat(p); fi.Mode().Perm() != 0o660 {
		t.Fatalf("new file mode %v", fi.Mode().Perm())
	}
	os.Chmod(p, 0o600)
	tb.event("y", "")
	if fi, _ := os.Stat(p); fi.Mode().Perm() != 0o660 {
		t.Fatalf("old file mode %v", fi.Mode().Perm())
	}
}

// BSYNC-yrd07l: blocking stops a starting/running node but leaves one that
// waits for its login.
func TestBlockedStopsNode(t *testing.T) {
	dir := t.TempDir()
	tb := &bridge{state: "starting", mode: "auto", dir: dir, logDir: dir, srv: &tsnet.Server{}, upSince: time.Now()}
	tb.setBlocked(true, "android")
	if tb.srv != nil || tb.state != "down" {
		t.Fatalf("node not stopped: state %s", tb.state)
	}
	login := &tsnet.Server{}
	tl := &bridge{state: "needs_login", mode: "auto", dir: dir, logDir: dir, srv: login, upSince: time.Now()}
	tl.setBlocked(true, "no network")
	if tl.srv != login || tl.state != "needs_login" {
		t.Fatalf("login node stopped: state %s", tl.state)
	}
	ev, _ := os.ReadFile(filepath.Join(dir, "tsbridge.jsonl"))
	if !strings.Contains(string(ev), `"detail":"blocked","event":"down"`) || !strings.Contains(string(ev), `"detail":"no network","event":"blocked"`) {
		t.Fatalf("events %s", ev)
	}
}

// todo tfks: on the Wear BT companion proxy a TCP connect succeeds for any
// address. A target that accepts but never answers must lose to one that
// answers /ping, however fast its connect, and the winner is cached.
func TestDirectNeedsHTTPAnswer(t *testing.T) {
	blackhole, _ := net.Listen("tcp", "127.0.0.1:0")
	defer blackhole.Close()
	go func() {
		for {
			c, err := blackhole.Accept()
			if err != nil {
				return
			}
			defer c.Close() // hold it open, say nothing
		}
	}()
	pings := 0
	abs := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/ping" {
			pings++
		}
		io.WriteString(w, `{"success":true}`)
	}))
	defer abs.Close()
	absAddr := abs.Listener.Addr().String()
	directTargets = []string{blackhole.Addr().String(), absAddr}
	dir := t.TempDir()
	tb := &bridge{state: "down", mode: "auto", dir: dir, logDir: dir}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for i := 0; i < 5; i++ {
		c, via, err := tb.dial(ctx, "")
		if err != nil || via != 0 {
			t.Fatalf("dial %d via=%d err=%v", i, via, err)
		}
		if got := c.RemoteAddr().String(); got != absAddr {
			t.Fatalf("dial %d went to %s, want %s", i, got, absAddr)
		}
		c.Close()
	}
	if pings != 1 {
		t.Fatalf("pings %d, want 1 (cached for probeTTL)", pings)
	}
	// Only the blackhole left: no direct route, within pingWait.
	directTargets = []string{blackhole.Addr().String()}
	tb.mu.Lock()
	tb.directAt = time.Time{}
	tb.mu.Unlock()
	start := time.Now()
	if c, _ := tb.dialDirect(ctx, ""); c != nil {
		t.Fatalf("blackhole counted as direct: %v", c.RemoteAddr())
	}
	if d := time.Since(start); d > pingWait+time.Second {
		t.Fatalf("probe took %v", d)
	}
}

// BSYNC-ohsz88: at home on Wi-Fi, a /ping slower than pingWait (a dozing
// watch radio) is retried with slowPing and stays direct instead of waking
// the node; on LTE, or on a Wi-Fi where ABS was never found, the miss stays
// as fast as before (no retry).
func TestWiFiSlowPingRetriesDirect(t *testing.T) {
	var slow atomic.Bool
	abs := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/ping" && slow.Load() {
			time.Sleep(pingWait + time.Second)
		}
		io.WriteString(w, `{"success":true}`)
	}))
	defer abs.Close()
	absAddr := abs.Listener.Addr().String()
	directTargets = []string{absAddr}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	newBridge := func(ifName string) *bridge {
		dir := t.TempDir()
		tb := &bridge{state: "down", mode: "auto", dir: dir, logDir: dir, defaultIf: ifName}
		slow.Store(false)
		if c, _ := tb.dialDirect(ctx, ""); c == nil { // at home: ABS found
			t.Fatalf("%s: first probe missed", ifName)
		} else {
			c.Close()
		}
		tb.directAt = time.Time{} // probeTTL over
		slow.Store(true)
		return tb
	}

	tb := newBridge("wlan0")
	c, via, err := tb.dial(ctx, "")
	if err != nil || via != 0 {
		t.Fatalf("wifi: dial via=%d err=%v", via, err)
	}
	c.Close()
	if tb.srv != nil || tb.wakes != 0 {
		t.Fatalf("wifi: node woke: wakes=%d", tb.wakes)
	}
	ev, _ := os.ReadFile(filepath.Join(tb.logDir, "tsbridge.jsonl"))
	if !strings.Contains(string(ev), `"event":"direct_retry"`) {
		t.Fatalf("wifi: no direct_retry event: %s", ev)
	}

	for _, ifName := range []string{"rmnet0", ""} {
		tb = newBridge(ifName)
		start := time.Now()
		if c, _ := tb.dialDirect(ctx, ""); c != nil {
			c.Close()
			t.Fatalf("%q: slow ping counted as direct", ifName)
		}
		if d := time.Since(start); d > pingWait+500*time.Millisecond {
			t.Fatalf("%q: miss took %v, want <= pingWait", ifName, d)
		}
	}

	// Wi-Fi away from home (ABS never answered): no retry either.
	dir := t.TempDir()
	tb = &bridge{state: "down", mode: "auto", dir: dir, logDir: dir, defaultIf: "wlan0"}
	start := time.Now()
	if c, _ := tb.dialDirect(ctx, ""); c != nil {
		c.Close()
		t.Fatal("foreign wifi: slow ping counted as direct")
	}
	if d := time.Since(start); d > pingWait+500*time.Millisecond {
		t.Fatalf("foreign wifi: miss took %v", d)
	}
}

// todo te5y: the cast port goes to castPort on the host ABS answered on, and
// a dead cast service with ABS reachable is an error, never a node start.
func TestCastPortFollowsABS(t *testing.T) {
	abs := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"success":true}`)
	}))
	defer abs.Close()
	cast := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"cast":true}`)
	}))
	defer cast.Close()
	_, cp, _ := net.SplitHostPort(cast.Listener.Addr().String())
	directTargets = []string{abs.Listener.Addr().String()}
	dir := t.TempDir()
	tb := &bridge{state: "down", mode: "auto", dir: dir, logDir: dir}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for i := 0; i < 2; i++ { // probe, then the cached route
		c, via, err := tb.dial(ctx, cp)
		if err != nil || via != 0 || c.RemoteAddr().String() != cast.Listener.Addr().String() {
			t.Fatalf("cast dial %d via=%d err=%v", i, via, err)
		}
		c.Close()
	}
	dead, _ := net.Listen("tcp", "127.0.0.1:0")
	_, dp, _ := net.SplitHostPort(dead.Addr().String())
	dead.Close()
	start := time.Now()
	if _, via, err := tb.dial(ctx, dp); err == nil || via != 0 {
		t.Fatalf("dead cast port: via=%d err=%v", via, err)
	}
	tb.mu.Lock()
	tb.directAt = time.Time{} // and after a fresh probe
	tb.mu.Unlock()
	if _, via, err := tb.dial(ctx, dp); err == nil || via != 0 {
		t.Fatalf("dead cast port after probe: via=%d err=%v", via, err)
	}
	if tb.srv != nil || tb.wakes != 0 || time.Since(start) > 3*time.Second {
		t.Fatalf("node started or slow: srv=%v wakes=%d %v", tb.srv, tb.wakes, time.Since(start))
	}
	if got := withPort("100.64.0.10:13378", "13379"); got != "100.64.0.10:13379" {
		t.Fatalf("withPort %s", got)
	}
}
