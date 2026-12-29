// Package tsbridge is the booksync fork's way off the home LAN: a local
// forwarder on 127.0.0.1:13378 that the app uses as its server URL. Each
// connection goes straight to ABS when it is reachable without Tailscale
// (home Wi-Fi, or a system VPN that was already up), and otherwise through an
// embedded userspace Tailscale node (tsnet; Wear OS has no VPN service). The
// tailnet node starts only when a connection needs it and stops after
// IdleTimeout without tunnel traffic. See devtools/booksync/docs/network.md
// and ticket BSYNC-fm7s7v.
//
// A second local port, 127.0.0.1:13379, goes to the booksync-cast service on
// the same host, port 13379 (todo te5y, docs/cast.md). It follows ABS's route
// decision (the /ping probe is ABS's) and never wakes the tailnet node when
// ABS answers directly but the cast service doesn't.
//
// Built with gomobile bind into an AAR (tools/build-tsbridge.sh); the Kotlin
// side is android/app/src/main/kotlin/dev/koit/Tailnet.kt.
package tsbridge

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"tailscale.com/net/netmon"
	"tailscale.com/tsnet"
)

// listenAddr is the app's server URL host:port (a var for tests).
var listenAddr = "127.0.0.1:13378"

// castListenAddr is the local port for the booksync-cast service; castPort is
// its port on the desktop (vars for tests).
var (
	castListenAddr = "127.0.0.1:13379"
	castPort       = "13379"
)

const (
	// TailnetTarget is ABS on the desktop's tailnet address.
	TailnetTarget = "100.64.0.10:13378"
	// IdleTimeout: the node stops after this long without tunnel traffic.
	IdleTimeout = 2 * time.Minute
	// probeTTL: how long a direct/tailnet route decision is reused.
	probeTTL = 20 * time.Second
	// directDial: how long a direct candidate may take to connect.
	directDial = 600 * time.Millisecond
	// pingWait: how long a direct candidate may take to answer GET /ping.
	// A TCP connect alone proves nothing on the Wear BT companion proxy: it
	// completes the handshake on the watch for ANY address, and the phone then
	// drops what it can't reach (it never forwards to the home LAN IP). Only
	// an HTTP answer counts (todo tfks, docs/network.md "BT proxy").
	pingWait = 2 * time.Second
	// slowDial/slowPing: the one retry of a missed direct probe while the
	// default network is Wi-Fi and the previous probe found ABS (at home). A
	// dozing watch Wi-Fi radio can miss the 600 ms / 2 s probe; without the
	// retry that miss woke the tailnet node for ~2 min (BSYNC-ohsz88).
	slowDial = 3 * time.Second
	slowPing = 5 * time.Second
	// upWait: how long a connection waits for the node to come up.
	upWait = 25 * time.Second
)

// directTargets are tried in parallel before the tailnet: ABS on the home
// LAN, then the desktop's tailnet IP through a system VPN if one is up (we
// never start or stop a system VPN; we only use it).
var directTargets = []string{"192.168.0.10:13378", TailnetTarget}

// InterfaceSource lists the network interfaces, one per line, in the format
// of the Tailscale Android app: "name index mtu up broadcast loopback
// pointToPoint multicast | addr/prefix addr/prefix". Android 11+ blocks the
// netlink calls Go's net.Interfaces needs, so Kotlin supplies them.
type InterfaceSource interface {
	Interfaces() string
}

type bridge struct {
	dir      string
	logDir   string
	hostname string

	mu         sync.Mutex
	ln         net.Listener
	castLn     net.Listener
	srv        *tsnet.Server
	state      string // down, starting, needs_login, up, error
	loginURL   string
	tailnetIP  string
	lastErr    string
	mode       string // auto, tailnet, direct
	route      string // last decision: direct, tailnet
	routeAt    time.Time
	directAddr string // direct target that last answered /ping ("" = none)
	directAt   time.Time
	defaultIf  string // interface of the default network (SetDefaultRoute)
	upSince    time.Time
	upTotal    time.Duration
	wakes      int64
	lastActive atomic.Int64 // unix nanos of the last tunnel byte
	tunConns   atomic.Int64 // open tailnet connections
	conns      [2]atomic.Int64
	bytes      [2]atomic.Int64 // [direct, tailnet]
	reaperOn   bool
	blocked    atomic.Bool // Android blocks the app's network (BSYNC-yrd07l)
}

// errBlocked: Android blocks the app's network, so no route can work and the
// tailnet node must not be started for it.
var errBlocked = errors.New("no usable network: Android blocks the app (background, Data Saver) or there is none")

var b = &bridge{state: "down", mode: "auto"}

var logMu sync.Mutex // serializes tsbridge.jsonl appends

// logMode: tsbridge.jsonl must be readable by adb shell (BSYNC-yrd07l).
const logMode os.FileMode = 0o660

// SetInterfaceSource registers the Kotlin interface lister.
func SetInterfaceSource(src InterfaceSource) {
	netmon.RegisterInterfaceGetter(func() ([]netmon.Interface, error) {
		return parseInterfaces(src.Interfaces())
	})
}

// SetDefaultRoute tells netmon which interface carries the default route
// (Kotlin's ConnectivityManager callback), since /proc/net/route may be
// unreadable for apps.
func SetDefaultRoute(ifName string) {
	setDefaultRoute(ifName)
	// A new default network (Wi-Fi <-> BT proxy <-> LTE) can change which
	// direct target works: re-probe on the next connection.
	b.mu.Lock()
	b.routeAt, b.directAt = time.Time{}, time.Time{}
	changed := b.defaultIf != ifName
	b.defaultIf = ifName
	b.mu.Unlock()
	if changed {
		b.event("netif", ifName)
	}
}

// onWiFiLocked: the default network is Wi-Fi (wlan0 on the watch and the
// emulator; LTE is rmnet*, the BT companion proxy something else).
func (b *bridge) onWiFiLocked() bool { return strings.HasPrefix(b.defaultIf, "wlan") }

// SetNetworkBlocked is fed by Kotlin's default-network callback: blocked is
// true while Android blocks the app's network (onBlockedStatusChanged: app in
// the background without a foreground service, Data Saver; why "android") or
// there is no default network at all (why "no network"). Nothing gets out,
// tunnel or not, so a failed direct dial is not a sign of being away from
// home: connections fail fast and the node never starts. A running or
// starting node is stopped (one waiting for its login is left alone).
func SetNetworkBlocked(blocked bool, why string) { b.setBlocked(blocked, why) }

func (b *bridge) setBlocked(blocked bool, why string) {
	if b.blocked.Swap(blocked) == blocked {
		return
	}
	b.mu.Lock()
	b.routeAt, b.directAt = time.Time{}, time.Time{} // re-probe on the next connection
	srv, state := b.srv, b.state
	b.mu.Unlock()
	if !blocked {
		b.event("unblocked", "")
		return
	}
	b.event("blocked", why)
	if srv != nil && state != "needs_login" {
		b.stopNode("blocked")
	}
}

// Start begins listening on listenAddr. dir is the app's private files
// directory (node state lives in dir/tailscale); logDir gets tsbridge.jsonl
// (the app's external files dir, readable over adb). Idempotent. The tailnet
// node itself starts only when a connection needs it, or right away when no
// login has been done yet (so the login URL is ready for the one-time sign-in).
func Start(dir, logDir, hostname string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.ln != nil {
		return nil
	}
	// No uploads to log.tailscale.com: fewer wakeups and bytes.
	os.Setenv("TS_NO_LOGS_NO_SUPPORT", "true")
	// Android has no HOME or system state dir; logpolicy panics without one.
	os.Setenv("TS_LOGS_DIR", filepath.Join(dir, "tailscale"))
	if os.Getenv("HOME") == "" {
		os.Setenv("HOME", dir)
	}
	_ = os.MkdirAll(filepath.Join(dir, "tailscale"), 0o700)
	b.dir, b.logDir, b.hostname = dir, logDir, hostname
	if m, err := os.ReadFile(filepath.Join(dir, "tsbridge-mode")); err == nil {
		b.mode = normMode(string(m))
	}
	ln, err := net.Listen("tcp", listenAddr)
	if err != nil {
		b.lastErr = err.Error()
		return err
	}
	b.ln = ln
	go b.serve(ln, "")
	if cln, cerr := net.Listen("tcp", castListenAddr); cerr == nil {
		b.castLn = cln
		go b.serve(cln, castPort)
	} else {
		go b.event("cast_listen_error", cerr.Error())
	}
	if !b.loggedInLocked() {
		go b.ensureUp(context.Background())
	}
	go b.event("listen", "") // event takes b.mu, held here
	return nil
}

// SetMode picks the route: "auto" (direct when reachable, else tailnet),
// "tailnet" (always the tailnet; for tests) or "direct" (never the tailnet).
// Persisted next to the node state.
func SetMode(mode string) {
	mode = normMode(mode)
	b.mu.Lock()
	b.mode, b.routeAt = mode, time.Time{}
	dir := b.dir
	b.mu.Unlock()
	if dir != "" {
		_ = os.WriteFile(filepath.Join(dir, "tsbridge-mode"), []byte(mode), 0o600)
	}
	b.event("mode", mode)
	if mode == "direct" {
		b.stopNode("mode direct")
	}
}

// Login brings the node up (if it isn't) so a login URL appears in Status,
// and keeps checking for up to 10 min until the login is done.
func Login() {
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Minute)
		defer cancel()
		for ctx.Err() == nil {
			_, err := b.ensureUp(ctx)
			if err == nil {
				return
			}
			if errors.Is(err, errBlocked) {
				select { // wait for the app to come to the foreground
				case <-ctx.Done():
				case <-time.After(2 * time.Second):
				}
			}
		}
	}()
}

// Status reports the bridge as JSON: state (down|starting|needs_login|up|error),
// loginURL, tailnetIP, mode, route, wakes, upSeconds (total, including the
// current run), tunnelConns, bytesDirect, bytesTailnet, error.
func Status() string {
	b.mu.Lock()
	up := b.upTotal
	if !b.upSince.IsZero() {
		up += time.Since(b.upSince)
	}
	s := map[string]any{
		"state": b.state, "loginURL": b.loginURL, "tailnetIP": b.tailnetIP,
		"mode": b.mode, "route": b.route, "wakes": b.wakes,
		"upSeconds": int64(up.Seconds()), "listening": b.ln != nil,
		"error": b.lastErr, "blocked": b.blocked.Load(),
	}
	b.mu.Unlock()
	s["tunnelConns"] = b.tunConns.Load()
	s["connsDirect"], s["connsTailnet"] = b.conns[0].Load(), b.conns[1].Load()
	s["bytesDirect"], s["bytesTailnet"] = b.bytes[0].Load(), b.bytes[1].Load()
	out, _ := json.Marshal(s)
	return string(out)
}

// Stop closes the listener and the node.
func Stop() {
	b.mu.Lock()
	ln, cln := b.ln, b.castLn
	b.ln, b.castLn = nil, nil
	b.mu.Unlock()
	if ln != nil {
		ln.Close()
	}
	if cln != nil {
		cln.Close()
	}
	b.stopNode("stop")
}

func normMode(m string) string {
	switch m = strings.TrimSpace(m); m {
	case "tailnet", "direct":
		return m
	}
	return "auto"
}

// loggedInLocked: the node reached Running once (marker written then).
func (b *bridge) loggedInLocked() bool {
	_, err := os.Stat(filepath.Join(b.dir, "tsbridge-loggedin"))
	return err == nil
}

// serve accepts on ln; port "" forwards to the ABS target itself, any other
// port to that port on the host ABS was found on.
func (b *bridge) serve(ln net.Listener, port string) {
	for {
		c, err := ln.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			time.Sleep(100 * time.Millisecond)
			continue
		}
		go b.handle(c, port)
	}
}

func (b *bridge) handle(local net.Conn, port string) {
	defer local.Close()
	ctx, cancel := context.WithTimeout(context.Background(), upWait+5*time.Second)
	remote, via, err := b.dial(ctx, port)
	cancel()
	if err != nil {
		b.setErr(err)
		return
	}
	defer remote.Close()
	b.conns[via].Add(1)
	if via == 1 {
		b.tunConns.Add(1)
		defer b.tunConns.Add(-1)
		b.touch()
	}
	done := make(chan struct{}, 2)
	cp := func(dst, src net.Conn) {
		buf := make([]byte, 32<<10)
		for {
			n, rerr := src.Read(buf)
			if n > 0 {
				b.bytes[via].Add(int64(n))
				if via == 1 {
					b.touch()
				}
				if _, werr := dst.Write(buf[:n]); werr != nil {
					break
				}
			}
			if rerr != nil {
				break
			}
		}
		if tc, ok := dst.(interface{ CloseWrite() error }); ok {
			tc.CloseWrite()
		} else {
			dst.Close()
		}
		done <- struct{}{}
	}
	go cp(remote, local)
	go cp(local, remote)
	<-done
	<-done
}

// withPort swaps addr's port for port ("" keeps addr).
func withPort(addr, port string) string {
	if port == "" {
		return addr
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return addr
	}
	return net.JoinHostPort(host, port)
}

// dial returns a connection to ABS (port "") or to port on ABS's host, and
// 0 (direct) or 1 (tailnet).
func (b *bridge) dial(ctx context.Context, port string) (net.Conn, int, error) {
	b.mu.Lock()
	mode, route, fresh := b.mode, b.route, time.Since(b.routeAt) < probeTTL
	b.mu.Unlock()
	if mode != "tailnet" && (mode == "direct" || !fresh || route == "direct") {
		c, reached := b.dialDirect(ctx, port)
		if c != nil {
			b.setRoute("direct")
			return c, 0, nil
		}
		if reached {
			return nil, 0, errors.New("port " + port + " not answering on ABS's host")
		}
		if mode == "direct" {
			return nil, 0, errors.New("ABS not reachable directly")
		}
	}
	// The direct dial is still tried above while blocked, in case the flag
	// is stale; the node is not.
	if b.blocked.Load() {
		return nil, 1, errBlocked
	}
	srv, err := b.ensureUp(ctx)
	if err != nil {
		return nil, 1, err
	}
	c, err := srv.Dial(ctx, "tcp", withPort(TailnetTarget, port))
	if err != nil {
		return nil, 1, err
	}
	b.setRoute("tailnet")
	return c, 1, nil
}

// dialDirect connects to the direct target that last answered /ping (cached
// for probeTTL), probing all of them first when there is no fresh answer.
// On Wi-Fi, when the previous probe had found ABS, a miss is retried once
// with slowDial/slowPing before giving up (BSYNC-ohsz88): a dozing radio, not
// leaving home. Elsewhere (LTE, BT proxy, a Wi-Fi away from home) a miss
// costs only the fast probe, as before. With a port (the cast service), the
// connection goes to that port on the target ABS answered on; reached is true
// when ABS's host answers directly but that port doesn't (the caller must not
// fall back to the tailnet then: the service is down, not the route).
func (b *bridge) dialDirect(ctx context.Context, port string) (c net.Conn, reached bool) {
	b.mu.Lock()
	addr, fresh := b.directAddr, time.Since(b.directAt) < probeTTL
	retry := b.onWiFiLocked() && addr != ""
	b.mu.Unlock()
	if fresh {
		if addr == "" {
			return nil, false
		}
		if c := dialTCP(ctx, withPort(addr, port), directDial); c != nil {
			return c, true
		}
		if port != "" {
			return nil, true
		}
		// The cached target stopped answering: probe again (with the retry).
	}
	wait := directDial
	addr = probeDirect(ctx, directDial, pingWait)
	if addr == "" && retry && ctx.Err() == nil {
		b.event("direct_retry", "")
		addr, wait = probeDirect(ctx, slowDial, slowPing), slowDial
	}
	b.mu.Lock()
	changed := addr != b.directAddr
	b.directAddr, b.directAt = addr, time.Now()
	b.mu.Unlock()
	if changed {
		b.event("direct", addr)
	}
	if addr == "" {
		return nil, false
	}
	c = dialTCP(ctx, withPort(addr, port), wait)
	if c == nil {
		if port != "" {
			return nil, true
		}
		b.mu.Lock()
		b.directAt = time.Time{}
		b.mu.Unlock()
	}
	return c, c != nil
}

func dialTCP(ctx context.Context, addr string, timeout time.Duration) net.Conn {
	dctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	var d net.Dialer
	c, err := d.DialContext(dctx, "tcp", addr)
	if err != nil {
		return nil
	}
	return c
}

// probeDirect asks every direct target for GET /ping at once and returns the
// first that answers with an HTTP 2xx, or "" if none does within wait (each
// connect within dial).
func probeDirect(ctx context.Context, dial, wait time.Duration) string {
	ctx, cancel := context.WithTimeout(ctx, wait)
	defer cancel()
	ch := make(chan string, len(directTargets))
	for _, t := range directTargets {
		go func(t string) {
			if pingABS(ctx, t, dial) {
				ch <- t
			} else {
				ch <- ""
			}
		}(t)
	}
	for range directTargets {
		if t := <-ch; t != "" {
			return t
		}
	}
	return ""
}

// pingABS: does addr answer an HTTP request with a 2xx status before ctx ends?
func pingABS(ctx context.Context, addr string, dial time.Duration) bool {
	c := dialTCP(ctx, addr, dial)
	if c == nil {
		return false
	}
	defer c.Close()
	stop := context.AfterFunc(ctx, func() { c.SetDeadline(time.Now()) })
	defer stop()
	if _, err := io.WriteString(c, "GET /ping HTTP/1.0\r\nHost: "+addr+"\r\n\r\n"); err != nil {
		return false
	}
	buf := make([]byte, 12) // "HTTP/1.1 200"
	n, _ := io.ReadAtLeast(c, buf, len(buf))
	return n == len(buf) && strings.HasPrefix(string(buf), "HTTP/1.") && buf[9] == '2'
}

func (b *bridge) setRoute(r string) {
	b.mu.Lock()
	changed := b.route != r
	b.route, b.routeAt = r, time.Now()
	b.mu.Unlock()
	if changed {
		b.event("route", r)
	}
}

func (b *bridge) setErr(err error) {
	b.mu.Lock()
	b.lastErr = err.Error()
	b.mu.Unlock()
	log.Printf("tsbridge: %v", err)
}

func (b *bridge) touch() { b.lastActive.Store(time.Now().UnixNano()) }

// ensureUp starts the node if needed and waits until it is Running.
func (b *bridge) ensureUp(ctx context.Context) (*tsnet.Server, error) {
	b.mu.Lock()
	srv := b.srv
	if srv == nil {
		if b.blocked.Load() {
			b.mu.Unlock()
			return nil, errBlocked
		}
		srv = &tsnet.Server{
			Dir:      filepath.Join(b.dir, "tailscale"),
			Hostname: b.hostname,
			Logf:     func(string, ...any) {},
			UserLogf: func(f string, a ...any) { log.Printf("tsbridge: "+f, a...) },
		}
		if err := os.MkdirAll(srv.Dir, 0o700); err != nil {
			b.mu.Unlock()
			return nil, err
		}
		b.srv, b.state, b.loginURL = srv, "starting", ""
		b.wakes++
		b.upSince = time.Now()
		b.touch()
		if !b.reaperOn {
			b.reaperOn = true
			go b.reaper()
		}
		b.mu.Unlock()
		b.event("up", "")
		if err := srv.Start(); err != nil {
			b.setErr(err)
			b.stopNode("start failed")
			return nil, err
		}
	} else {
		b.mu.Unlock()
	}
	lc, err := srv.LocalClient()
	if err != nil {
		return nil, err
	}
	deadline := time.Now().Add(upWait)
	if d, ok := ctx.Deadline(); ok && d.Before(deadline) {
		deadline = d
	}
	for {
		sctx, cancel := context.WithTimeout(ctx, 3*time.Second)
		st, err := lc.StatusWithoutPeers(sctx)
		cancel()
		if err == nil {
			b.mu.Lock()
			if b.srv != srv {
				b.mu.Unlock()
				return nil, errors.New("node stopped")
			}
			switch st.BackendState {
			case "Running":
				if b.state != "up" {
					if len(st.TailscaleIPs) > 0 {
						b.tailnetIP = st.TailscaleIPs[0].String()
					}
					b.state, b.loginURL = "up", ""
					ip := b.tailnetIP
					_ = os.WriteFile(filepath.Join(b.dir, "tsbridge-loggedin"), []byte(ip), 0o600)
					b.mu.Unlock()
					b.event("running", ip)
				} else {
					b.mu.Unlock()
				}
				return srv, nil
			case "NeedsLogin":
				if st.AuthURL != "" && st.AuthURL != b.loginURL {
					b.loginURL = st.AuthURL
					log.Printf("tsbridge: login URL %s", st.AuthURL)
				}
				b.state = "needs_login"
				b.mu.Unlock()
				if st.AuthURL == "" {
					// Ask the backend for a URL once.
					sctx, cancel := context.WithTimeout(ctx, 5*time.Second)
					_ = lc.StartLoginInteractive(sctx)
					cancel()
				}
			default:
				b.mu.Unlock()
			}
		}
		if time.Now().After(deadline) {
			return nil, fmt.Errorf("tailnet not up (state %s)", b.stateNow())
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(500 * time.Millisecond):
		}
	}
}

func (b *bridge) stateNow() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.state
}

// reaper stops the node after IdleTimeout without tunnel traffic. It leaves
// a node that is waiting for its login alone.
func (b *bridge) reaper() {
	for {
		time.Sleep(15 * time.Second)
		b.mu.Lock()
		srv, state := b.srv, b.state
		b.mu.Unlock()
		if srv == nil {
			b.mu.Lock()
			if b.srv == nil {
				b.reaperOn = false
				b.mu.Unlock()
				return // no timer while the node is down
			}
			b.mu.Unlock()
			continue
		}
		if state == "needs_login" || state == "starting" {
			// Waiting for a login (it may finish in the browser with nobody
			// polling): refresh the state.
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			_, _ = b.ensureUp(ctx)
			cancel()
			b.touch()
			continue
		}
		idle := time.Since(time.Unix(0, b.lastActive.Load()))
		if idle >= IdleTimeout && b.tunConns.Load() == 0 {
			b.stopNode("idle")
		} else if idle >= IdleTimeout+time.Minute {
			// A kept-alive connection with no traffic: closing the node
			// closes it; the app's HTTP client reconnects when it needs to.
			b.stopNode("idle (open conns)")
		}
	}
}

func (b *bridge) stopNode(why string) {
	b.mu.Lock()
	srv := b.srv
	b.srv = nil
	if srv != nil {
		b.upTotal += time.Since(b.upSince)
		b.upSince = time.Time{}
		b.state = "down"
		if b.route == "tailnet" {
			b.routeAt = time.Time{}
		}
	}
	b.mu.Unlock()
	if srv != nil {
		srv.Close()
		b.event("down", why)
	}
}

// event logs a line to logcat (GoLog) and appends it to logDir/tsbridge.jsonl
// (the collector's source for up/down time and wakes).
func (b *bridge) event(kind, detail string) {
	log.Printf("tsbridge: %s %s", kind, detail)
	b.mu.Lock() // never call event with b.mu held
	dir := b.logDir
	b.mu.Unlock()
	logMu.Lock()
	defer logMu.Unlock()
	if dir == "" {
		return
	}
	line, _ := json.Marshal(map[string]any{
		"t": time.Now().UTC().Format(time.RFC3339), "event": kind, "detail": detail,
	})
	p := filepath.Join(dir, "tsbridge.jsonl")
	if fi, err := os.Stat(p); err == nil && fi.Size() > 512<<10 {
		_ = os.Rename(p, p+".1")
	}
	// 0660 so adb shell (group ext_data_rw, which owns the external files
	// dir) can read it; chmod because the app's umask strips group bits and
	// an older 0600 file keeps its mode.
	f, err := os.OpenFile(p, os.O_APPEND|os.O_CREATE|os.O_WRONLY, logMode)
	if err != nil {
		return
	}
	if fi, err := f.Stat(); err == nil && fi.Mode().Perm() != logMode {
		_ = f.Chmod(logMode)
	}
	f.Write(append(line, '\n'))
	f.Close()
}

func parseInterfaces(s string) ([]netmon.Interface, error) {
	var out []netmon.Interface
	for _, line := range strings.Split(s, "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		head, addrs, _ := strings.Cut(line, "|")
		var name string
		var index, mtu int
		var up, broadcast, loopback, p2p, multicast bool
		if _, err := fmt.Sscanf(strings.TrimSpace(head), "%s %d %d %t %t %t %t %t",
			&name, &index, &mtu, &up, &broadcast, &loopback, &p2p, &multicast); err != nil {
			continue
		}
		ni := &net.Interface{Name: name, Index: index, MTU: mtu}
		for flag, on := range map[net.Flags]bool{
			net.FlagUp: up, net.FlagBroadcast: broadcast, net.FlagLoopback: loopback,
			net.FlagPointToPoint: p2p, net.FlagMulticast: multicast,
		} {
			if on {
				ni.Flags |= flag
			}
		}
		iface := netmon.Interface{Interface: ni, AltAddrs: []net.Addr{}}
		for _, a := range strings.Fields(addrs) {
			if i := strings.Index(a, "%"); i >= 0 { // fe80::1%wlan0/64
				if j := strings.Index(a, "/"); j > i {
					a = a[:i] + a[j:]
				}
			}
			p, err := netip.ParsePrefix(a)
			if err != nil {
				continue
			}
			iface.AltAddrs = append(iface.AltAddrs, &net.IPNet{
				IP: p.Addr().AsSlice(), Mask: net.CIDRMask(p.Bits(), p.Addr().BitLen()),
			})
		}
		out = append(out, iface)
	}
	return out, nil
}
