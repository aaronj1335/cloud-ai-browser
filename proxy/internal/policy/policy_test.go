package policy

import (
	"net/netip"
	"testing"
)

func TestDefaultPolicyAllowsAntigravityAndBlocksGCP(t *testing.T) {
	eng, err := New("", "")
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	allowed := []struct {
		host string
		path string
	}{
		{"cloudcode-pa.googleapis.com", "/v1internal:streamGenerateContent"},
		{"daily-cloudcode-pa.googleapis.com", "/v1internal:loadCodeAssist"},
		{"aicode.googleapis.com", "/v1/sessions"},
		{"jetski-webchannel.googleapis.com", "/channel/bind"},
		{"antigravity.google", "/api/status"},
		{"relay.antigravity.google", "/v1/connect"},
		{"antigravity.google.com", "/$rpc/devtools_jetski_boq_api_proto.ApiService/ListInstances"},
		{"www.googleapis.com", "/oauth2/v1/userinfo"},
		{"www.googleapis.com", "/oauth2/v2/userinfo"},
		{"www.googleapis.com", "/oauth2/v3/userinfo"},
		{"openidconnect.googleapis.com", "/v1/userinfo"},
	}
	for _, tc := range allowed {
		if !eng.ShouldIntercept(tc.host) {
			t.Errorf("expected ShouldIntercept(%q) == true", tc.host)
		}
		if !eng.AllowsTokenInjection(tc.host, tc.path, "") {
			t.Errorf("expected AllowsTokenInjection(%q, %q) == true", tc.host, tc.path)
		}
	}

	blockedInjection := []struct {
		host    string
		path    string
		rawPath string
	}{
		// GCP management APIs must NEVER be intercepted or injected.
		{"compute.googleapis.com", "/compute/v1/projects/p/zones", ""},
		{"storage.googleapis.com", "/storage/v1/b", ""},
		{"secretmanager.googleapis.com", "/v1/projects/p/secrets", ""},
		{"iam.googleapis.com", "/v1/projects/p/serviceAccounts", ""},
		{"cloudresourcemanager.googleapis.com", "/v1/projects", ""},
		// Shared www.googleapis.com must block non-userinfo paths & traversals.
		{"www.googleapis.com", "/storage/v1/b", ""},
		{"www.googleapis.com", "/compute/v1/projects", ""},
		{"www.googleapis.com", "/drive/v3/files", ""},
		{"www.googleapis.com", "/oauth2/v1/userinfo/../../../storage/v1/b", ""},
		{"www.googleapis.com", "/oauth2/v1/userinfo", "/oauth2/v1/userinfo/%2e%2e/%2e%2e/storage/v1/b"},
		// oauth2.googleapis.com /tokeninfo must not receive token injection.
		{"oauth2.googleapis.com", "/tokeninfo", ""},
		// Arbitrary external sites must never receive tokens.
		{"evil.example.com", "/steal", ""},
		{"accounts.google.com", "/o/oauth2/v2/auth", ""},
	}
	for _, tc := range blockedInjection {
		if eng.AllowsTokenInjection(tc.host, tc.path, tc.rawPath) {
			t.Errorf("expected AllowsTokenInjection(%q, %q, %q) == false", tc.host, tc.path, tc.rawPath)
		}
	}
}

func TestParseExtraRulesValidation(t *testing.T) {
	if _, err := New("businessaicode.googleapis.com,*.rep.googleapis.com/v1", "8443"); err != nil {
		t.Fatalf("expected valid extra rules to succeed: %v", err)
	}

	invalidHosts := []string{
		"*",
		"googleapis.com",
		"*.googleapis.com",
		"google.com",
		"*.google.com",
		"metadata.google.internal",
		"localhost",
		"bad host.com",
	}
	for _, h := range invalidHosts {
		if _, err := New(h, ""); err == nil {
			t.Errorf("expected invalid extra host %q to be rejected", h)
		}
	}

	invalidPorts := []string{"22", "53", "25", "5901", "6080", "20-25", "notaport"}
	for _, p := range invalidPorts {
		if _, err := New("", p); err == nil {
			t.Errorf("expected forbidden/invalid port %q to be rejected", p)
		}
	}
}

func TestIsBlockedIPAndHostname(t *testing.T) {
	blockedIPs := []string{
		"127.0.0.1",
		"127.0.0.53",
		"169.254.169.254",
		"169.254.0.1",
		"10.0.0.1",
		"172.16.0.1",
		"192.168.1.1",
		"100.64.0.1",
		"0.0.0.0",
		"224.0.0.1",
		"::1",
		"::",
		"fe80::1",
		"fd20:ce::254",
		"fc00::1",
		"::ffff:169.254.169.254",
		"::ffff:127.0.0.1",
		"::ffff:10.0.0.5",
		"64:ff9b::169.254.169.254",
	}
	for _, s := range blockedIPs {
		addr := netip.MustParseAddr(s)
		if !IsBlockedIP(addr) {
			t.Errorf("expected IsBlockedIP(%s) == true", s)
		}
	}

	publicIPs := []string{
		"8.8.8.8",
		"1.1.1.1",
		"142.250.189.206",
		"2606:4700:4700::1111",
	}
	for _, s := range publicIPs {
		addr := netip.MustParseAddr(s)
		if IsBlockedIP(addr) {
			t.Errorf("expected IsBlockedIP(%s) == false", s)
		}
	}

	for _, h := range []string{"localhost", "foo.localhost", "metadata", "metadata.google.internal", "db.internal"} {
		if !IsBlockedHostname(h) {
			t.Errorf("expected IsBlockedHostname(%q) == true", h)
		}
	}
}
