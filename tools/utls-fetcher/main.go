// libfetcher.so — uTLS fetcher for HarmonyOS (openharmony/arm64).
//
// Narrow C ABI for the NAPI bridge:
//
//	Fetch(url, referer, cookie, ua) -> char* result text (free with FetchFree)
//	FetchToFile(url, referer, cookie, ua, destPath) -> char* result text
//	FetchToFileKeyed(url, referer, cookie, ua, destPath, cancelKey)
//	               (r1069: FetchToFile + per-task cancellation registry
//	               + 30 s read-idle watchdog; see below)
//	CancelFetch(cancelKey) -> int  (r1069: cancel in-flight keyed
//	               requests, returns how many were signalled)
//	FetchFree(p)
//	ResetPool()  (r602: drop every shared client/pool; app calls on
//	              network switch so no request reuses a dead-network conn)
//
// r532: FetchToFile is the production sibling of Fetch — same Chrome_152
// profile, same header shape, same redirect cap, but the body is streamed
// to destPath (never held whole in memory), the timeout is 120 s (a full
// media segment, not a probe), and the result text reports STATUS / BYTES
// (bytes actually written to disk) instead of BODY_BYTES / BODY_HEAD. The
// destination file is only created once a 2xx response is in hand; on any
// failure it is removed again, so a failed segment never leaves a partial
// file behind for the caller to mistake for a good one.
//
// The request is a single GET issued through bogdanfinn/tls-client using
// the Chrome_152 fingerprint profile (uTLS ClientHello + fhttp HTTP/2
// behaviour). The only headers sent are the ones passed in (User-Agent,
// Referer, Cookie — each only when non-empty), mirroring the wire shape of
// the player request this fetcher impersonates. Redirects are followed at
// most 3 times. The result is plain text:
//
//	PROFILE: Chrome_152 (tls-client v1.16.0)
//	CERT_RELAXED: <0/1>         (r535: 1 when the first attempt died on an
//	                             x509 verification error and the request was
//	                             retried once with InsecureSkipVerify)
//	STATUS: <http status code, 0 on transport error>
//	FINAL_URL: <url after redirects>
//	BODY_BYTES: <bytes read, capped>
//	BODY_HEAD: <first ~200 bytes of body as text>
//	ERROR: <message>            (only when something failed)
//
// r535: cert retry. Some CDN edge pools are inconsistent: this client's own
// DNS can land on an edge that presents a certificate for a different
// tenant's domains (2026-12-09 device log: c.surrit.com answered with a
// cert for *.ks-cdn.com / *.cntv.kcdnvip.com, x509 hostname failure on
// every segment, while the browser/proxy path landed on healthy edges).
// A verification failure is therefore not proof the origin is wrong — it
// is proof this edge is. On an x509 verification error only, retry the
// request once with certificate verification skipped and flag the result
// with CERT_RELAXED: 1 so the caller can log the relaxation loudly. Any
// other error keeps the original behaviour exactly.
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	http "github.com/bogdanfinn/fhttp"
	tlsclient "github.com/bogdanfinn/tls-client"
	"github.com/bogdanfinn/tls-client/profiles"
)

const (
	profileName     = "Chrome_152"
	maxBodyRead     = 4 << 20 // 4 MiB cap on the diagnostic body read
	headBytes       = 200
	timeoutSecs     = 30
	maxRedirects    = 3
	fileTimeoutSecs = 120 // r532: per-segment budget for FetchToFile
	// r1069: read-idle watchdog for FetchToFile — if no byte arrives
	// (headers or body) for this long, the connection is presumed
	// silently hung by the CDN (device 2026-12-31: missav segment
	// speed fell to 0 with no error, batch never settled, pause/
	// resume could not revive it because nothing cancelled the dead
	// connections; only killing the app recovered). The request
	// context is cancelled, which truly closes the connection, and
	// the result text gains IDLE_TIMEOUT: 1 so the caller retries
	// the segment on a fresh connection instead of waiting out the
	// 120 s total budget.
	idleTimeoutSecs = 30
)

func goStr(p *C.char) string {
	if p == nil {
		return ""
	}
	return C.GoString(p)
}

// headText renders the first n bytes of b as printable text, escaping
// non-printable bytes as \xNN so binary segment data stays readable.
func headText(b []byte) string {
	if len(b) > headBytes {
		b = b[:headBytes]
	}
	var sb strings.Builder
	for _, c := range b {
		if c >= 0x20 && c < 0x7f {
			sb.WriteByte(c)
		} else if c == '\n' {
			sb.WriteString(`\n`)
		} else if c == '\r' {
			sb.WriteString(`\r`)
		} else if c == '\t' {
			sb.WriteString(`\t`)
		} else {
			fmt.Fprintf(&sb, `\x%02x`, c)
		}
	}
	return sb.String()
}

// newClient builds a tls-client: Chrome_152 fingerprint profile and the
// redirect cap (at most maxRedirects follows — CheckRedirect runs before
// each follow with via = requests made so far, so len(via) > 3 is the
// would-be 4th follow). insecure=true skips certificate verification
// (r535 cert retry only — see isCertVerifyError).
//
// r588: explicit transport pool options. HTTP/2 is already the default
// for the Chrome_152 profile (tls-client has no stdlib
// ForceAttemptHTTP2 knob), so the win here is keep-alive reuse:
// IdleConnTimeout 30 s / MaxIdleConns 64, so segment fetches to the
// same CDN host reuse pooled connections instead of paying a fresh TLS
// handshake per segment. No cookie jar is configured (tls-client only
// installs one via WithCookieJar), so sharing a client across requests
// cannot leak cookies between callers — each request carries exactly
// its own headers.
//
// r1068: forceHttp1=true (segment layer only, see doWithCertRetry)
// forces HTTP/1.1 so each concurrent segment rides its own TCP
// connection. Device evidence 2026-12-31 (missav/surrit): adaptive
// concurrency 4→12 left aggregate speed flat ~1 MB/s while per-segment
// time ballooned 4.3 s→17.2 s — the signature of HTTP/2 multiplexing
// onto one connection that the CDN throttles per connection. The
// Chrome_152 TLS fingerprint is unchanged; only the ALPN-negotiated
// protocol drops to http/1.1. If the CDN also checks protocol version
// this will 403 on device — rollback is dropping the WithForceHttp1
// append below and rebuilding (back to HTTP/2). MaxIdleConnsPerHost
// rises to 32 on this tier so the pool can hold one idle connection
// per adaptive-concurrency lane (cap 32); the page/playlist tier
// keeps 16.
func newClient(timeout int, insecure bool, forceHttp1 bool) (tlsclient.HttpClient, error) {
	idleTimeout := 30 * time.Second
	maxIdlePerHost := 16
	if forceHttp1 {
		maxIdlePerHost = 32
	}
	opts := []tlsclient.HttpClientOption{
		tlsclient.WithTimeoutSeconds(timeout),
		tlsclient.WithClientProfile(profiles.Chrome_152),
		tlsclient.WithTransportOptions(&tlsclient.TransportOptions{
			MaxIdleConns:        64,
			MaxIdleConnsPerHost: maxIdlePerHost,
			IdleConnTimeout:     &idleTimeout,
		}),
		tlsclient.WithCustomRedirectFunc(func(req *http.Request, via []*http.Request) error {
			if len(via) > maxRedirects {
				return fmt.Errorf("redirect limit exceeded (max %d)", maxRedirects)
			}
			return nil
		}),
	}
	if insecure {
		opts = append(opts, tlsclient.WithInsecureSkipVerify())
	}
	if forceHttp1 {
		opts = append(opts, tlsclient.WithForceHttp1())
	}
	return tlsclient.NewHttpClient(tlsclient.NewNoopLogger(), opts...)
}

// r588: shared client singletons, one per (timeout, insecure) tier —
// Fetch (30 s), FetchToFile (120 s), and each tier's cert-relaxed twin.
// Previously doOnce built a fresh client per segment and threw its
// connection pool away with it, so every segment paid full TCP+TLS+
// HTTP/2 setup. tls-client's Do wraps an fhttp Client, which like the
// stdlib http.Client is safe for concurrent use by multiple goroutines;
// the pool inside is the shared state and it is built for exactly that.
// A construction error is not cached: the next caller retries the build.
type clientTier struct {
	timeout  int
	insecure bool
}

var (
	sharedClientsMu sync.Mutex
	sharedClients   = make(map[clientTier]tlsclient.HttpClient)
	// r602: pool generation — bumped whenever the shared pool is dropped
	// (network switch via ResetPool, or an EOF/conn-reuse failure proved
	// the pooled connections stale). In-flight requests keep the client
	// they started with; only new attempts build fresh pools.
	poolGeneration uint64
)

// resetSharedPool drops every shared client (and with it every pooled
// idle connection). Safe concurrently with in-flight requests: they hold
// their own client reference and finish (or EOF-retry fresh) on it.
// r1069: in-flight keyed FetchToFile registry. ArkTS passes the task
// id as cancelKey; pause/cancel/delete call CancelFetch(taskId) which
// cancels every in-flight request of that task (and only that task —
// a second task's requests carry a different key). Each call registers
// its parent-context cancel func; cert/EOF retries run as children of
// the same parent so one cancel kills whichever attempt is live.
var (
	inflightMu  sync.Mutex
	inflight    = make(map[string]map[uint64]context.CancelFunc)
	inflightSeq uint64
)

func registerInflight(key string, cancel context.CancelFunc) uint64 {
	if key == "" {
		return 0
	}
	inflightMu.Lock()
	defer inflightMu.Unlock()
	inflightSeq++
	id := inflightSeq
	m := inflight[key]
	if m == nil {
		m = make(map[uint64]context.CancelFunc)
		inflight[key] = m
	}
	m[id] = cancel
	return id
}

func unregisterInflight(key string, id uint64) {
	if key == "" || id == 0 {
		return
	}
	inflightMu.Lock()
	defer inflightMu.Unlock()
	if m := inflight[key]; m != nil {
		delete(m, id)
		if len(m) == 0 {
			delete(inflight, key)
		}
	}
}

//export CancelFetch
func CancelFetch(keyC *C.char) C.int {
	key := goStr(keyC)
	if key == "" {
		return 0
	}
	inflightMu.Lock()
	m := inflight[key]
	cancels := make([]context.CancelFunc, 0, len(m))
	for _, c := range m {
		cancels = append(cancels, c)
	}
	inflightMu.Unlock()
	for _, c := range cancels {
		c()
	}
	return C.int(len(cancels))
}

// idleWatchdog cancels ctx when no activity (headers received or body
// chunk read) has been noted for idleTimeoutSecs. touch() is called by
// the copy loop per chunk; the goroutine exits when done closes.
type idleWatchdog struct {
	lastActive atomic.Int64 // unix nano
	fired      atomic.Bool
}

func startIdleWatchdog(ctx context.Context, cancel context.CancelFunc) (*idleWatchdog, chan struct{}) {
	w := &idleWatchdog{}
	w.lastActive.Store(time.Now().UnixNano())
	done := make(chan struct{})
	go func() {
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ctx.Done():
				return
			case now := <-ticker.C:
				if now.UnixNano()-w.lastActive.Load() > int64(idleTimeoutSecs)*int64(time.Second) {
					w.fired.Store(true)
					cancel()
					return
				}
			}
		}
	}()
	return w, done
}

func (w *idleWatchdog) touch() {
	if w != nil {
		w.lastActive.Store(time.Now().UnixNano())
	}
}

func resetSharedPool() {
	sharedClientsMu.Lock()
	sharedClients = make(map[clientTier]tlsclient.HttpClient)
	poolGeneration++
	sharedClientsMu.Unlock()
}

//export ResetPool
func ResetPool() {
	resetSharedPool()
}

func sharedClient(timeout int, insecure bool, forceHttp1 bool) (tlsclient.HttpClient, error) {
	key := clientTier{timeout: timeout, insecure: insecure}
	sharedClientsMu.Lock()
	defer sharedClientsMu.Unlock()
	if c, ok := sharedClients[key]; ok {
		return c, nil
	}
	c, err := newClient(timeout, insecure, forceHttp1)
	if err != nil {
		return nil, err
	}
	sharedClients[key] = c
	return c, nil
}

// isCertVerifyError reports whether err is an x509 certificate
// verification failure (hostname mismatch, unknown authority, invalid
// cert) anywhere in its wrap chain — including the url.Error and
// tls.CertificateVerificationError wrappers the stdlib adds, and the
// string form utls surfaces when it builds the error itself.
func isCertVerifyError(err error) bool {
	if err == nil {
		return false
	}
	var hostErr *x509.HostnameError
	var invErr *x509.CertificateInvalidError
	var authErr *x509.UnknownAuthorityError
	if errors.As(err, &hostErr) || errors.As(err, &invErr) || errors.As(err, &authErr) {
		return true
	}
	return strings.Contains(err.Error(), "failed to verify certificate")
}

// isConnReuseError reports whether err smells like a stale pooled
// connection being reused after the peer (or a network switch) killed
// it: unexpected EOF / EOF mid-body, reset/broken pipe, server-closed
// idle conn, HTTP/2 GOAWAY/stream-closed. 2026-12-14 device log: a
// network switch at 10:10:19 made six in-flight segments die with
// "unexpected EOF" on pooled conns and fall back to passive sniffing.
// Timeouts and cert errors are NOT in this class (no fast retry).
func isConnReuseError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
		return true
	}
	m := strings.ToLower(err.Error())
	for _, frag := range []string{
		"unexpected eof", "connection reset", "broken pipe",
		"server closed idle connection", "connection closed",
		"http2: client connection lost", "goaway", "stream closed",
		"use of closed network connection",
	} {
		if strings.Contains(m, frag) {
			return true
		}
	}
	return m == "eof" || strings.HasSuffix(m, ": eof")
}

// doOnce performs one full attempt (shared client + request + Do) and
// returns the response with the body still open. Error strings keep the
// pre-r535 shapes ("client init: …", "new request: …", bare Do error).
// r602: fresh=true builds a throwaway client with an empty pool (EOF
// retry — never reuse the pool that just proved stale).
func doOnce(ctx context.Context, url, referer, cookie, ua string, timeout int, insecure bool, fresh bool, forceHttp1 bool) (*http.Response, error) {
	var client tlsclient.HttpClient
	var err error
	if fresh {
		client, err = newClient(timeout, insecure, forceHttp1)
	} else {
		client, err = sharedClient(timeout, insecure, forceHttp1)
	}
	if err != nil {
		return nil, fmt.Errorf("client init: %v", err)
	}
	req, err := newRequest(ctx, url, referer, cookie, ua)
	if err != nil {
		return nil, fmt.Errorf("new request: %v", err)
	}
	return client.Do(req)
}

// doWithCertRetry runs the verifying attempt; only an x509 verification
// failure earns one relaxed (InsecureSkipVerify) retry, whose outcome
// then replaces the first attempt's. Returns the response (body open),
// the final error, and whether the relaxed retry was used.
func doWithCertRetry(ctx context.Context, url, referer, cookie, ua string, timeout int, fresh bool) (*http.Response, error, bool) {
	// r1068: only the segment layer (FetchToFile, fileTimeoutSecs)
	// forces HTTP/1.1 multi-connection; page/playlist Fetch keeps
	// HTTP/2 so parsing/probing behavior is unchanged.
	forceHttp1 := timeout == fileTimeoutSecs
	resp, err := doOnce(ctx, url, referer, cookie, ua, timeout, false, fresh, forceHttp1)
	if err == nil || !isCertVerifyError(err) {
		return resp, err, false
	}
	resp2, err2 := doOnce(ctx, url, referer, cookie, ua, timeout, true, fresh, forceHttp1)
	if err2 != nil {
		return nil, err2, true
	}
	return resp2, nil, true
}

// newRequest builds the GET with exactly the caller's headers — each of
// User-Agent / Referer / Cookie only when non-empty. r530: no Range header
// — the player's own segment requests carry only UA + Referer, and both
// fetch flavours must match that wire shape exactly.
func newRequest(ctx context.Context, url, referer, cookie, ua string) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	if ua != "" {
		req.Header.Set("User-Agent", ua)
	}
	if referer != "" {
		req.Header.Set("Referer", referer)
	}
	if cookie != "" {
		req.Header.Set("Cookie", cookie)
	}
	return req, nil
}

// doFetch is doFetchOnce plus the r602 EOF fast retry: a conn-reuse
// failure drops the shared pool and retries this request once on a
// fresh client; the result text gains RETRIED_EOF: 1 when that fired.
func doFetch(url, referer, cookie, ua string) string {
	text, connErr := doFetchOnce(url, referer, cookie, ua, false)
	if !connErr {
		return text
	}
	resetSharedPool()
	text2, _ := doFetchOnce(url, referer, cookie, ua, true)
	return strings.Replace(text2, "CERT_RELAXED:", "RETRIED_EOF: 1\nCERT_RELAXED:", 1)
}

func doFetchOnce(url, referer, cookie, ua string, fresh bool) (string, bool) {
	var out strings.Builder
	fmt.Fprintf(&out, "PROFILE: %s (tls-client v1.16.0)\n", profileName)

	if url == "" {
		out.WriteString("CERT_RELAXED: 0\nSTATUS: 0\nERROR: empty url\n")
		return out.String(), false
	}

	resp, err, relaxed := doWithCertRetry(context.Background(), url, referer, cookie, ua, timeoutSecs, fresh)
	if relaxed {
		out.WriteString("CERT_RELAXED: 1\n")
	} else {
		out.WriteString("CERT_RELAXED: 0\n")
	}
	if err != nil {
		fmt.Fprintf(&out, "STATUS: 0\nERROR: %v\n", err)
		return out.String(), isConnReuseError(err)
	}
	defer resp.Body.Close()

	body, readErr := io.ReadAll(io.LimitReader(resp.Body, maxBodyRead))
	fmt.Fprintf(&out, "STATUS: %d\n", resp.StatusCode)
	if resp.Request != nil && resp.Request.URL != nil {
		fmt.Fprintf(&out, "FINAL_URL: %s\n", resp.Request.URL.String())
	}
	fmt.Fprintf(&out, "BODY_BYTES: %d\n", len(body))
	fmt.Fprintf(&out, "BODY_HEAD: %s\n", headText(body))
	if readErr != nil {
		fmt.Fprintf(&out, "ERROR: body read: %v\n", readErr)
		return out.String(), isConnReuseError(readErr)
	}
	return out.String(), false
}

//export Fetch
func Fetch(urlC, refererC, cookieC, uaC *C.char) *C.char {
	res := doFetch(goStr(urlC), goStr(refererC), goStr(cookieC), goStr(uaC))
	return C.CString(res)
}

// doFetchToFile is Fetch's production sibling (r532): same profile, same
// headers, same redirect cap, but a 120 s budget and the body streamed
// straight to destPath via io.Copy — a segment is never held in memory.
// The result text is:
//
//	PROFILE: Chrome_152 (tls-client v1.16.0)
//	CERT_RELAXED: <0/1>         (r535: same cert-retry semantics as Fetch)
//	STATUS: <http status code, 0 on transport error>
//	FINAL_URL: <url after redirects>
//	BYTES: <bytes written to destPath>
//	ERROR: <message>            (only when something failed)
//
// The file is created only after a 2xx response arrives; any failure
// (transport, non-2xx, write error) removes it again, so the caller can
// treat "STATUS 2xx and no ERROR" as "destPath holds the whole segment".
// doFetchToFile is doFetchToFileOnce plus the r602 EOF fast retry
// (same shape as doFetch): conn-reuse failure -> drop shared pool ->
// retry this segment once on a fresh client, RETRIED_EOF: 1 in text.
func doFetchToFile(url, referer, cookie, ua, destPath string) string {
	return doFetchToFileKeyed(url, referer, cookie, ua, destPath, "")
}

// r1069: keyed variant — cancelKey (the ArkTS task id) registers this
// call's parent context so CancelFetch(key) truly aborts the in-flight
// request on pause/cancel/delete; the idle watchdog runs for every
// FetchToFile call, keyed or not. EOF retry shares the parent context:
// if the user paused during attempt 1, attempt 2 dies instantly on the
// cancelled context instead of reviving a download nobody wants.
func doFetchToFileKeyed(url, referer, cookie, ua, destPath, cancelKey string) string {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	regID := registerInflight(cancelKey, cancel)
	defer unregisterInflight(cancelKey, regID)
	text, connErr := doFetchToFileOnce(ctx, url, referer, cookie, ua, destPath, false)
	if !connErr || ctx.Err() != nil {
		return text
	}
	resetSharedPool()
	text2, _ := doFetchToFileOnce(ctx, url, referer, cookie, ua, destPath, true)
	return strings.Replace(text2, "CERT_RELAXED:", "RETRIED_EOF: 1\nCERT_RELAXED:", 1)
}

func doFetchToFileOnce(ctx context.Context, url, referer, cookie, ua, destPath string, fresh bool) (string, bool) {
	var out strings.Builder
	fmt.Fprintf(&out, "PROFILE: %s (tls-client v1.16.0)\n", profileName)

	if url == "" {
		out.WriteString("CERT_RELAXED: 0\nSTATUS: 0\nBYTES: 0\nERROR: empty url\n")
		return out.String(), false
	}
	if destPath == "" {
		out.WriteString("CERT_RELAXED: 0\nSTATUS: 0\nBYTES: 0\nERROR: empty destPath\n")
		return out.String(), false
	}

	// r1069: idle watchdog over the whole attempt — time-to-headers
	// and every body chunk count as activity; 30 s of silence cancels
	// the attempt context, closing the hung connection for real.
	attemptCtx, attemptCancel := context.WithCancel(ctx)
	defer attemptCancel()
	watchdog, watchdogDone := startIdleWatchdog(attemptCtx, attemptCancel)
	defer close(watchdogDone)
	resp, err, relaxed := doWithCertRetry(attemptCtx, url, referer, cookie, ua, fileTimeoutSecs, fresh)
	if relaxed {
		out.WriteString("CERT_RELAXED: 1\n")
	} else {
		out.WriteString("CERT_RELAXED: 0\n")
	}
	if watchdog.fired.Load() {
		out.WriteString("IDLE_TIMEOUT: 1\n")
	}
	if err != nil {
		if watchdog.fired.Load() {
			fmt.Fprintf(&out, "STATUS: 0\nBYTES: 0\nERROR: idle timeout: no data for %ds, connection closed by watchdog\n", idleTimeoutSecs)
			// Not a conn-reuse EOF: the caller retries the segment
			// itself (and drops the pool) on IDLE_TIMEOUT.
			return out.String(), false
		}
		fmt.Fprintf(&out, "STATUS: 0\nBYTES: 0\nERROR: %v\n", err)
		return out.String(), isConnReuseError(err)
	}
	watchdog.touch() // headers arrived = activity
	defer resp.Body.Close()

	fmt.Fprintf(&out, "STATUS: %d\n", resp.StatusCode)
	if resp.Request != nil && resp.Request.URL != nil {
		fmt.Fprintf(&out, "FINAL_URL: %s\n", resp.Request.URL.String())
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		fmt.Fprintf(&out, "BYTES: 0\nERROR: http status %d\n", resp.StatusCode)
		return out.String(), false
	}

	f, err := os.Create(destPath)
	if err != nil {
		fmt.Fprintf(&out, "BYTES: 0\nERROR: create dest: %v\n", err)
		return out.String(), false
	}
	// r1069: chunked copy so each read feeds the idle watchdog
	// (io.Copy gave no per-chunk hook). A watchdog cancel makes the
	// blocked Read fail and closes the connection — the partial file
	// is removed below exactly like any other copy failure.
	n, copyErr := copyWithWatchdog(f, resp.Body, watchdog)
	closeErr := f.Close()
	if copyErr != nil {
		os.Remove(destPath)
		if watchdog.fired.Load() {
			// IDLE_TIMEOUT line not yet emitted (headers arrived fine,
			// watchdog fired mid-body) — emit it here.
			out.WriteString("IDLE_TIMEOUT: 1\n")
			fmt.Fprintf(&out, "BYTES: %d\nERROR: idle timeout: no data for %ds mid-body, connection closed by watchdog\n", n, idleTimeoutSecs)
			return out.String(), false
		}
		fmt.Fprintf(&out, "BYTES: %d\nERROR: body write: %v\n", n, copyErr)
		return out.String(), isConnReuseError(copyErr)
	}
	if closeErr != nil {
		os.Remove(destPath)
		fmt.Fprintf(&out, "BYTES: %d\nERROR: close dest: %v\n", n, closeErr)
		return out.String(), false
	}
	fmt.Fprintf(&out, "BYTES: %d\n", n)
	return out.String(), false
}

// copyWithWatchdog is io.Copy with a per-chunk activity hook.
func copyWithWatchdog(dst io.Writer, src io.Reader, watchdog *idleWatchdog) (int64, error) {
	buf := make([]byte, 64<<10)
	var written int64
	for {
		nr, readErr := src.Read(buf)
		if nr > 0 {
			watchdog.touch()
			nw, writeErr := dst.Write(buf[:nr])
			written += int64(nw)
			if writeErr != nil {
				return written, writeErr
			}
			if nw != nr {
				return written, io.ErrShortWrite
			}
		}
		if readErr != nil {
			if readErr == io.EOF {
				return written, nil
			}
			return written, readErr
		}
	}
}

//export FetchToFile
func FetchToFile(urlC, refererC, cookieC, uaC, destPathC *C.char) *C.char {
	res := doFetchToFile(goStr(urlC), goStr(refererC), goStr(cookieC), goStr(uaC), goStr(destPathC))
	return C.CString(res)
}

//export FetchToFileKeyed
func FetchToFileKeyed(urlC, refererC, cookieC, uaC, destPathC, cancelKeyC *C.char) *C.char {
	res := doFetchToFileKeyed(goStr(urlC), goStr(refererC), goStr(cookieC), goStr(uaC),
		goStr(destPathC), goStr(cancelKeyC))
	return C.CString(res)
}

//export FetchFree
func FetchFree(p *C.char) {
	if p != nil {
		C.free(unsafe.Pointer(p))
	}
}

func main() {}
