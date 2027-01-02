// Package policy enforces strict allowlists for TLS interception, OAuth token
// injection, outbound TCP ports, and SSRF/private-IP blocking.
package policy

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"path"
	"strconv"
	"strings"
	"time"
)

// ErrBlockedAddress indicates a connection attempt to a disallowed IP, host, or port.
var ErrBlockedAddress = errors.New("destination blocked by proxy egress policy")

// Rule defines an allowlisted host (exact or wildcard *.example.com) and an
// optional list of allowed path prefixes (empty means all paths on that host).
type Rule struct {
	HostPattern  string
	PathPrefixes []string
	IsOAuthHost  bool
}

type portRange struct {
	start int
	end   int
}

// Engine evaluates interception, token-injection, and safe-dial policies.
type Engine struct {
	rules        []Rule
	allowedPorts []portRange

	// UnsafeAllowLoopbackForTesting disables private/loopback IP blocking and
	// extra port checks ONLY inside unit/integration tests.
	UnsafeAllowLoopbackForTesting bool
}

// DefaultRules returns the tightly scoped list of Google OAuth and Antigravity
// endpoints allowed to receive vaulted OAuth tokens.
//
// Crucially, broad GCP control-plane APIs (compute.googleapis.com,
// storage.googleapis.com, secretmanager.googleapis.com, iam.googleapis.com,
// etc.) are NEVER included, neutralizing the blast radius of Google's
// cloud-platform OAuth scope. Shared endpoints like www.googleapis.com are
// strictly path-restricted to read-only OAuth userinfo endpoints.
func DefaultRules() []Rule {
	return []Rule{
		{
			HostPattern:  "oauth2.googleapis.com",
			PathPrefixes: []string{"/token", "/o/oauth2/token", "/revoke"},
			IsOAuthHost:  true,
		},
		{HostPattern: "cloudcode-pa.googleapis.com"},
		{HostPattern: "daily-cloudcode-pa.googleapis.com"},
		{HostPattern: "aicode.googleapis.com"},
		{HostPattern: "jetski-webchannel.googleapis.com"},
		{HostPattern: "antigravity.google"},
		{HostPattern: "*.antigravity.google"},
		{HostPattern: "antigravity.google.com"},
		{HostPattern: "*.antigravity.google.com"},
		{HostPattern: "antigravity-unleash.goog"},
		{
			HostPattern: "www.googleapis.com",
			PathPrefixes: []string{
				"/oauth2/v1/userinfo",
				"/oauth2/v2/userinfo",
				"/oauth2/v3/userinfo",
			},
		},
		{
			HostPattern:  "openidconnect.googleapis.com",
			PathPrefixes: []string{"/v1/userinfo"},
		},
	}
}

// New constructs a policy Engine using DefaultRules plus optional extra host
// allowlist entries (comma-separated "host" or "host/path/prefix") and optional
// extra egress TCP ports (comma-separated "8443" or "8000-8080").
func New(extraHostsCSV, extraPortsCSV string) (*Engine, error) {
	rules := DefaultRules()
	if strings.TrimSpace(extraHostsCSV) != "" {
		extra, err := ParseExtraRules(extraHostsCSV)
		if err != nil {
			return nil, err
		}
		rules = append(rules, extra...)
	}

	ports := []portRange{
		{start: 80, end: 80},
		{start: 443, end: 443},
	}
	if strings.TrimSpace(extraPortsCSV) != "" {
		extraPorts, err := ParsePortRanges(extraPortsCSV)
		if err != nil {
			return nil, err
		}
		ports = append(ports, extraPorts...)
	}

	return &Engine{
		rules:        rules,
		allowedPorts: ports,
	}, nil
}

// NewWithRules builds an Engine with explicit rules (primarily for testing).
func NewWithRules(rules []Rule, allowedPorts []int) *Engine {
	prs := make([]portRange, 0, len(allowedPorts))
	for _, p := range allowedPorts {
		prs = append(prs, portRange{start: p, end: p})
	}
	return &Engine{
		rules:        rules,
		allowedPorts: prs,
	}
}

// ParseExtraRules parses comma-separated "host" or "host/path" allowlist entries
// while refusing overly broad wildcards (e.g. "*", "*.googleapis.com", "*.google.com").
func ParseExtraRules(csv string) ([]Rule, error) {
	var rules []Rule
	for _, raw := range strings.Split(csv, ",") {
		entry := strings.TrimSpace(raw)
		if entry == "" {
			continue
		}
		entry = strings.TrimPrefix(entry, "https://")
		entry = strings.TrimPrefix(entry, "http://")

		hostPart := entry
		var pathPrefix string
		if idx := strings.IndexByte(entry, '/'); idx >= 0 {
			hostPart = entry[:idx]
			pathPrefix = path.Clean(entry[idx:])
		}
		hostPart = strings.ToLower(strings.TrimSuffix(strings.TrimSpace(hostPart), "."))
		if err := validateHostPattern(hostPart); err != nil {
			return nil, fmt.Errorf("invalid extra allowed host %q: %w", raw, err)
		}

		r := Rule{HostPattern: hostPart}
		if pathPrefix != "" && pathPrefix != "/" {
			r.PathPrefixes = []string{pathPrefix}
		}
		rules = append(rules, r)
	}
	return rules, nil
}

func validateHostPattern(pattern string) error {
	if pattern == "" || pattern == "*" {
		return errors.New("wildcard '*' is not permitted")
	}
	if strings.ContainsAny(pattern, " \t\r\n:@?\\") {
		return errors.New("contains disallowed characters")
	}
	// Refuse overly broad multi-service Google wildcards that would expose GCP APIs.
	switch pattern {
	case "googleapis.com", "*.googleapis.com", "google.com", "*.google.com":
		return errors.New("broad googleapis.com / google.com wildcards are forbidden; allowlist specific hostnames")
	}
	bare := strings.TrimPrefix(pattern, "*.")
	if strings.Contains(bare, "*") {
		return errors.New("wildcards are only supported as a leading '*.' prefix")
	}
	if !strings.Contains(bare, ".") {
		return errors.New("must be a fully qualified domain name")
	}
	if IsBlockedHostname(bare) {
		return errors.New("internal or metadata hostname is not permitted")
	}
	for _, label := range strings.Split(bare, ".") {
		if label == "" || label[0] == '-' || label[len(label)-1] == '-' {
			return errors.New("invalid DNS label")
		}
		for i := 0; i < len(label); i++ {
			c := label[i]
			if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') {
				return errors.New("invalid character in DNS label")
			}
		}
	}
	return nil
}

var forbiddenEgressPorts = map[int]bool{
	22:   true, // SSH
	25:   true, // SMTP
	53:   true, // Raw DNS
	465:  true, // SMTPS
	587:  true, // SMTP submission
	5901: true, // On-demand VNC
	6080: true, // Legacy noVNC
}

// ParsePortRanges parses comma-separated ports or ranges ("8443,8000-8080")
// while refusing security-sensitive ports (SSH, SMTP, DNS, VNC).
func ParsePortRanges(csv string) ([]portRange, error) {
	var ranges []portRange
	for _, raw := range strings.Split(csv, ",") {
		item := strings.TrimSpace(raw)
		if item == "" {
			continue
		}
		parts := strings.Split(item, "-")
		if len(parts) > 2 {
			return nil, fmt.Errorf("invalid port range %q", raw)
		}
		start, err := strconv.Atoi(strings.TrimSpace(parts[0]))
		if err != nil || start < 1 || start > 65535 {
			return nil, fmt.Errorf("invalid port %q", raw)
		}
		end := start
		if len(parts) == 2 {
			end, err = strconv.Atoi(strings.TrimSpace(parts[1]))
			if err != nil || end < start || end > 65535 {
				return nil, fmt.Errorf("invalid port range %q", raw)
			}
		}
		for forbidden := range forbiddenEgressPorts {
			if forbidden >= start && forbidden <= end {
				return nil, fmt.Errorf("port range %q overlaps forbidden port %d", raw, forbidden)
			}
		}
		ranges = append(ranges, portRange{start: start, end: end})
	}
	return ranges, nil
}

// NormalizeHost lowercases a hostname, strips optional port and trailing dot.
func NormalizeHost(hostport string) string {
	h := strings.TrimSpace(hostport)
	if parsedHost, _, err := net.SplitHostPort(h); err == nil {
		h = parsedHost
	}
	h = strings.TrimPrefix(h, "[")
	h = strings.TrimSuffix(h, "]")
	return strings.ToLower(strings.TrimSuffix(h, "."))
}

// ShouldIntercept reports whether TLS connections to host should be selectively
// terminated for OAuth vaulting or token injection. All other hosts use raw TCP
// CONNECT passthrough.
func (e *Engine) ShouldIntercept(host string) bool {
	norm := NormalizeHost(host)
	for _, r := range e.rules {
		if matchHost(r.HostPattern, norm) {
			return true
		}
	}
	return false
}

// IsOAuthHost reports whether host is the Google OAuth token endpoint host.
func (e *Engine) IsOAuthHost(host string) bool {
	norm := NormalizeHost(host)
	for _, r := range e.rules {
		if r.IsOAuthHost && matchHost(r.HostPattern, norm) {
			return true
		}
	}
	return false
}

// AllowsTokenInjection reports whether a request to (host, reqPath, rawPath) is
// allowed to have a vaulted placeholder token swapped for the real OAuth token.
func (e *Engine) AllowsTokenInjection(host, reqPath, rawPath string) bool {
	if hasPathTraversal(reqPath) || hasPathTraversal(rawPath) {
		return false
	}
	cleaned := cleanURLPath(reqPath)
	norm := NormalizeHost(host)

	for _, r := range e.rules {
		if !matchHost(r.HostPattern, norm) {
			continue
		}
		if len(r.PathPrefixes) == 0 {
			return true
		}
		for _, prefix := range r.PathPrefixes {
			if matchPathPrefix(cleaned, prefix) {
				return true
			}
		}
	}
	return false
}

// IsPortAllowed checks whether an outbound TCP port is allowed for proxy egress.
func (e *Engine) IsPortAllowed(portStr string) bool {
	if e.UnsafeAllowLoopbackForTesting {
		p, err := strconv.Atoi(portStr)
		return err == nil && p >= 1 && p <= 65535
	}
	p, err := strconv.Atoi(portStr)
	if err != nil || p < 1 || p > 65535 {
		return false
	}
	if forbiddenEgressPorts[p] {
		return false
	}
	for _, pr := range e.allowedPorts {
		if p >= pr.start && p <= pr.end {
			return true
		}
	}
	return false
}

func matchHost(pattern, host string) bool {
	if host == "" {
		return false
	}
	if strings.HasPrefix(pattern, "*.") {
		suffix := pattern[1:] // ".example.com"
		return strings.HasSuffix(host, suffix) && len(host) > len(suffix)
	}
	return host == pattern
}

func cleanURLPath(p string) string {
	if p == "" {
		return "/"
	}
	if !strings.HasPrefix(p, "/") {
		p = "/" + p
	}
	return path.Clean(p)
}

func hasPathTraversal(raw string) bool {
	if raw == "" {
		return false
	}
	lower := strings.ToLower(raw)
	// Reject raw dot-segments and percent-encoded dots/slashes/backslashes so
	// upstream normalization cannot diverge from our allowlist check.
	if strings.Contains(lower, "%2e") || strings.Contains(lower, "%2f") || strings.Contains(lower, "%5c") || strings.Contains(lower, "\\") {
		return true
	}
	for _, seg := range strings.Split(raw, "/") {
		if seg == ".." {
			return true
		}
	}
	return false
}

func matchPathPrefix(cleanedPath, prefix string) bool {
	normPrefix := cleanURLPath(prefix)
	if cleanedPath == normPrefix {
		return true
	}
	if strings.HasSuffix(normPrefix, "/") {
		return strings.HasPrefix(cleanedPath, normPrefix)
	}
	return strings.HasPrefix(cleanedPath, normPrefix+"/")
}

var extraBlockedPrefixes = mustParsePrefixes([]string{
	"0.0.0.0/8",
	"10.0.0.0/8",
	"100.64.0.0/10",
	"127.0.0.0/8",
	"169.254.0.0/16",
	"172.16.0.0/12",
	"192.0.0.0/24",
	"192.0.2.0/24",
	"192.168.0.0/16",
	"198.18.0.0/15",
	"198.51.100.0/24",
	"203.0.113.0/24",
	"224.0.0.0/4",
	"240.0.0.0/4",
	"::/128",
	"::1/128",
	"64:ff9b::/96",
	"100::/64",
	"fc00::/7",
	"fd20:ce::/32",
	"fe80::/10",
	"ff00::/8",
})

func mustParsePrefixes(cidrs []string) []netip.Prefix {
	out := make([]netip.Prefix, 0, len(cidrs))
	for _, c := range cidrs {
		out = append(out, netip.MustParsePrefix(c))
	}
	return out
}

// IsBlockedIP reports whether addr belongs to loopback, link-local, metadata,
// RFC 1918, CGNAT, multicast, reserved, or IPv4-mapped private ranges.
func IsBlockedIP(addr netip.Addr) bool {
	if !addr.IsValid() {
		return true
	}
	// Normalize IPv4-mapped IPv6 (e.g. ::ffff:169.254.169.254) before checking.
	addr = addr.Unmap()
	if addr.IsLoopback() ||
		addr.IsPrivate() ||
		addr.IsLinkLocalUnicast() ||
		addr.IsLinkLocalMulticast() ||
		addr.IsInterfaceLocalMulticast() ||
		addr.IsMulticast() ||
		addr.IsUnspecified() {
		return true
	}
	for _, pfx := range extraBlockedPrefixes {
		if pfx.Contains(addr) {
			return true
		}
	}
	return false
}

// IsBlockedHostname reports whether host is a local or GCP internal metadata name.
func IsBlockedHostname(host string) bool {
	norm := NormalizeHost(host)
	if norm == "" {
		return true
	}
	if norm == "localhost" ||
		norm == "metadata" ||
		norm == "metadata.google.internal" ||
		strings.HasSuffix(norm, ".localhost") ||
		strings.HasSuffix(norm, ".internal") ||
		strings.HasSuffix(norm, ".local") {
		return true
	}
	return false
}

// SafeDialer validates destination hostnames, ports, and resolved IPs before
// dialing the validated IP literal directly (eliminating DNS-rebinding TOCTOU).
type SafeDialer struct {
	Policy   *Engine
	Dialer   *net.Dialer
	Resolver *net.Resolver
}

// NewSafeDialer returns a SafeDialer backed by pol.
func NewSafeDialer(pol *Engine) *SafeDialer {
	return &SafeDialer{
		Policy: pol,
		Dialer: &net.Dialer{
			Timeout:   15 * time.Second,
			KeepAlive: 30 * time.Second,
		},
		Resolver: net.DefaultResolver,
	}
}

// DialContext validates the destination and connects directly to a verified IP.
func (d *SafeDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, fmt.Errorf("%w: invalid address %q", ErrBlockedAddress, address)
	}
	if !d.Policy.IsPortAllowed(port) {
		return nil, fmt.Errorf("%w: port %s not allowed", ErrBlockedAddress, port)
	}

	if d.Policy.UnsafeAllowLoopbackForTesting {
		return d.Dialer.DialContext(ctx, network, address)
	}

	// Reject raw IP literals in blocked ranges.
	if addr, err := netip.ParseAddr(strings.TrimPrefix(strings.TrimSuffix(host, "]"), "[")); err == nil {
		if IsBlockedIP(addr) {
			return nil, fmt.Errorf("%w: IP %s is blocked", ErrBlockedAddress, addr)
		}
		return d.Dialer.DialContext(ctx, network, net.JoinHostPort(addr.Unmap().String(), port))
	}

	if IsBlockedHostname(host) {
		return nil, fmt.Errorf("%w: host %q is blocked", ErrBlockedAddress, host)
	}

	resolver := d.Resolver
	if resolver == nil {
		resolver = net.DefaultResolver
	}
	ips, err := resolver.LookupNetIP(ctx, "ip", host)
	if err != nil {
		return nil, err
	}
	if len(ips) == 0 {
		return nil, fmt.Errorf("no IP addresses resolved for %q", host)
	}

	// Refuse the entire lookup if ANY resolved record points to a private/link-local/loopback IP
	// (defense-in-depth alongside dnsmasq's stop-dns-rebind).
	validated := make([]netip.Addr, 0, len(ips))
	for _, ip := range ips {
		if IsBlockedIP(ip) {
			return nil, fmt.Errorf("%w: %q resolved to blocked IP %s", ErrBlockedAddress, host, ip)
		}
		validated = append(validated, ip.Unmap())
	}

	// Dial validated IP literals directly to prevent DNS-rebinding TOCTOU.
	var lastErr error
	for _, ip := range validated {
		conn, dialErr := d.Dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
		if dialErr == nil {
			return conn, nil
		}
		lastErr = dialErr
	}
	return nil, lastErr
}
