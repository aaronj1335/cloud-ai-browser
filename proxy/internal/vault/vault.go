// Package vault stores real Google OAuth access and refresh tokens strictly
// inside the privileged agy-vault UID boundary and issues opaque placeholder
// tokens to the untrusted sandbox UID.
package vault

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	// AccessPlaceholderPrefix mimics Google's ya29. prefix so clients that
	// validate token shapes accept the placeholder seamlessly.
	AccessPlaceholderPrefix = "ya29.agyvault_"
	// RefreshPlaceholderPrefix mimics Google's 1// prefix for refresh tokens.
	RefreshPlaceholderPrefix = "1//agyvault_"

	// placeholderBytes is 32 bytes (256 bits) of CSPRNG entropy per token.
	placeholderBytes = 32
	// Retain recent access tokens so concurrent in-flight requests across a
	// refresh boundary do not race and fail with 401.
	maxAccessTokens  = 64
	maxRefreshTokens = 16
	stateVersion     = 1
)

type tokenRecord struct {
	Placeholder string    `json:"placeholder"`
	Real        string    `json:"real"`
	CreatedAt   time.Time `json:"created_at"`
}

type persistedState struct {
	Version int           `json:"version"`
	Access  []tokenRecord `json:"access"`
	Refresh []tokenRecord `json:"refresh"`
}

// Store is a thread-safe, atomically persisted placeholder-to-real token map.
type Store struct {
	path string

	mu             sync.RWMutex
	accessRecords  []tokenRecord
	refreshRecords []tokenRecord
	accessByPlace  map[string]string
	accessByReal   map[string]string
	refreshByPlace map[string]string
	refreshByReal  map[string]string
}

// Open opens or initializes a token store at path (mode 0600, refusing symlinks).
func Open(path string) (*Store, error) {
	dir := filepath.Dir(path)
	if err := refuseSymlink(dir); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("create vault directory %q: %w", dir, err)
	}
	if err := refuseSymlink(path); err != nil {
		return nil, err
	}

	s := &Store{
		path:           path,
		accessByPlace:  make(map[string]string),
		accessByReal:   make(map[string]string),
		refreshByPlace: make(map[string]string),
		refreshByReal:  make(map[string]string),
	}

	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return s, nil
		}
		return nil, fmt.Errorf("read token vault %q: %w", path, err)
	}

	if len(strings.TrimSpace(string(data))) == 0 {
		return s, nil
	}

	var state persistedState
	if err := json.Unmarshal(data, &state); err != nil {
		return nil, fmt.Errorf("parse token vault %q: %w", path, err)
	}
	if state.Version != 0 && state.Version != stateVersion {
		return nil, fmt.Errorf("unsupported token vault version %d", state.Version)
	}

	s.accessRecords = state.Access
	s.refreshRecords = state.Refresh
	s.rebuildIndexesLocked()
	_ = os.Chmod(path, 0o600)
	return s, nil
}

// IsPlaceholder reports whether token looks like a vault-issued placeholder.
func IsPlaceholder(token string) bool {
	return strings.HasPrefix(token, AccessPlaceholderPrefix) ||
		strings.HasPrefix(token, RefreshPlaceholderPrefix)
}

// IsAccessPlaceholder reports whether token has the vaulted access token prefix.
func IsAccessPlaceholder(token string) bool {
	return strings.HasPrefix(token, AccessPlaceholderPrefix)
}

// IsRefreshPlaceholder reports whether token has the vaulted refresh token prefix.
func IsRefreshPlaceholder(token string) bool {
	return strings.HasPrefix(token, RefreshPlaceholderPrefix)
}

// VaultTokens stores realAccess and/or realRefresh atomically on disk and
// returns their corresponding opaque placeholder strings. If disk persistence
// fails, in-memory state is rolled back and an error is returned so callers
// fail closed.
func (s *Store) VaultTokens(realAccess, realRefresh string) (string, string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	prevAccess := append([]tokenRecord(nil), s.accessRecords...)
	prevRefresh := append([]tokenRecord(nil), s.refreshRecords...)
	now := time.Now().UTC()

	var accessPlace string
	if realAccess != "" {
		if IsAccessPlaceholder(realAccess) {
			// Defensive: never double-wrap a placeholder.
			accessPlace = realAccess
		} else if existing, ok := s.accessByReal[realAccess]; ok {
			accessPlace = existing
		} else {
			var err error
			accessPlace, err = mintPlaceholder(AccessPlaceholderPrefix)
			if err != nil {
				return "", "", err
			}
			s.accessRecords = append(s.accessRecords, tokenRecord{
				Placeholder: accessPlace,
				Real:        realAccess,
				CreatedAt:   now,
			})
			if len(s.accessRecords) > maxAccessTokens {
				s.accessRecords = s.accessRecords[len(s.accessRecords)-maxAccessTokens:]
			}
		}
	}

	var refreshPlace string
	if realRefresh != "" {
		if IsRefreshPlaceholder(realRefresh) {
			refreshPlace = realRefresh
		} else if existing, ok := s.refreshByReal[realRefresh]; ok {
			refreshPlace = existing
		} else {
			var err error
			refreshPlace, err = mintPlaceholder(RefreshPlaceholderPrefix)
			if err != nil {
				s.accessRecords = prevAccess
				return "", "", err
			}
			s.refreshRecords = append(s.refreshRecords, tokenRecord{
				Placeholder: refreshPlace,
				Real:        realRefresh,
				CreatedAt:   now,
			})
			if len(s.refreshRecords) > maxRefreshTokens {
				s.refreshRecords = s.refreshRecords[len(s.refreshRecords)-maxRefreshTokens:]
			}
		}
	}

	if err := s.persistLocked(); err != nil {
		s.accessRecords = prevAccess
		s.refreshRecords = prevRefresh
		s.rebuildIndexesLocked()
		return "", "", err
	}
	s.rebuildIndexesLocked()
	return accessPlace, refreshPlace, nil
}

// ResolveAccess maps a vaulted access placeholder to the real Google access token.
func (s *Store) ResolveAccess(placeholder string) (string, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	real, ok := s.accessByPlace[placeholder]
	return real, ok
}

// ResolveRefresh maps a vaulted refresh placeholder to the real Google refresh token.
func (s *Store) ResolveRefresh(placeholder string) (string, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	real, ok := s.refreshByPlace[placeholder]
	return real, ok
}

// ResolveAny maps either an access or refresh placeholder to its real token.
func (s *Store) ResolveAny(placeholder string) (real string, kind string, ok bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if r, found := s.accessByPlace[placeholder]; found {
		return r, "access", true
	}
	if r, found := s.refreshByPlace[placeholder]; found {
		return r, "refresh", true
	}
	return "", "", false
}

// Revoke removes the given placeholder (access or refresh) from the vault and
// persists the updated store atomically.
func (s *Store) Revoke(placeholder string) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	prevAccess := append([]tokenRecord(nil), s.accessRecords...)
	prevRefresh := append([]tokenRecord(nil), s.refreshRecords...)
	changed := false

	filteredAccess := make([]tokenRecord, 0, len(s.accessRecords))
	for _, rec := range s.accessRecords {
		if rec.Placeholder == placeholder {
			changed = true
			continue
		}
		filteredAccess = append(filteredAccess, rec)
	}
	filteredRefresh := make([]tokenRecord, 0, len(s.refreshRecords))
	for _, rec := range s.refreshRecords {
		if rec.Placeholder == placeholder {
			changed = true
			continue
		}
		filteredRefresh = append(filteredRefresh, rec)
	}

	if !changed {
		return nil
	}

	s.accessRecords = filteredAccess
	s.refreshRecords = filteredRefresh
	if err := s.persistLocked(); err != nil {
		s.accessRecords = prevAccess
		s.refreshRecords = prevRefresh
		s.rebuildIndexesLocked()
		return err
	}
	s.rebuildIndexesLocked()
	return nil
}

// ContainsRealToken checks whether s contains any vaulted real access or refresh token.
func (s *Store) ContainsRealToken(text string) bool {
	if text == "" {
		return false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for realTok := range s.accessByReal {
		if realTok != "" && strings.Contains(text, realTok) {
			return true
		}
	}
	for realTok := range s.refreshByReal {
		if realTok != "" && strings.Contains(text, realTok) {
			return true
		}
	}
	return false
}

// ScrubRealTokens replaces any occurrence of vaulted real tokens in text with a
// static redaction marker.
func (s *Store) ScrubRealTokens(text string) string {
	if text == "" {
		return text
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := text
	for realTok := range s.accessByReal {
		if realTok != "" {
			out = strings.ReplaceAll(out, realTok, "[REDACTED_VAULT_TOKEN]")
		}
	}
	for realTok := range s.refreshByReal {
		if realTok != "" {
			out = strings.ReplaceAll(out, realTok, "[REDACTED_VAULT_TOKEN]")
		}
	}
	return out
}

// Stats returns non-sensitive token counts for diagnostics.
func (s *Store) Stats() (accessCount int, refreshCount int) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.accessRecords), len(s.refreshRecords)
}

func (s *Store) rebuildIndexesLocked() {
	s.accessByPlace = make(map[string]string, len(s.accessRecords))
	s.accessByReal = make(map[string]string, len(s.accessRecords))
	for _, r := range s.accessRecords {
		s.accessByPlace[r.Placeholder] = r.Real
		s.accessByReal[r.Real] = r.Placeholder
	}

	s.refreshByPlace = make(map[string]string, len(s.refreshRecords))
	s.refreshByReal = make(map[string]string, len(s.refreshRecords))
	for _, r := range s.refreshRecords {
		s.refreshByPlace[r.Placeholder] = r.Real
		s.refreshByReal[r.Real] = r.Placeholder
	}
}

func (s *Store) persistLocked() error {
	if err := refuseSymlink(s.path); err != nil {
		return err
	}
	state := persistedState{
		Version: stateVersion,
		Access:  s.accessRecords,
		Refresh: s.refreshRecords,
	}
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal token vault: %w", err)
	}
	data = append(data, '\n')

	dir := filepath.Dir(s.path)
	tmp, err := os.CreateTemp(dir, ".tokens-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp vault file: %w", err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, s.path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func mintPlaceholder(prefix string) (string, error) {
	buf := make([]byte, placeholderBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", fmt.Errorf("read random bytes: %w", err)
	}
	if len(prefix) == 0 {
		return "", errors.New("empty placeholder prefix")
	}
	return prefix + base64.RawURLEncoding.EncodeToString(buf), nil
}

func refuseSymlink(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return fmt.Errorf("lstat %q: %w", path, err)
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("refusing to operate on symlink: %q", path)
	}
	return nil
}
