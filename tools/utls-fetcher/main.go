// libfetcher.so — uTLS fetcher for HarmonyOS (openharmony/arm64).
//
// Narrow C ABI for the NAPI bridge:
//   Fetch(url, referer, cookie, ua) -> char* result text (free with FetchFree)
//   FetchToFile(url, referer, cookie, ua, destPath) -> char* result text
//   FetchFree(p)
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
//   PROFILE: Chrome_152 (tls-client v1.16.0)
//   CERT_RELAXED: <0/1>         (r535: 1 when the first attempt died on an
//                                x509 verification error and the request was
//                                retried once with InsecureSkipVerify)
//   STATUS: <http status code, 0 on transport error>
//   FINAL_URL: <url after redirects>
//   BODY_BYTES: <bytes read, capped>
//   BODY_HEAD: <first ~200 bytes of body as text>
//   ERROR: <message>            (only when something failed)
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
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"unsafe"

	http "github.com/bogdanfinn/fhttp"
	tlsclient "github.com/bogdanfinn/tls-client"
	"github.com/bogdanfinn/tls-client/profiles"
)

const (
	profileName   = "Chrome_152"
	maxBodyRead   = 4 << 20 // 4 MiB cap on the diagnostic body read
	headBytes     = 200
	timeoutSecs   = 30
	maxRedirects  = 3
	fileTimeoutSecs = 120 // r532: per-segment budget for FetchToFile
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

// newClient builds the shared tls-client: Chrome_152 fingerprint profile
// and the redirect cap (at most maxRedirects follows — CheckRedirect runs
// before each follow with via = requests made so far, so len(via) > 3 is
// the would-be 4th follow). insecure=true skips certificate verification
// (r535 cert retry only — see isCertVerifyError).
func newClient(timeout int, insecure bool) (tlsclient.HttpClient, error) {
	opts := []tlsclient.HttpClientOption{
		tlsclient.WithTimeoutSeconds(timeout),
		tlsclient.WithClientProfile(profiles.Chrome_152),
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
	return tlsclient.NewHttpClient(tlsclient.NewNoopLogger(), opts...)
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

// doOnce performs one full attempt (client + request + Do) and returns the
// response with the body still open. Error strings keep the pre-r535
// shapes ("client init: …", "new request: …", bare Do error).
func doOnce(url, referer, cookie, ua string, timeout int, insecure bool) (*http.Response, error) {
	client, err := newClient(timeout, insecure)
	if err != nil {
		return nil, fmt.Errorf("client init: %v", err)
	}
	req, err := newRequest(url, referer, cookie, ua)
	if err != nil {
		return nil, fmt.Errorf("new request: %v", err)
	}
	return client.Do(req)
}

// doWithCertRetry runs the verifying attempt; only an x509 verification
// failure earns one relaxed (InsecureSkipVerify) retry, whose outcome
// then replaces the first attempt's. Returns the response (body open),
// the final error, and whether the relaxed retry was used.
func doWithCertRetry(url, referer, cookie, ua string, timeout int) (*http.Response, error, bool) {
	resp, err := doOnce(url, referer, cookie, ua, timeout, false)
	if err == nil || !isCertVerifyError(err) {
		return resp, err, false
	}
	resp2, err2 := doOnce(url, referer, cookie, ua, timeout, true)
	if err2 != nil {
		return nil, err2, true
	}
	return resp2, nil, true
}

// newRequest builds the GET with exactly the caller's headers — each of
// User-Agent / Referer / Cookie only when non-empty. r530: no Range header
// — the player's own segment requests carry only UA + Referer, and both
// fetch flavours must match that wire shape exactly.
func newRequest(url, referer, cookie, ua string) (*http.Request, error) {
	req, err := http.NewRequest(http.MethodGet, url, nil)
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

func doFetch(url, referer, cookie, ua string) string {
	var out strings.Builder
	fmt.Fprintf(&out, "PROFILE: %s (tls-client v1.16.0)\n", profileName)

	if url == "" {
		out.WriteString("CERT_RELAXED: 0\nSTATUS: 0\nERROR: empty url\n")
		return out.String()
	}

	resp, err, relaxed := doWithCertRetry(url, referer, cookie, ua, timeoutSecs)
	if relaxed {
		out.WriteString("CERT_RELAXED: 1\n")
	} else {
		out.WriteString("CERT_RELAXED: 0\n")
	}
	if err != nil {
		fmt.Fprintf(&out, "STATUS: 0\nERROR: %v\n", err)
		return out.String()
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
	}
	return out.String()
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
//   PROFILE: Chrome_152 (tls-client v1.16.0)
//   CERT_RELAXED: <0/1>         (r535: same cert-retry semantics as Fetch)
//   STATUS: <http status code, 0 on transport error>
//   FINAL_URL: <url after redirects>
//   BYTES: <bytes written to destPath>
//   ERROR: <message>            (only when something failed)
//
// The file is created only after a 2xx response arrives; any failure
// (transport, non-2xx, write error) removes it again, so the caller can
// treat "STATUS 2xx and no ERROR" as "destPath holds the whole segment".
func doFetchToFile(url, referer, cookie, ua, destPath string) string {
	var out strings.Builder
	fmt.Fprintf(&out, "PROFILE: %s (tls-client v1.16.0)\n", profileName)

	if url == "" {
		out.WriteString("CERT_RELAXED: 0\nSTATUS: 0\nBYTES: 0\nERROR: empty url\n")
		return out.String()
	}
	if destPath == "" {
		out.WriteString("CERT_RELAXED: 0\nSTATUS: 0\nBYTES: 0\nERROR: empty destPath\n")
		return out.String()
	}

	resp, err, relaxed := doWithCertRetry(url, referer, cookie, ua, fileTimeoutSecs)
	if relaxed {
		out.WriteString("CERT_RELAXED: 1\n")
	} else {
		out.WriteString("CERT_RELAXED: 0\n")
	}
	if err != nil {
		fmt.Fprintf(&out, "STATUS: 0\nBYTES: 0\nERROR: %v\n", err)
		return out.String()
	}
	defer resp.Body.Close()

	fmt.Fprintf(&out, "STATUS: %d\n", resp.StatusCode)
	if resp.Request != nil && resp.Request.URL != nil {
		fmt.Fprintf(&out, "FINAL_URL: %s\n", resp.Request.URL.String())
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		fmt.Fprintf(&out, "BYTES: 0\nERROR: http status %d\n", resp.StatusCode)
		return out.String()
	}

	f, err := os.Create(destPath)
	if err != nil {
		fmt.Fprintf(&out, "BYTES: 0\nERROR: create dest: %v\n", err)
		return out.String()
	}
	n, copyErr := io.Copy(f, resp.Body)
	closeErr := f.Close()
	if copyErr != nil {
		os.Remove(destPath)
		fmt.Fprintf(&out, "BYTES: %d\nERROR: body write: %v\n", n, copyErr)
		return out.String()
	}
	if closeErr != nil {
		os.Remove(destPath)
		fmt.Fprintf(&out, "BYTES: %d\nERROR: close dest: %v\n", n, closeErr)
		return out.String()
	}
	fmt.Fprintf(&out, "BYTES: %d\n", n)
	return out.String()
}

//export FetchToFile
func FetchToFile(urlC, refererC, cookieC, uaC, destPathC *C.char) *C.char {
	res := doFetchToFile(goStr(urlC), goStr(refererC), goStr(cookieC), goStr(uaC), goStr(destPathC))
	return C.CString(res)
}

//export FetchFree
func FetchFree(p *C.char) {
	if p != nil {
		C.free(unsafe.Pointer(p))
	}
}

func main() {}
