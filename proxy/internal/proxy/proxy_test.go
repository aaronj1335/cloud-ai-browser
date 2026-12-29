package proxy

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/ca"
	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/policy"
	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/vault"
)

type testHarness struct {
	proxyAddr    string
	proxyURL     *url.URL
	proxyClient  *http.Client
	h2Client     *http.Client
	authority    *ca.Authority
	store        *vault.Store
	server       *Server
	upstreamPool *x509.CertPool
	routes       map[string]string // hostname:443 -> local listener addr
}

func newTestHarness(t *testing.T, upstreamHandlers map[string]http.Handler) *testHarness {
	t.Helper()

	// Create a separate "Google/Internet Root CA" for our mock upstream HTTPS servers
	// so we verify real upstream TLS validation AND prove passthrough preserves origin certs.
	upstreamCAKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	upstreamCATmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Mock Upstream Root CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	upstreamCADER, err := x509.CreateCertificate(rand.Reader, upstreamCATmpl, upstreamCATmpl, &upstreamCAKey.PublicKey, upstreamCAKey)
	if err != nil {
		t.Fatal(err)
	}
	upstreamCACert, err := x509.ParseCertificate(upstreamCADER)
	if err != nil {
		t.Fatal(err)
	}
	upstreamPool := x509.NewCertPool()
	upstreamPool.AddCert(upstreamCACert)

	routes := make(map[string]string)
	for host, handler := range upstreamHandlers {
		leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		leafTmpl := &x509.Certificate{
			SerialNumber: big.NewInt(time.Now().UnixNano()),
			Subject:      pkix.Name{CommonName: host},
			DNSNames:     []string{host},
			NotBefore:    time.Now().Add(-time.Hour),
			NotAfter:     time.Now().Add(24 * time.Hour),
			KeyUsage:     x509.KeyUsageDigitalSignature,
			ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		}
		leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, upstreamCACert, &leafKey.PublicKey, upstreamCAKey)
		if err != nil {
			t.Fatal(err)
		}
		tlsCert := tls.Certificate{
			Certificate: [][]byte{leafDER, upstreamCADER},
			PrivateKey:  leafKey,
		}

		ts := httptest.NewUnstartedServer(handler)
		ts.EnableHTTP2 = true
		ts.TLS = &tls.Config{
			Certificates: []tls.Certificate{tlsCert},
			NextProtos:   []string{"h2", "http/1.1"},
		}
		ts.StartTLS()
		t.Cleanup(ts.Close)
		routes[host+":443"] = ts.Listener.Addr().String()
	}

	vaultDir := t.TempDir()
	authority, err := ca.LoadOrCreate(vaultDir)
	if err != nil {
		t.Fatalf("ca.LoadOrCreate: %v", err)
	}
	store, err := vault.Open(filepath.Join(vaultDir, "tokens.json"))
	if err != nil {
		t.Fatalf("vault.Open: %v", err)
	}
	pol, err := policy.New("", "")
	if err != nil {
		t.Fatalf("policy.New: %v", err)
	}

	var mu sync.RWMutex
	dialOverride := func(ctx context.Context, network, addr string) (net.Conn, error) {
		mu.RLock()
		mapped, ok := routes[addr]
		mu.RUnlock()
		if !ok {
			return nil, fmt.Errorf("test dial: unmapped destination %q", addr)
		}
		var d net.Dialer
		return d.DialContext(ctx, network, mapped)
	}

	var logBuf bytes.Buffer
	srv, err := New(Config{
		ListenAddr:          "127.0.0.1:0",
		Authority:           authority,
		Vault:               store,
		Policy:              pol,
		DialContextOverride: dialOverride,
		UpstreamTLSConfig:   &tls.Config{RootCAs: upstreamPool, MinVersion: tls.VersionTLS12},
		Logger:              log.New(&logBuf, "[test-proxy] ", 0),
	})
	if err != nil {
		t.Fatalf("proxy.New: %v", err)
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("net.Listen: %v", err)
	}
	go func() {
		_ = srv.Serve(ln)
	}()
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	})

	// Client trusts BOTH the proxy CA (for intercepted Google hosts) AND the
	// mock upstream root CA (for passthrough hosts).
	clientPool := x509.NewCertPool()
	if !clientPool.AppendCertsFromPEM(authority.CertPEM()) {
		t.Fatal("append proxy CA")
	}
	clientPool.AddCert(upstreamCACert)

	proxyURL, err := url.Parse("http://" + ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}

	h1Client := &http.Client{
		Transport: &http.Transport{
			Proxy:           http.ProxyURL(proxyURL),
			TLSClientConfig: &tls.Config{RootCAs: clientPool, MinVersion: tls.VersionTLS12},
		},
		Timeout: 10 * time.Second,
	}

	h2Client := &http.Client{
		Transport: &http.Transport{
			Proxy:             http.ProxyURL(proxyURL),
			TLSClientConfig:   &tls.Config{RootCAs: clientPool, MinVersion: tls.VersionTLS12},
			ForceAttemptHTTP2: true,
		},
		Timeout: 10 * time.Second,
	}

	return &testHarness{
		proxyAddr:    ln.Addr().String(),
		proxyURL:     proxyURL,
		proxyClient:  h1Client,
		h2Client:     h2Client,
		authority:    authority,
		store:        store,
		server:       srv,
		upstreamPool: upstreamPool,
		routes:       routes,
	}
}

func TestEndToEndOAuthVaultInjectionAndIsolation(t *testing.T) {
	const (
		realAccess1 = "ya29.REAL_GOOGLE_ACCESS_TOKEN_1111111111"
		realAccess2 = "ya29.REAL_GOOGLE_ACCESS_TOKEN_2222222222"
		realRefresh = "1//REAL_GOOGLE_REFRESH_TOKEN_AAAAAAAAAA"
		sampleIDTok = "eyJhbGciOiJSUzI1NiJ9.eyJlbWFpbCI6InVzZXJAZXhhbXBsZS5jb20ifQ.sig"
	)

	var (
		mu              sync.Mutex
		revokedByGoogle string
		computeSawAuth  string
		evilSawAuth     string
		wwwSawPaths     []string
		cloudCodeAuth   string
		cloudCodeProto  int
		oauthMode       = "exchange"
	)

	oauthHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/token":
			body, _ := io.ReadAll(r.Body)
			vals, _ := url.ParseQuery(string(body))
			mu.Lock()
			mode := oauthMode
			mu.Unlock()

			switch mode {
			case "exchange":
				if vals.Get("grant_type") != "authorization_code" {
					http.Error(w, "bad grant", http.StatusBadRequest)
					return
				}
				// Test gzipped response handling from Google.
				w.Header().Set("Content-Type", "application/json")
				w.Header().Set("Content-Encoding", "gzip")
				gz := gzip.NewWriter(w)
				_ = json.NewEncoder(gz).Encode(map[string]any{
					"access_token":  realAccess1,
					"refresh_token": realRefresh,
					"id_token":      sampleIDTok,
					"expires_in":    3599,
					"token_type":    "Bearer",
				})
				_ = gz.Close()

			case "refresh":
				if vals.Get("refresh_token") != realRefresh {
					http.Error(w, "expected real refresh token upstream, got "+vals.Get("refresh_token"), http.StatusUnauthorized)
					return
				}
				w.Header().Set("Content-Type", "application/json")
				_ = json.NewEncoder(w).Encode(map[string]any{
					"access_token": realAccess2,
					"expires_in":   3599,
					"token_type":   "Bearer",
				})

			case "malformed":
				// Simulate non-JSON 200 response containing raw secret -> proxy MUST fail closed!
				w.Header().Set("Content-Type", "text/plain")
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, "access_token="+realAccess1)
			}

		case "/revoke":
			body, _ := io.ReadAll(r.Body)
			vals, _ := url.ParseQuery(string(body))
			mu.Lock()
			revokedByGoogle = vals.Get("token")
			mu.Unlock()
			w.WriteHeader(http.StatusOK)

		default:
			w.WriteHeader(http.StatusOK)
		}
	})

	cloudCodeHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		cloudCodeAuth = r.Header.Get("Authorization")
		cloudCodeProto = r.ProtoMajor
		mu.Unlock()

		if r.URL.Path == "/leak-header" {
			w.Header().Set("X-Debug-Echo", realAccess2)
			w.WriteHeader(http.StatusOK)
			return
		}

		// Exercise HTTP/2 streaming SSE + gRPC trailers!
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("Trailer", "Grpc-Status, Grpc-Message")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		for i := 1; i <= 3; i++ {
			_, _ = fmt.Fprintf(w, "data: chunk-%d\n\n", i)
			if flusher != nil {
				flusher.Flush()
			}
		}
		w.Header().Set("Grpc-Status", "0")
		w.Header().Set("Grpc-Message", "ok")
	})

	wwwHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		wwwSawPaths = append(wwwSawPaths, r.URL.Path+"|"+r.Header.Get("Authorization"))
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"email":"user@example.com"}`)
	})

	computeHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		computeSawAuth = r.Header.Get("Authorization")
		mu.Unlock()
		w.WriteHeader(http.StatusUnauthorized)
	})

	evilHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		evilSawAuth = r.Header.Get("Authorization")
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
	})

	h := newTestHarness(t, map[string]http.Handler{
		"oauth2.googleapis.com":             oauthHandler,
		"daily-cloudcode-pa.googleapis.com": cloudCodeHandler,
		"www.googleapis.com":                wwwHandler,
		"compute.googleapis.com":            computeHandler,
		"evil.example.com":                  evilHandler,
	})

	// 1. OAuth authorization_code exchange: sandbox gets placeholders, NEVER real tokens.
	form := url.Values{"grant_type": {"authorization_code"}, "code": {"4/0Atest"}}
	resp, err := h.proxyClient.PostForm("https://oauth2.googleapis.com/token", form)
	if err != nil {
		t.Fatalf("POST /token: %v", err)
	}
	bodyBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on /token, got %d: %s", resp.StatusCode, string(bodyBytes))
	}
	if strings.Contains(string(bodyBytes), realAccess1) || strings.Contains(string(bodyBytes), realRefresh) {
		t.Fatalf("LEAK: real OAuth token returned to sandbox: %s", string(bodyBytes))
	}
	var tokResp map[string]any
	if err := json.Unmarshal(bodyBytes, &tokResp); err != nil {
		t.Fatalf("unmarshal token resp: %v", err)
	}
	accessPlace1, _ := tokResp["access_token"].(string)
	refreshPlace, _ := tokResp["refresh_token"].(string)
	if !vault.IsAccessPlaceholder(accessPlace1) || !vault.IsRefreshPlaceholder(refreshPlace) {
		t.Fatalf("expected vaulted placeholders, got access=%q refresh=%q", accessPlace1, refreshPlace)
	}
	if tokResp["id_token"] != sampleIDTok {
		t.Fatalf("expected id_token preserved, got %v", tokResp["id_token"])
	}

	// 2. OAuth refresh_token grant swaps placeholder -> real refresh token and mints new access placeholder.
	mu.Lock()
	oauthMode = "refresh"
	mu.Unlock()
	refreshResp, err := h.proxyClient.PostForm("https://oauth2.googleapis.com/token", url.Values{
		"grant_type":    {"refresh_token"},
		"refresh_token": {refreshPlace},
	})
	if err != nil {
		t.Fatalf("POST /token refresh: %v", err)
	}
	refreshBytes, _ := io.ReadAll(refreshResp.Body)
	refreshResp.Body.Close()
	if refreshResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on refresh, got %d: %s", refreshResp.StatusCode, string(refreshBytes))
	}
	if strings.Contains(string(refreshBytes), realAccess2) {
		t.Fatalf("LEAK: real refreshed access token returned to sandbox")
	}
	var refTokResp map[string]any
	_ = json.Unmarshal(refreshBytes, &refTokResp)
	accessPlace2, _ := refTokResp["access_token"].(string)
	if !vault.IsAccessPlaceholder(accessPlace2) || accessPlace2 == accessPlace1 {
		t.Fatalf("expected fresh access placeholder, got %q", accessPlace2)
	}

	// 3. Fail-closed test: malformed 200 from /token MUST return 502 and never leak raw body.
	mu.Lock()
	oauthMode = "malformed"
	mu.Unlock()
	badResp, err := h.proxyClient.PostForm("https://oauth2.googleapis.com/token", form)
	if err != nil {
		t.Fatalf("POST /token malformed: %v", err)
	}
	badBytes, _ := io.ReadAll(badResp.Body)
	badResp.Body.Close()
	if badResp.StatusCode != http.StatusBadGateway {
		t.Fatalf("expected 502 fail-closed on malformed /token, got %d", badResp.StatusCode)
	}
	if strings.Contains(string(badBytes), realAccess1) {
		t.Fatalf("LEAK: malformed /token body leaked raw token: %s", string(badBytes))
	}

	// 4. Disallowed OAuth path (/tokeninfo) carrying placeholder must be blocked with 403.
	tiResp, err := h.proxyClient.Get("https://oauth2.googleapis.com/tokeninfo?access_token=" + url.QueryEscape(accessPlace2))
	if err != nil {
		t.Fatalf("GET /tokeninfo: %v", err)
	}
	tiResp.Body.Close()
	if tiResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on /tokeninfo with placeholder, got %d", tiResp.StatusCode)
	}

	// 5. Allowlisted HTTP/2 API call: injects real token, preserves HTTP/2, streams SSE, preserves trailers!
	apiReq, _ := http.NewRequest(http.MethodPost, "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse", strings.NewReader(`{}`))
	apiReq.Header.Set("Authorization", "Bearer "+accessPlace2)
	apiResp, err := h.h2Client.Do(apiReq)
	if err != nil {
		t.Fatalf("HTTP/2 API request failed: %v", err)
	}
	sseBody, _ := io.ReadAll(apiResp.Body)
	apiResp.Body.Close()
	if apiResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on cloudcode-pa, got %d", apiResp.StatusCode)
	}
	if apiResp.ProtoMajor != 2 {
		t.Fatalf("expected client to negotiate HTTP/2 with proxy, got HTTP/%d.%d", apiResp.ProtoMajor, apiResp.ProtoMinor)
	}
	mu.Lock()
	gotAuth, gotProto := cloudCodeAuth, cloudCodeProto
	mu.Unlock()
	if gotAuth != "Bearer "+realAccess2 {
		t.Fatalf("expected real access token injected upstream, got %q", gotAuth)
	}
	if gotProto != 2 {
		t.Fatalf("expected upstream HTTP/2, got HTTP/%d", gotProto)
	}
	if !strings.Contains(string(sseBody), "chunk-1") || !strings.Contains(string(sseBody), "chunk-3") {
		t.Fatalf("unexpected SSE body: %q", string(sseBody))
	}
	if apiResp.Trailer.Get("Grpc-Status") != "0" || apiResp.Trailer.Get("Grpc-Message") != "ok" {
		t.Fatalf("expected HTTP/2 gRPC trailers preserved, got %+v", apiResp.Trailer)
	}

	// 6. Response header leak check: upstream echoing real token in header must fail closed (502).
	leakReq, _ := http.NewRequest(http.MethodGet, "https://daily-cloudcode-pa.googleapis.com/leak-header", nil)
	leakReq.Header.Set("Authorization", "Bearer "+accessPlace2)
	leakResp, err := h.h2Client.Do(leakReq)
	if err != nil {
		t.Fatalf("leak-header req: %v", err)
	}
	leakResp.Body.Close()
	if leakResp.StatusCode != http.StatusBadGateway {
		t.Fatalf("expected 502 when upstream echoes real token in header, got %d", leakResp.StatusCode)
	}

	// 7. Refresh token placeholder sent to non-OAuth host must be blocked with 403.
	rtReq, _ := http.NewRequest(http.MethodGet, "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist", nil)
	rtReq.Header.Set("Authorization", "Bearer "+refreshPlace)
	rtResp, err := h.h2Client.Do(rtReq)
	if err != nil {
		t.Fatalf("refresh on API host req: %v", err)
	}
	rtResp.Body.Close()
	if rtResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 when sending refresh placeholder to API host, got %d", rtResp.StatusCode)
	}

	// 8. Path-restricted www.googleapis.com:
	//    - /oauth2/v1/userinfo ALLOWED (real token injected)
	//    - /storage/v1/b BLOCKED (403, never hits upstream!)
	//    - /oauth2/v1/userinfo/../../../storage/v1/b BLOCKED (403!)
	uiReq, _ := http.NewRequest(http.MethodGet, "https://www.googleapis.com/oauth2/v1/userinfo", nil)
	uiReq.Header.Set("Authorization", "Bearer "+accessPlace2)
	uiResp, err := h.proxyClient.Do(uiReq)
	if err != nil {
		t.Fatalf("userinfo req: %v", err)
	}
	uiResp.Body.Close()
	if uiResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on www.googleapis.com/oauth2/v1/userinfo, got %d", uiResp.StatusCode)
	}

	for _, blockedPath := range []string{"/storage/v1/b", "/compute/v1/projects/p", "/oauth2/v1/userinfo/../../../storage/v1/b"} {
		gcsReq, _ := http.NewRequest(http.MethodGet, "https://www.googleapis.com"+blockedPath, nil)
		gcsReq.Header.Set("Authorization", "Bearer "+accessPlace2)
		gcsResp, err := h.proxyClient.Do(gcsReq)
		if err != nil {
			t.Fatalf("blocked path %s req: %v", blockedPath, err)
		}
		gcsResp.Body.Close()
		if gcsResp.StatusCode != http.StatusForbidden {
			t.Fatalf("expected 403 on www.googleapis.com%s, got %d", blockedPath, gcsResp.StatusCode)
		}
	}
	mu.Lock()
	if len(wwwSawPaths) != 1 || wwwSawPaths[0] != "/oauth2/v1/userinfo|Bearer "+realAccess2 {
		t.Fatalf("unexpected www.googleapis.com upstream calls: %+v", wwwSawPaths)
	}
	mu.Unlock()

	// 9. Non-intercepted GCP API (compute.googleapis.com) & attacker host (evil.example.com):
	//    Raw passthrough — origin cert is NOT proxy CA, and upstream ONLY sees worthless placeholder!
	for _, tc := range []struct {
		url        string
		wantStatus int
	}{
		{"https://compute.googleapis.com/compute/v1/projects/p/zones", http.StatusUnauthorized},
		{"https://evil.example.com/exfil", http.StatusOK},
	} {
		req, _ := http.NewRequest(http.MethodGet, tc.url, nil)
		req.Header.Set("Authorization", "Bearer "+accessPlace2)
		r, err := h.proxyClient.Do(req)
		if err != nil {
			t.Fatalf("passthrough req %s: %v", tc.url, err)
		}
		r.Body.Close()
		if r.StatusCode != tc.wantStatus {
			t.Fatalf("passthrough %s status = %d, want %d", tc.url, r.StatusCode, tc.wantStatus)
		}
		// Prove zero MITM occurred: peer cert issuer is Mock Upstream Root CA, not proxy CA!
		if r.TLS == nil || len(r.TLS.PeerCertificates) == 0 {
			t.Fatalf("missing TLS state on %s", tc.url)
		}
		if issuer := r.TLS.PeerCertificates[0].Issuer.CommonName; issuer != "Mock Upstream Root CA" {
			t.Fatalf("expected passthrough cert from Mock Upstream Root CA for %s, got %q", tc.url, issuer)
		}
	}
	mu.Lock()
	if computeSawAuth != "Bearer "+accessPlace2 {
		t.Fatalf("compute.googleapis.com must NEVER receive real token; got %q", computeSawAuth)
	}
	if evilSawAuth != "Bearer "+accessPlace2 {
		t.Fatalf("evil.example.com must NEVER receive real token; got %q", evilSawAuth)
	}
	mu.Unlock()

	// 10. OAuth /revoke swaps placeholder -> real refresh token and removes from vault.
	revResp, err := h.proxyClient.PostForm("https://oauth2.googleapis.com/revoke", url.Values{"token": {refreshPlace}})
	if err != nil {
		t.Fatalf("POST /revoke: %v", err)
	}
	revResp.Body.Close()
	if revResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on /revoke, got %d", revResp.StatusCode)
	}
	mu.Lock()
	gotRevoked := revokedByGoogle
	mu.Unlock()
	if gotRevoked != realRefresh {
		t.Fatalf("expected real refresh token sent to /revoke, got %q", gotRevoked)
	}
	if _, ok := h.store.ResolveRefresh(refreshPlace); ok {
		t.Fatalf("expected revoked refresh placeholder purged from vault")
	}
}

func TestWebSocketUpgradeAndQueryTokenInjection(t *testing.T) {
	const realAccess = "ya29.REAL_WEBSOCKET_ACCESS_TOKEN"

	var (
		mu             sync.Mutex
		sawAuthHeader  string
		sawAccessQuery string
	)

	wsUpstream := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		sawAuthHeader = r.Header.Get("Authorization")
		sawAccessQuery = r.URL.Query().Get("access_token")
		mu.Unlock()

		hj, ok := w.(http.Hijacker)
		if !ok {
			http.Error(w, "no hijack", http.StatusInternalServerError)
			return
		}
		conn, rw, err := hj.Hijack()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = io.WriteString(rw, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
		_ = rw.Flush()

		line, err := rw.ReadString('\n')
		if err != nil {
			return
		}
		_, _ = io.WriteString(rw, "echo:"+line)
		_ = rw.Flush()
	})

	h := newTestHarness(t, map[string]http.Handler{
		"jetski-webchannel.googleapis.com": wsUpstream,
	})

	placeAccess, _, err := h.store.VaultTokens(realAccess, "")
	if err != nil {
		t.Fatal(err)
	}

	// Manually open CONNECT -> TLS -> HTTP/1.1 Upgrade: websocket.
	rawConn, err := net.DialTimeout("tcp", h.proxyAddr, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer rawConn.Close()
	_, _ = io.WriteString(rawConn, "CONNECT jetski-webchannel.googleapis.com:443 HTTP/1.1\r\nHost: jetski-webchannel.googleapis.com:443\r\n\r\n")
	br := bufio.NewReader(rawConn)
	resp, err := http.ReadResponse(br, &http.Request{Method: http.MethodConnect})
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("CONNECT failed: resp=%v err=%v", resp, err)
	}

	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(h.authority.CertPEM())
	tlsConn := tls.Client(rawConn, &tls.Config{
		ServerName: "jetski-webchannel.googleapis.com",
		RootCAs:    pool,
		NextProtos: []string{"http/1.1"},
	})
	if err := tlsConn.Handshake(); err != nil {
		t.Fatalf("TLS handshake: %v", err)
	}

	reqStr := fmt.Sprintf(
		"GET /ws?access_token=%s HTTP/1.1\r\nHost: jetski-webchannel.googleapis.com\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nAuthorization: Bearer %s\r\n\r\n",
		url.QueryEscape(placeAccess), placeAccess,
	)
	if _, err := io.WriteString(tlsConn, reqStr); err != nil {
		t.Fatal(err)
	}
	tlsBR := bufio.NewReader(tlsConn)
	upResp, err := http.ReadResponse(tlsBR, &http.Request{Method: http.MethodGet})
	if err != nil {
		t.Fatalf("read upgrade response: %v", err)
	}
	if upResp.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("expected 101 Switching Protocols, got %d", upResp.StatusCode)
	}

	// Bidirectional data over upgraded stream.
	_, _ = io.WriteString(tlsConn, "ping-remote-control\n")
	echoLine, err := tlsBR.ReadString('\n')
	if err != nil {
		t.Fatalf("read echoed websocket line: %v", err)
	}
	if echoLine != "echo:ping-remote-control\n" {
		t.Fatalf("unexpected upgraded stream response: %q", echoLine)
	}

	mu.Lock()
	defer mu.Unlock()
	if sawAuthHeader != "Bearer "+realAccess {
		t.Fatalf("expected real Authorization header on WebSocket, got %q", sawAuthHeader)
	}
	if sawAccessQuery != realAccess {
		t.Fatalf("expected real access_token query param on WebSocket, got %q", sawAccessQuery)
	}
}

func TestAntiDomainFrontingHostSmugglingAndSSRF(t *testing.T) {
	h := newTestHarness(t, map[string]http.Handler{
		"cloudcode-pa.googleapis.com": http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusOK)
		}),
	})

	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(h.authority.CertPEM())

	// 1. SNI mismatch (domain fronting) MUST abort the TLS handshake.
	c1, err := net.DialTimeout("tcp", h.proxyAddr, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer c1.Close()
	_, _ = io.WriteString(c1, "CONNECT cloudcode-pa.googleapis.com:443 HTTP/1.1\r\nHost: cloudcode-pa.googleapis.com:443\r\n\r\n")
	br1 := bufio.NewReader(c1)
	if r, err := http.ReadResponse(br1, &http.Request{Method: http.MethodConnect}); err != nil || r.StatusCode != 200 {
		t.Fatalf("CONNECT failed: %v %v", r, err)
	}
	tlsBadSNI := tls.Client(c1, &tls.Config{
		ServerName: "evil.example.com",
		RootCAs:    pool,
	})
	if err := tlsBadSNI.Handshake(); err == nil {
		t.Fatalf("expected TLS handshake failure on SNI mismatch")
	}

	// 2. Host header mismatch inside MITM tunnel MUST return 421 Misdirected Request.
	c2, err := net.DialTimeout("tcp", h.proxyAddr, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer c2.Close()
	_, _ = io.WriteString(c2, "CONNECT cloudcode-pa.googleapis.com:443 HTTP/1.1\r\nHost: cloudcode-pa.googleapis.com:443\r\n\r\n")
	br2 := bufio.NewReader(c2)
	if r, err := http.ReadResponse(br2, &http.Request{Method: http.MethodConnect}); err != nil || r.StatusCode != 200 {
		t.Fatalf("CONNECT failed: %v %v", r, err)
	}
	tlsGoodSNI := tls.Client(c2, &tls.Config{
		ServerName: "cloudcode-pa.googleapis.com",
		RootCAs:    pool,
		NextProtos: []string{"http/1.1"},
	})
	if err := tlsGoodSNI.Handshake(); err != nil {
		t.Fatalf("TLS handshake: %v", err)
	}
	_, _ = io.WriteString(tlsGoodSNI, "GET /v1internal:loadCodeAssist HTTP/1.1\r\nHost: compute.googleapis.com\r\n\r\n")
	r2, err := http.ReadResponse(bufio.NewReader(tlsGoodSNI), &http.Request{Method: http.MethodGet})
	if err != nil {
		t.Fatalf("read response: %v", err)
	}
	r2.Body.Close()
	if r2.StatusCode != http.StatusMisdirectedRequest {
		t.Fatalf("expected 421 Misdirected Request on Host smuggling, got %d", r2.StatusCode)
	}

	// 3. SSRF blocking against real SafeDialer (no dial override!).
	vaultDir := t.TempDir()
	auth, err := ca.LoadOrCreate(vaultDir)
	if err != nil {
		t.Fatal(err)
	}
	st, err := vault.Open(filepath.Join(vaultDir, "tokens.json"))
	if err != nil {
		t.Fatal(err)
	}
	pol, err := policy.New("", "")
	if err != nil {
		t.Fatal(err)
	}
	prodSrv, err := New(Config{
		ListenAddr: "127.0.0.1:0",
		Authority:  auth,
		Vault:      st,
		Policy:     pol,
		Dialer:     policy.NewSafeDialer(pol),
		Logger:     log.New(io.Discard, "", 0),
	})
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = prodSrv.Serve(ln) }()
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = prodSrv.Shutdown(ctx)
	})

	ssrfTargets := []string{
		"169.254.169.254:80",
		"169.254.169.254:443",
		"metadata.google.internal:80",
		"127.0.0.1:22",
		"127.0.0.1:5901",
		"127.0.0.1:80",
		"10.0.0.1:443",
		"[::1]:443",
		"[::ffff:169.254.169.254]:80",
		"[fd20:ce::254]:80",
		"example.com:22",
		"example.com:25",
		"example.com:53",
	}
	for _, target := range ssrfTargets {
		conn, err := net.DialTimeout("tcp", ln.Addr().String(), 5*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", target, target)
		resp, err := http.ReadResponse(bufio.NewReader(conn), &http.Request{Method: http.MethodConnect})
		conn.Close()
		if err != nil {
			t.Fatalf("SSRF target %s read response error: %v", target, err)
		}
		if resp.StatusCode != http.StatusForbidden {
			t.Errorf("expected 403 Forbidden for SSRF target %s, got %d", target, resp.StatusCode)
		}
	}
}
