package vault

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestVaultPersistenceAndScrubbing(t *testing.T) {
	dir := t.TempDir()
	storePath := filepath.Join(dir, "tokens.json")

	s, err := Open(storePath)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}

	a1, r1, err := s.VaultTokens("ya29.REAL_ACCESS_1", "1//REAL_REFRESH_1")
	if err != nil {
		t.Fatalf("VaultTokens: %v", err)
	}
	if !strings.HasPrefix(a1, AccessPlaceholderPrefix) {
		t.Fatalf("unexpected access placeholder: %q", a1)
	}
	if !strings.HasPrefix(r1, RefreshPlaceholderPrefix) {
		t.Fatalf("unexpected refresh placeholder: %q", r1)
	}
	if strings.Contains(a1, "REAL_ACCESS") || strings.Contains(r1, "REAL_REFRESH") {
		t.Fatalf("placeholder leaked real token material")
	}

	// File permissions must be 0600.
	info, err := os.Stat(storePath)
	if err != nil {
		t.Fatalf("stat tokens.json: %v", err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 permissions, got %04o", info.Mode().Perm())
	}

	// Same refresh token reuses the same placeholder.
	a2, r2, err := s.VaultTokens("ya29.REAL_ACCESS_2", "1//REAL_REFRESH_1")
	if err != nil {
		t.Fatalf("VaultTokens second: %v", err)
	}
	if r2 != r1 {
		t.Fatalf("expected refresh placeholder reuse, got %q != %q", r2, r1)
	}
	if a2 == a1 {
		t.Fatalf("expected distinct placeholder for new access token")
	}

	// Reload from disk and verify both access tokens + refresh token resolve.
	reloaded, err := Open(storePath)
	if err != nil {
		t.Fatalf("Open reload: %v", err)
	}
	if got, ok := reloaded.ResolveAccess(a1); !ok || got != "ya29.REAL_ACCESS_1" {
		t.Fatalf("ResolveAccess(a1) = %q, %v", got, ok)
	}
	if got, ok := reloaded.ResolveAccess(a2); !ok || got != "ya29.REAL_ACCESS_2" {
		t.Fatalf("ResolveAccess(a2) = %q, %v", got, ok)
	}
	if got, ok := reloaded.ResolveRefresh(r1); !ok || got != "1//REAL_REFRESH_1" {
		t.Fatalf("ResolveRefresh(r1) = %q, %v", got, ok)
	}

	// Scrubbing redacts real tokens completely.
	msg := "leak: ya29.REAL_ACCESS_2 and 1//REAL_REFRESH_1"
	if !reloaded.ContainsRealToken(msg) {
		t.Fatalf("ContainsRealToken should detect real tokens")
	}
	scrubbed := reloaded.ScrubRealTokens(msg)
	if reloaded.ContainsRealToken(scrubbed) {
		t.Fatalf("ScrubRealTokens left real token behind: %q", scrubbed)
	}

	// Revocation removes token from memory and disk.
	if err := reloaded.Revoke(r1); err != nil {
		t.Fatalf("Revoke: %v", err)
	}
	if _, ok := reloaded.ResolveRefresh(r1); ok {
		t.Fatalf("expected revoked refresh token to be removed")
	}
	reloaded2, err := Open(storePath)
	if err != nil {
		t.Fatalf("Open after revoke: %v", err)
	}
	if _, ok := reloaded2.ResolveRefresh(r1); ok {
		t.Fatalf("revoked refresh token persisted on disk")
	}
}

func TestVaultBoundedRetention(t *testing.T) {
	dir := t.TempDir()
	s, err := Open(filepath.Join(dir, "tokens.json"))
	if err != nil {
		t.Fatalf("Open: %v", err)
	}

	for i := 0; i < maxAccessTokens+10; i++ {
		if _, _, err := s.VaultTokens("ya29.tok-"+string(rune('A'+i%26))+"-"+filepath.Base(t.TempDir()), ""); err != nil {
			t.Fatalf("VaultTokens[%d]: %v", i, err)
		}
	}
	accessCnt, _ := s.Stats()
	if accessCnt != maxAccessTokens {
		t.Fatalf("expected access count capped at %d, got %d", maxAccessTokens, accessCnt)
	}
}
