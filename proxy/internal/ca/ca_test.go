package ca

import (
	"crypto/x509"
	"os"
	"path/filepath"
	"testing"
)

func TestLoadOrCreateAndLeafVerification(t *testing.T) {
	dir := t.TempDir()

	auth1, err := LoadOrCreate(dir)
	if err != nil {
		t.Fatalf("LoadOrCreate initial: %v", err)
	}

	// Verify key permissions are strictly 0600.
	info, err := os.Stat(filepath.Join(dir, "ca-key.pem"))
	if err != nil {
		t.Fatalf("stat ca-key.pem: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected ca-key.pem mode 0600, got %04o", perm)
	}

	// Reload from disk and verify same serial number / root cert.
	auth2, err := LoadOrCreate(dir)
	if err != nil {
		t.Fatalf("LoadOrCreate reload: %v", err)
	}
	if auth1.RootCert().SerialNumber.Cmp(auth2.RootCert().SerialNumber) != 0 {
		t.Fatalf("reloaded CA serial mismatch")
	}

	// Mint leaf certificate and verify against root CA pool.
	leaf, err := auth2.LeafForHost("daily-cloudcode-pa.googleapis.com")
	if err != nil {
		t.Fatalf("LeafForHost: %v", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(auth2.CertPEM()) {
		t.Fatalf("failed to parse root CA PEM")
	}
	if _, err := leaf.Leaf.Verify(x509.VerifyOptions{
		DNSName: "daily-cloudcode-pa.googleapis.com",
		Roots:   pool,
		KeyUsages: []x509.ExtKeyUsage{
			x509.ExtKeyUsageServerAuth,
		},
	}); err != nil {
		t.Fatalf("leaf cert verification failed: %v", err)
	}

	// Second call hits cache and returns same certificate pointer.
	leafCached, err := auth2.LeafForHost("DAILY-CLOUDCODE-PA.GOOGLEAPIS.COM.")
	if err != nil {
		t.Fatalf("LeafForHost cached: %v", err)
	}
	if leafCached != leaf {
		t.Fatalf("expected cached leaf certificate to be reused")
	}
}

func TestRefusesSymlinkVaultDir(t *testing.T) {
	base := t.TempDir()
	realDir := filepath.Join(base, "real")
	if err := os.MkdirAll(realDir, 0o700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(base, "link")
	if err := os.Symlink(realDir, link); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadOrCreate(link); err == nil {
		t.Fatalf("expected error when vault dir is a symlink")
	}
}
