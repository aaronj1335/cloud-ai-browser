// Package proxy implements a selective TLS-intercepting forward proxy that
// vaults Google OAuth tokens outside the untrusted sandbox UID and injects real
// bearer tokens only onto strictly allowlisted Antigravity Google API endpoints.
package proxy

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/ca"
	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/policy"
	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/vault"
)

const (
	maxOAuthBodyBytes = 1 << 20 // 1 MiB cap for OAuth /token & /revoke payloads
)

// Config configures the Token-Vault Forward Proxy.
type Config struct {
	ListenAddr string
	Authority  *ca.Authority
	Vault      *vault.Store
	Policy     *policy.Engine
	Dialer     *policy.SafeDialer
	Logger     *log.Logger

	// Optional overrides for unit/integration tests only.
	DialContextOverride func(ctx context.Context, network, addr string) (net.Conn, error)
	UpstreamTLSConfig   *tls.Config
}

// Server is the running Token-Vault Forward Proxy.
type Server struct {
	cfg                Config
	log                *log.Logger
	dialContext        func(ctx context.Context, network, addr string) (net.Conn, error)
	h2Transport        *http.Transport
	h1UpgradeTransport *http.Transport
	plainTransport     *http.Transport
	oauthClient        *http.Client

	mitmListener *chanListener
	mitmServer   *http.Server
	frontServer  *http.Server

	wg sync.WaitGroup
}

type connectTarget struct {
	host string
	port string
}

type connectTargetKey struct{}

// New builds a configured proxy Server.
func New(cfg Config) (*Server, error) {
	if cfg.Authority == nil {
		return nil, errors.New("proxy: Authority is required")
	}
	if cfg.Vault == nil {
		return nil, errors.New("proxy: Vault is required")
	}
	if cfg.Policy == nil {
		return nil, errors.New("proxy: Policy is required")
	}
	if cfg.Dialer == nil {
		cfg.Dialer = policy.NewSafeDialer(cfg.Policy)
	}
	logger := cfg.Logger
	if logger == nil {
		logger = log.Default()
	}

	dialFn := cfg.Dialer.DialContext
	if cfg.DialContextOverride != nil {
		dialFn = cfg.DialContextOverride
	}

	baseTLS := &tls.Config{
		MinVersion: tls.VersionTLS12,
	}
	if cfg.UpstreamTLSConfig != nil {
		baseTLS = cfg.UpstreamTLSConfig.Clone()
		if baseTLS.MinVersion == 0 {
			baseTLS.MinVersion = tls.VersionTLS12
		}
	}

	h2Transport := &http.Transport{
		DialContext:           dialFn,
		TLSClientConfig:       baseTLS.Clone(),
		ForceAttemptHTTP2:     true,
		DisableCompression:    true, // preserve upstream framing, SSE, and gRPC encoding
		MaxIdleConns:          100,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   15 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
		ResponseHeaderTimeout: 0, // long-running SSE / gRPC / WebChannel streams
	}

	// WebSocket upgrades require HTTP/1.1 upstream in Go's httputil.ReverseProxy.
	h1UpgradeTransport := &http.Transport{
		DialContext:           dialFn,
		TLSClientConfig:       baseTLS.Clone(),
		ForceAttemptHTTP2:     false,
		TLSNextProto:          make(map[string]func(string, *tls.Conn) http.RoundTripper),
		DisableCompression:    true,
		MaxIdleConns:          32,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   15 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
		ResponseHeaderTimeout: 0,
	}

	plainTransport := &http.Transport{
		DialContext:           dialFn,
		DisableCompression:    true,
		MaxIdleConns:          64,
		IdleConnTimeout:       60 * time.Second,
		ResponseHeaderTimeout: 60 * time.Second,
	}

	oauthClient := &http.Client{
		Transport: h2Transport,
		Timeout:   30 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	s := &Server{
		cfg:                cfg,
		log:                logger,
		dialContext:        dialFn,
		h2Transport:        h2Transport,
		h1UpgradeTransport: h1UpgradeTransport,
		plainTransport:     plainTransport,
		oauthClient:        oauthClient,
		mitmListener:       newChanListener(),
	}

	s.mitmServer = &http.Server{
		Handler:           http.HandlerFunc(s.handleMITMRequest),
		ReadHeaderTimeout: 30 * time.Second,
		IdleTimeout:       5 * time.Minute,
		ErrorLog:          logger,
		TLSConfig: &tls.Config{
			MinVersion:     tls.VersionTLS12,
			NextProtos:     []string{"h2", "http/1.1"},
			GetCertificate: s.getMITMCertificate,
		},
		ConnContext: func(ctx context.Context, c net.Conn) context.Context {
			if tlsConn, ok := c.(*tls.Conn); ok {
				if tc, ok := tlsConn.NetConn().(*taggedConn); ok {
					return context.WithValue(ctx, connectTargetKey{}, tc.target)
				}
			}
			if tc, ok := c.(*taggedConn); ok {
				return context.WithValue(ctx, connectTargetKey{}, tc.target)
			}
			return ctx
		},
	}

	s.frontServer = &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           http.HandlerFunc(s.handleProxyRequest),
		ReadHeaderTimeout: 30 * time.Second,
		IdleTimeout:       5 * time.Minute,
		ErrorLog:          logger,
		// Disable HTTP/2 on the cleartext proxy listener so CONNECT hijacking
		// stays standard HTTP/1.1.
		TLSNextProto: make(map[string]func(*http.Server, *tls.Conn, http.Handler)),
	}

	return s, nil
}

// Serve runs the proxy on the provided TCP listener until Shutdown is called.
func (s *Server) Serve(ln net.Listener) error {
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		if err := s.mitmServer.ServeTLS(s.mitmListener, "", ""); err != nil && !errors.Is(err, http.ErrServerClosed) && !errors.Is(err, net.ErrClosed) {
			s.log.Printf("mitm server error: %v", err)
		}
	}()

	err := s.frontServer.Serve(ln)
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

// ListenAndServe binds cfg.ListenAddr and serves proxy requests.
func (s *Server) ListenAndServe() error {
	ln, err := net.Listen("tcp", s.cfg.ListenAddr)
	if err != nil {
		return err
	}
	return s.Serve(ln)
}

// Shutdown gracefully stops the proxy and drains active MITM connections.
func (s *Server) Shutdown(ctx context.Context) error {
	errFront := s.frontServer.Shutdown(ctx)
	_ = s.mitmListener.Close()
	errMITM := s.mitmServer.Shutdown(ctx)
	s.h2Transport.CloseIdleConnections()
	s.h1UpgradeTransport.CloseIdleConnections()
	s.plainTransport.CloseIdleConnections()
	s.wg.Wait()
	if errFront != nil {
		return errFront
	}
	return errMITM
}

func (s *Server) handleProxyRequest(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodConnect {
		s.handleConnect(w, r)
		return
	}
	s.handlePlainHTTP(w, r)
}

func (s *Server) handleConnect(w http.ResponseWriter, r *http.Request) {
	host, port, err := net.SplitHostPort(r.Host)
	if err != nil {
		http.Error(w, "invalid CONNECT authority", http.StatusBadRequest)
		return
	}
	normHost := policy.NormalizeHost(host)
	if normHost == "" || !s.cfg.Policy.IsPortAllowed(port) {
		s.log.Printf("blocked CONNECT host=%q port=%q (port/host policy)", normHost, port)
		http.Error(w, "forbidden by proxy policy", http.StatusForbidden)
		return
	}
	if !s.cfg.Policy.UnsafeAllowLoopbackForTesting && policy.IsBlockedHostname(normHost) {
		s.log.Printf("blocked CONNECT host=%q (internal/metadata hostname)", normHost)
		http.Error(w, "forbidden by proxy policy", http.StatusForbidden)
		return
	}

	// Selective TLS MITM applies ONLY to allowlisted Antigravity/OAuth hosts on port 443.
	if port == "443" && s.cfg.Policy.ShouldIntercept(normHost) {
		s.handleMITMConnect(w, r, connectTarget{host: normHost, port: port})
		return
	}

	// All other destinations (general open-web browsing, accounts.google.com, etc.)
	// use pure raw TCP CONNECT passthrough with zero TLS interception.
	s.handlePassthroughConnect(w, r, normHost, port)
}

func (s *Server) handlePassthroughConnect(w http.ResponseWriter, r *http.Request, host, port string) {
	upstream, err := s.dialContext(r.Context(), "tcp", net.JoinHostPort(host, port))
	if err != nil {
		if errors.Is(err, policy.ErrBlockedAddress) {
			s.log.Printf("blocked passthrough CONNECT host=%q port=%q: %v", host, port, err)
			http.Error(w, "destination blocked by proxy egress policy", http.StatusForbidden)
			return
		}
		http.Error(w, "upstream connect failed", http.StatusBadGateway)
		return
	}

	hj, ok := w.(http.Hijacker)
	if !ok {
		_ = upstream.Close()
		http.Error(w, "hijacking not supported", http.StatusInternalServerError)
		return
	}
	clientConn, bufRW, err := hj.Hijack()
	if err != nil {
		_ = upstream.Close()
		return
	}

	if _, err := io.WriteString(clientConn, "HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil {
		_ = upstream.Close()
		_ = clientConn.Close()
		return
	}

	wrappedClient := wrapPrefixedConn(clientConn, bufRW)
	spliceConns(wrappedClient, upstream)
}

func (s *Server) handleMITMConnect(w http.ResponseWriter, _ *http.Request, target connectTarget) {
	hj, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "hijacking not supported", http.StatusInternalServerError)
		return
	}
	clientConn, bufRW, err := hj.Hijack()
	if err != nil {
		return
	}

	if _, err := io.WriteString(clientConn, "HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil {
		_ = clientConn.Close()
		return
	}

	wrapped := &taggedConn{
		Conn:   wrapPrefixedConn(clientConn, bufRW),
		target: target,
	}
	if err := s.mitmListener.Enqueue(wrapped); err != nil {
		_ = wrapped.Close()
	}
}

func (s *Server) getMITMCertificate(hello *tls.ClientHelloInfo) (*tls.Certificate, error) {
	tc, ok := hello.Conn.(*taggedConn)
	if !ok {
		return nil, errors.New("missing CONNECT target on MITM connection")
	}
	targetHost := tc.target.host

	// Anti-domain-fronting check: TLS SNI must match the CONNECT authority.
	if hello.ServerName != "" {
		sni := policy.NormalizeHost(hello.ServerName)
		if sni != targetHost {
			s.log.Printf("rejected MITM TLS handshake: SNI %q does not match CONNECT host %q", sni, targetHost)
			return nil, fmt.Errorf("SNI mismatch: %q != %q", sni, targetHost)
		}
	}

	return s.cfg.Authority.LeafForHost(targetHost)
}

func (s *Server) handleMITMRequest(w http.ResponseWriter, r *http.Request) {
	target, ok := r.Context().Value(connectTargetKey{}).(connectTarget)
	if !ok || target.host == "" {
		http.Error(w, "missing CONNECT target context", http.StatusBadRequest)
		return
	}

	// Anti-host-header-smuggling check: HTTP Host / :authority must match CONNECT host.
	if r.Host != "" {
		reqHost := policy.NormalizeHost(r.Host)
		if reqHost != target.host {
			s.log.Printf("rejected host header mismatch: Host=%q CONNECT=%q", reqHost, target.host)
			http.Error(w, "misdirected request: Host does not match CONNECT target", http.StatusMisdirectedRequest)
			return
		}
	}

	if s.cfg.Policy.IsOAuthHost(target.host) {
		s.handleOAuthHostRequest(w, r, target)
		return
	}

	s.handleAPIHostRequest(w, r, target)
}

func (s *Server) handleOAuthHostRequest(w http.ResponseWriter, r *http.Request, target connectTarget) {
	cleanPath := cleanPathStrict(r.URL.Path)

	// Reject any path traversal attempt on oauth2.googleapis.com.
	if hasRawTraversal(r.URL.Path, r.URL.RawPath) {
		s.log.Printf("blocked path traversal on %s path=%q", target.host, r.URL.Path)
		http.Error(w, "forbidden path", http.StatusForbidden)
		return
	}

	switch {
	case (cleanPath == "/token" || cleanPath == "/o/oauth2/token") && r.Method == http.MethodPost:
		s.handleOAuthToken(w, r, target)
		return
	case cleanPath == "/revoke" && (r.Method == http.MethodPost || r.Method == http.MethodGet):
		s.handleOAuthRevoke(w, r, target)
		return
	default:
		// Block any attempt to send a vaulted placeholder to non-allowlisted
		// OAuth endpoints (e.g. /tokeninfo).
		if requestHasAnyPlaceholder(r) {
			s.log.Printf("blocked placeholder token on disallowed OAuth path host=%s path=%s", target.host, cleanPath)
			http.Error(w, "token injection forbidden on this path", http.StatusForbidden)
			return
		}
		// Unauthenticated metadata endpoints (e.g. /.well-known/...) pass through without injection.
		s.forwardIntercepted(w, r, target, "", false)
	}
}

func (s *Server) handleOAuthToken(w http.ResponseWriter, r *http.Request, target connectTarget) {
	rawBody, err := readLimitedBody(r.Body, maxOAuthBodyBytes)
	if err != nil {
		http.Error(w, "failed to read token request body", http.StatusBadRequest)
		return
	}

	rewrittenBody, rewrittenQuery, err := s.rewriteOAuthRefreshInput(r.Header.Get("Content-Type"), rawBody, r.URL.RawQuery)
	if err != nil {
		http.Error(w, "invalid token request payload", http.StatusBadRequest)
		return
	}

	upURL := buildUpstreamURL(target, r.URL.Path, rewrittenQuery)
	upReq, err := http.NewRequestWithContext(r.Context(), r.Method, upURL, bytes.NewReader(rewrittenBody))
	if err != nil {
		http.Error(w, "failed to build upstream token request", http.StatusInternalServerError)
		return
	}
	copyRequestHeaders(upReq.Header, r.Header, true /* stripAcceptEncoding */)
	upReq.Host = upstreamHostHeader(target)
	upReq.ContentLength = int64(len(rewrittenBody))

	resp, err := s.oauthClient.Do(upReq)
	if err != nil {
		s.log.Printf("upstream OAuth /token request failed: %v", err)
		http.Error(w, "upstream token exchange failed", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	respBody, err := readResponseBodyMaybeGzip(resp, maxOAuthBodyBytes)
	if err != nil {
		s.log.Printf("failed to read upstream OAuth /token response: %v", err)
		http.Error(w, "failed to read upstream token response", http.StatusBadGateway)
		return
	}

	// Non-2xx responses (e.g. 400 invalid_grant): scrub defensively and forward status.
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		scrubbed := []byte(s.cfg.Vault.ScrubRealTokens(string(respBody)))
		writeSanitizedResponse(w, resp.StatusCode, resp.Header, scrubbed, s.cfg.Vault)
		return
	}

	// 2xx response from Google /token: MUST parse as JSON and vault tokens atomically.
	// FAIL CLOSED if parsing or persistence fails — never leak raw tokens to sandbox.
	var payload map[string]any
	if err := json.Unmarshal(respBody, &payload); err != nil || payload == nil {
		s.log.Printf("FAIL-CLOSED: non-JSON 2xx response from %s%s; refusing to forward", target.host, r.URL.Path)
		writeVaultFailClosedError(w, "upstream token response was not valid JSON")
		return
	}

	realAccess, _ := payload["access_token"].(string)
	realRefresh, _ := payload["refresh_token"].(string)

	if realAccess != "" || realRefresh != "" {
		accessPlace, refreshPlace, err := s.cfg.Vault.VaultTokens(realAccess, realRefresh)
		if err != nil {
			s.log.Printf("FAIL-CLOSED: failed to persist vaulted tokens: %v", err)
			writeVaultFailClosedError(w, "failed to persist vaulted credentials")
			return
		}
		if realAccess != "" {
			payload["access_token"] = accessPlace
		}
		if realRefresh != "" {
			payload["refresh_token"] = refreshPlace
		}
		accessCnt, refreshCnt := s.cfg.Vault.Stats()
		s.log.Printf("vaulted OAuth tokens (has_access=%t has_refresh=%t; vault_counts access=%d refresh=%d)",
			realAccess != "", realRefresh != "", accessCnt, refreshCnt)
	}

	outBytes, err := json.Marshal(payload)
	if err != nil {
		s.log.Printf("FAIL-CLOSED: failed to marshal vaulted token response: %v", err)
		writeVaultFailClosedError(w, "failed to serialize vaulted response")
		return
	}

	// Belt-and-suspenders check: ensure no real token appears anywhere in serialized output.
	if s.cfg.Vault.ContainsRealToken(string(outBytes)) {
		s.log.Printf("FAIL-CLOSED: real token detected in outgoing /token payload; blocking response")
		writeVaultFailClosedError(w, "token leak prevented")
		return
	}

	hdr := resp.Header.Clone()
	hdr.Set("Content-Type", "application/json; charset=utf-8")
	writeSanitizedResponse(w, resp.StatusCode, hdr, outBytes, s.cfg.Vault)
}

func (s *Server) handleOAuthRevoke(w http.ResponseWriter, r *http.Request, target connectTarget) {
	rawBody, err := readLimitedBody(r.Body, maxOAuthBodyBytes)
	if err != nil {
		http.Error(w, "failed to read revoke request body", http.StatusBadRequest)
		return
	}

	var revokedPlaceholders []string
	rewrittenQuery := r.URL.RawQuery
	if rewrittenQuery != "" {
		if q, parseErr := url.ParseQuery(rewrittenQuery); parseErr == nil {
			changed := false
			for i, tok := range q["token"] {
				if realTok, _, ok := s.cfg.Vault.ResolveAny(tok); ok {
					q["token"][i] = realTok
					revokedPlaceholders = append(revokedPlaceholders, tok)
					changed = true
				}
			}
			if changed {
				rewrittenQuery = q.Encode()
			}
		}
	}

	rewrittenBody := rawBody
	ct := strings.ToLower(r.Header.Get("Content-Type"))
	if len(rawBody) > 0 {
		if strings.Contains(ct, "application/json") {
			var m map[string]any
			if json.Unmarshal(rawBody, &m) == nil {
				if tok, ok := m["token"].(string); ok {
					if realTok, _, found := s.cfg.Vault.ResolveAny(tok); found {
						m["token"] = realTok
						revokedPlaceholders = append(revokedPlaceholders, tok)
						if encoded, encErr := json.Marshal(m); encErr == nil {
							rewrittenBody = encoded
						}
					}
				}
			}
		} else {
			if vals, parseErr := url.ParseQuery(string(rawBody)); parseErr == nil {
				changed := false
				for i, tok := range vals["token"] {
					if realTok, _, ok := s.cfg.Vault.ResolveAny(tok); ok {
						vals["token"][i] = realTok
						revokedPlaceholders = append(revokedPlaceholders, tok)
						changed = true
					}
				}
				if changed {
					rewrittenBody = []byte(vals.Encode())
				}
			}
		}
	}

	upURL := buildUpstreamURL(target, r.URL.Path, rewrittenQuery)
	upReq, err := http.NewRequestWithContext(r.Context(), r.Method, upURL, bytes.NewReader(rewrittenBody))
	if err != nil {
		http.Error(w, "failed to build revoke request", http.StatusInternalServerError)
		return
	}
	copyRequestHeaders(upReq.Header, r.Header, true)
	upReq.Host = upstreamHostHeader(target)
	upReq.ContentLength = int64(len(rewrittenBody))

	resp, err := s.oauthClient.Do(upReq)
	if err != nil {
		s.log.Printf("upstream OAuth /revoke failed: %v", err)
		http.Error(w, "upstream revoke failed", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	// Remove revoked placeholder(s) from the local vault once upstream responds.
	for _, ph := range revokedPlaceholders {
		if revErr := s.cfg.Vault.Revoke(ph); revErr != nil {
			s.log.Printf("warning: failed to remove revoked token from vault: %v", revErr)
		} else {
			s.log.Printf("revoked vaulted OAuth token via %s/revoke", target.host)
		}
	}

	respBody, err := readResponseBodyMaybeGzip(resp, maxOAuthBodyBytes)
	if err != nil {
		http.Error(w, "failed to read revoke response", http.StatusBadGateway)
		return
	}
	scrubbed := []byte(s.cfg.Vault.ScrubRealTokens(string(respBody)))
	writeSanitizedResponse(w, resp.StatusCode, resp.Header, scrubbed, s.cfg.Vault)
}

func (s *Server) handleAPIHostRequest(w http.ResponseWriter, r *http.Request, target connectTarget) {
	// Never permit a refresh token placeholder outside oauth2.googleapis.com.
	if requestHasRefreshPlaceholder(r) {
		s.log.Printf("blocked refresh_token placeholder on API host=%s path=%s", target.host, cleanPathStrict(r.URL.Path))
		http.Error(w, "refresh token cannot be sent to this host", http.StatusForbidden)
		return
	}

	// Check whether the client presented a vaulted access token placeholder in
	// Authorization: Bearer ... or ?access_token=...
	hasAccessPlaceholder := requestHasAccessPlaceholder(r)
	if hasAccessPlaceholder {
		if !s.cfg.Policy.AllowsTokenInjection(target.host, r.URL.Path, r.URL.RawPath) {
			s.log.Printf("SECURITY ALERT: blocked OAuth token injection on disallowed endpoint host=%s path=%q",
				target.host, r.URL.Path)
			http.Error(w, "OAuth token injection blocked by proxy allowlist", http.StatusForbidden)
			return
		}
	}

	s.forwardIntercepted(w, r, target, "", hasAccessPlaceholder)
}

func (s *Server) forwardIntercepted(w http.ResponseWriter, r *http.Request, target connectTarget, _ string, injectAccessToken bool) {
	transport := s.h2Transport
	if isUpgradeRequest(r) {
		transport = s.h1UpgradeTransport
	}

	rp := &httputil.ReverseProxy{
		Transport:     transport,
		FlushInterval: -1, // zero-buffering flush for SSE, gRPC streams, and WebChannel
		ErrorLog:      s.log,
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.Out.URL.Scheme = "https"
			pr.Out.URL.Host = upstreamDialHost(target)
			pr.Out.Host = upstreamHostHeader(target)

			if injectAccessToken {
				s.injectAccessTokenHeadersAndQuery(pr.Out)
			}
		},
		ModifyResponse: func(resp *http.Response) error {
			// Defense-in-depth: ensure no real vaulted token ever leaks in response headers.
			for k, vals := range resp.Header {
				for _, v := range vals {
					if s.cfg.Vault.ContainsRealToken(v) {
						s.log.Printf("FAIL-CLOSED: real token detected in response header %q from %s; blocking response", k, target.host)
						return errors.New("response header contained vaulted token")
					}
				}
			}
			return nil
		},
		ErrorHandler: func(rw http.ResponseWriter, _ *http.Request, err error) {
			if errors.Is(err, policy.ErrBlockedAddress) {
				http.Error(rw, "destination blocked by proxy egress policy", http.StatusForbidden)
				return
			}
			if errors.Is(err, context.Canceled) {
				return
			}
			s.log.Printf("upstream proxy error host=%s: %v", target.host, err)
			http.Error(rw, "upstream proxy error", http.StatusBadGateway)
		},
	}

	rp.ServeHTTP(w, r)
}

func (s *Server) injectAccessTokenHeadersAndQuery(out *http.Request) {
	// 1. Authorization: Bearer ya29.agyvault_<...>
	if authVals := out.Header.Values("Authorization"); len(authVals) > 0 {
		replaced := make([]string, len(authVals))
		changed := false
		for i, v := range authVals {
			if scheme, tok, ok := parseBearerHeader(v); ok && vault.IsAccessPlaceholder(tok) {
				if realTok, found := s.cfg.Vault.ResolveAccess(tok); found {
					replaced[i] = scheme + " " + realTok
					changed = true
					continue
				}
			}
			replaced[i] = v
		}
		if changed {
			out.Header.Del("Authorization")
			for _, v := range replaced {
				out.Header.Add("Authorization", v)
			}
		}
	}

	// 2. ?access_token=ya29.agyvault_<...> (used by WebChannel / WebSockets)
	if out.URL.RawQuery != "" && strings.Contains(out.URL.RawQuery, vault.AccessPlaceholderPrefix) {
		if q, err := url.ParseQuery(out.URL.RawQuery); err == nil {
			changed := false
			for i, tok := range q["access_token"] {
				if vault.IsAccessPlaceholder(tok) {
					if realTok, found := s.cfg.Vault.ResolveAccess(tok); found {
						q["access_token"][i] = realTok
						changed = true
					}
				}
			}
			if changed {
				out.URL.RawQuery = q.Encode()
			}
		}
	}
}

func (s *Server) handlePlainHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL == nil || !r.URL.IsAbs() || strings.ToLower(r.URL.Scheme) != "http" {
		http.Error(w, "this endpoint is an HTTP forward proxy", http.StatusBadRequest)
		return
	}

	host := r.URL.Hostname()
	port := r.URL.Port()
	if port == "" {
		port = "80"
	}
	normHost := policy.NormalizeHost(host)
	if normHost == "" || !s.cfg.Policy.IsPortAllowed(port) {
		s.log.Printf("blocked plain HTTP proxy request host=%q port=%q", normHost, port)
		http.Error(w, "forbidden by proxy policy", http.StatusForbidden)
		return
	}
	if !s.cfg.Policy.UnsafeAllowLoopbackForTesting && policy.IsBlockedHostname(normHost) {
		s.log.Printf("blocked plain HTTP proxy request to internal host=%q", normHost)
		http.Error(w, "forbidden by proxy policy", http.StatusForbidden)
		return
	}

	// Plaintext HTTP NEVER receives real vaulted tokens.
	rp := &httputil.ReverseProxy{
		Transport:     s.plainTransport,
		FlushInterval: -1,
		ErrorLog:      s.log,
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.Out.URL.Scheme = "http"
			pr.Out.URL.Host = net.JoinHostPort(normHost, port)
			pr.Out.Host = r.URL.Host
			pr.Out.Header.Del("Proxy-Connection")
			pr.Out.Header.Del("Proxy-Authorization")
		},
		ErrorHandler: func(rw http.ResponseWriter, _ *http.Request, err error) {
			if errors.Is(err, policy.ErrBlockedAddress) {
				http.Error(rw, "destination blocked by proxy egress policy", http.StatusForbidden)
				return
			}
			http.Error(rw, "upstream proxy error", http.StatusBadGateway)
		},
	}
	rp.ServeHTTP(w, r)
}

func (s *Server) rewriteOAuthRefreshInput(contentType string, rawBody []byte, rawQuery string) ([]byte, string, error) {
	rewrittenQuery := rawQuery
	if rawQuery != "" && strings.Contains(rawQuery, vault.RefreshPlaceholderPrefix) {
		q, err := url.ParseQuery(rawQuery)
		if err != nil {
			return nil, "", err
		}
		changed := false
		for i, rt := range q["refresh_token"] {
			if vault.IsRefreshPlaceholder(rt) {
				if realRT, ok := s.cfg.Vault.ResolveRefresh(rt); ok {
					q["refresh_token"][i] = realRT
					changed = true
				}
			}
		}
		if changed {
			rewrittenQuery = q.Encode()
		}
	}

	if len(rawBody) == 0 {
		return rawBody, rewrittenQuery, nil
	}

	ct := strings.ToLower(contentType)
	if strings.Contains(ct, "application/json") {
		if !bytes.Contains(rawBody, []byte(vault.RefreshPlaceholderPrefix)) {
			return rawBody, rewrittenQuery, nil
		}
		var m map[string]any
		if err := json.Unmarshal(rawBody, &m); err != nil {
			return nil, "", err
		}
		if rt, ok := m["refresh_token"].(string); ok && vault.IsRefreshPlaceholder(rt) {
			if realRT, found := s.cfg.Vault.ResolveRefresh(rt); found {
				m["refresh_token"] = realRT
				enc, err := json.Marshal(m)
				if err != nil {
					return nil, "", err
				}
				return enc, rewrittenQuery, nil
			}
		}
		return rawBody, rewrittenQuery, nil
	}

	// Default OAuth 2.0 request body: application/x-www-form-urlencoded.
	if !bytes.Contains(rawBody, []byte("agyvault_")) {
		return rawBody, rewrittenQuery, nil
	}
	vals, err := url.ParseQuery(string(rawBody))
	if err != nil {
		return nil, "", err
	}
	changed := false
	for i, rt := range vals["refresh_token"] {
		if vault.IsRefreshPlaceholder(rt) {
			if realRT, ok := s.cfg.Vault.ResolveRefresh(rt); ok {
				vals["refresh_token"][i] = realRT
				changed = true
			}
		}
	}
	if !changed {
		return rawBody, rewrittenQuery, nil
	}
	return []byte(vals.Encode()), rewrittenQuery, nil
}

func parseBearerHeader(val string) (scheme, token string, ok bool) {
	fields := strings.Fields(val)
	if len(fields) != 2 {
		return "", "", false
	}
	if !strings.EqualFold(fields[0], "bearer") {
		return "", "", false
	}
	return fields[0], fields[1], true
}

func requestHasAccessPlaceholder(r *http.Request) bool {
	for _, v := range r.Header.Values("Authorization") {
		if _, tok, ok := parseBearerHeader(v); ok && vault.IsAccessPlaceholder(tok) {
			return true
		}
	}
	if r.URL != nil && strings.Contains(r.URL.RawQuery, vault.AccessPlaceholderPrefix) {
		if q, err := url.ParseQuery(r.URL.RawQuery); err == nil {
			for _, tok := range q["access_token"] {
				if vault.IsAccessPlaceholder(tok) {
					return true
				}
			}
		}
	}
	return false
}

func requestHasRefreshPlaceholder(r *http.Request) bool {
	for _, vals := range r.Header {
		for _, v := range vals {
			if strings.Contains(v, vault.RefreshPlaceholderPrefix) {
				return true
			}
		}
	}
	if r.URL != nil && strings.Contains(r.URL.RawQuery, vault.RefreshPlaceholderPrefix) {
		return true
	}
	if r.URL != nil && strings.Contains(strings.ToLower(r.URL.RawQuery), "1%2f%2fagyvault_") {
		return true
	}
	return false
}

func requestHasAnyPlaceholder(r *http.Request) bool {
	if requestHasAccessPlaceholder(r) || requestHasRefreshPlaceholder(r) {
		return true
	}
	for _, vals := range r.Header {
		for _, v := range vals {
			if strings.Contains(v, vault.AccessPlaceholderPrefix) || strings.Contains(v, vault.RefreshPlaceholderPrefix) {
				return true
			}
		}
	}
	if r.URL != nil {
		if strings.Contains(r.URL.RawQuery, vault.AccessPlaceholderPrefix) ||
			strings.Contains(r.URL.RawQuery, vault.RefreshPlaceholderPrefix) ||
			strings.Contains(strings.ToLower(r.URL.RawQuery), "1%2f%2fagyvault_") {
			return true
		}
	}
	return false
}

func isUpgradeRequest(r *http.Request) bool {
	for _, v := range r.Header.Values("Connection") {
		for _, tok := range strings.Split(v, ",") {
			if strings.EqualFold(strings.TrimSpace(tok), "upgrade") {
				return r.Header.Get("Upgrade") != ""
			}
		}
	}
	return false
}

func cleanPathStrict(p string) string {
	if p == "" {
		return "/"
	}
	if !strings.HasPrefix(p, "/") {
		p = "/" + p
	}
	return path.Clean(p)
}

func hasRawTraversal(reqPath, rawPath string) bool {
	for _, s := range []string{reqPath, rawPath} {
		if s == "" {
			continue
		}
		lower := strings.ToLower(s)
		if strings.Contains(lower, "%2e") || strings.Contains(lower, "%2f") || strings.Contains(lower, "%5c") || strings.Contains(lower, "\\") {
			return true
		}
		for _, seg := range strings.Split(s, "/") {
			if seg == ".." {
				return true
			}
		}
	}
	return false
}

func upstreamHostHeader(target connectTarget) string {
	if target.port == "" || target.port == "443" {
		return target.host
	}
	return net.JoinHostPort(target.host, target.port)
}

func upstreamDialHost(target connectTarget) string {
	if target.port == "" {
		return net.JoinHostPort(target.host, "443")
	}
	return net.JoinHostPort(target.host, target.port)
}

func buildUpstreamURL(target connectTarget, reqPath, rawQuery string) string {
	if !strings.HasPrefix(reqPath, "/") {
		reqPath = "/" + reqPath
	}
	u := &url.URL{
		Scheme:   "https",
		Host:     upstreamDialHost(target),
		Path:     reqPath,
		RawQuery: rawQuery,
	}
	return u.String()
}

func readLimitedBody(r io.Reader, limit int64) ([]byte, error) {
	if r == nil {
		return nil, nil
	}
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("body exceeded %d bytes", limit)
	}
	return data, nil
}

func readResponseBodyMaybeGzip(resp *http.Response, limit int64) ([]byte, error) {
	var reader io.Reader = resp.Body
	if strings.EqualFold(strings.TrimSpace(resp.Header.Get("Content-Encoding")), "gzip") {
		gz, err := gzip.NewReader(resp.Body)
		if err != nil {
			return nil, fmt.Errorf("gunzip upstream response: %w", err)
		}
		defer gz.Close()
		reader = gz
	}
	return readLimitedBody(reader, limit)
}

var hopByHopHeaders = map[string]bool{
	"Connection":          true,
	"Keep-Alive":          true,
	"Proxy-Authenticate":  true,
	"Proxy-Authorization": true,
	"Proxy-Connection":    true,
	"Te":                  true,
	"Trailer":             true,
	"Transfer-Encoding":   true,
	"Upgrade":             true,
}

func copyRequestHeaders(dst, src http.Header, stripAcceptEncoding bool) {
	for k, vals := range src {
		canon := http.CanonicalHeaderKey(k)
		if hopByHopHeaders[canon] || canon == "Host" || canon == "Content-Length" {
			continue
		}
		if stripAcceptEncoding && canon == "Accept-Encoding" {
			continue
		}
		for _, v := range vals {
			dst.Add(canon, v)
		}
	}
}

func writeSanitizedResponse(w http.ResponseWriter, statusCode int, srcHdr http.Header, body []byte, store *vault.Store) {
	dst := w.Header()
	for k, vals := range srcHdr {
		canon := http.CanonicalHeaderKey(k)
		if hopByHopHeaders[canon] || canon == "Content-Length" || canon == "Content-Encoding" {
			continue
		}
		for _, v := range vals {
			dst.Add(canon, store.ScrubRealTokens(v))
		}
	}
	dst.Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(statusCode)
	_, _ = w.Write(body)
}

func writeVaultFailClosedError(w http.ResponseWriter, msg string) {
	body, _ := json.Marshal(map[string]string{
		"error":             "token_vault_error",
		"error_description": msg,
	})
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(http.StatusBadGateway)
	_, _ = w.Write(body)
}

func spliceConns(a, b net.Conn) {
	defer a.Close()
	defer b.Close()

	done := make(chan struct{}, 2)
	copyHalf := func(dst, src net.Conn) {
		_, _ = io.Copy(dst, src)
		closeWrite(dst)
		done <- struct{}{}
	}
	go copyHalf(b, a)
	go copyHalf(a, b)
	<-done
	<-done
}

func closeWrite(c net.Conn) {
	type halfCloser interface {
		CloseWrite() error
	}
	if hc, ok := c.(halfCloser); ok {
		_ = hc.CloseWrite()
		return
	}
	if pc, ok := c.(*prefixedConn); ok {
		closeWrite(pc.Conn)
	}
}

type prefixedConn struct {
	net.Conn
	r io.Reader
}

func wrapPrefixedConn(c net.Conn, rw *bufio.ReadWriter) net.Conn {
	if rw == nil || rw.Reader.Buffered() == 0 {
		return c
	}
	buffered := make([]byte, rw.Reader.Buffered())
	n, _ := io.ReadFull(rw.Reader, buffered)
	return &prefixedConn{
		Conn: c,
		r:    io.MultiReader(bytes.NewReader(buffered[:n]), c),
	}
}

func (p *prefixedConn) Read(b []byte) (int, error) {
	return p.r.Read(b)
}

type taggedConn struct {
	net.Conn
	target connectTarget
}

type chanListener struct {
	ch     chan net.Conn
	closed chan struct{}
	once   sync.Once
}

func newChanListener() *chanListener {
	return &chanListener{
		ch:     make(chan net.Conn, 64),
		closed: make(chan struct{}),
	}
}

func (l *chanListener) Enqueue(c net.Conn) error {
	select {
	case <-l.closed:
		return net.ErrClosed
	case l.ch <- c:
		return nil
	}
}

func (l *chanListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.ch:
		return c, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *chanListener) Close() error {
	l.once.Do(func() {
		close(l.closed)
	})
	return nil
}

func (l *chanListener) Addr() net.Addr {
	return &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0}
}
