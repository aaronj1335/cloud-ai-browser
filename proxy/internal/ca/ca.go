// Package ca manages the local root Certificate Authority and dynamically
// minted leaf certificates used by the Token-Vault Forward Proxy for selective
// TLS interception of allowlisted Google OAuth and Antigravity API hosts.
package ca

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	caKeyFilename    = "ca-key.pem"
	caCertFilename   = "ca-cert.pem"
	caValidity       = 10 * 365 * 24 * time.Hour
	leafValidity     = 30 * 24 * time.Hour
	leafRenewMargin  = 24 * time.Hour
	maxCachedLeaves  = 256
	clockSkewBackdat = 10 * time.Minute
)

type cachedLeaf struct {
	cert     *tls.Certificate
	notAfter time.Time
}

// Authority holds the local root CA and mints/caches leaf certificates on demand.
type Authority struct {
	rootCert    *x509.Certificate
	rootCertDER []byte
	rootCertPEM []byte
	rootKey     *ecdsa.PrivateKey

	mu     sync.RWMutex
	leaves map[string]cachedLeaf
}

// LoadOrCreate loads an existing root CA from vaultDir or generates a new
// ECDSA P-256 root CA persisted atomically with strict file permissions
// (0600 for the private key, 0644 for the public certificate).
func LoadOrCreate(vaultDir string) (*Authority, error) {
	if err := refuseSymlink(vaultDir); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(vaultDir, 0o700); err != nil {
		return nil, fmt.Errorf("create vault dir %q: %w", vaultDir, err)
	}

	keyPath := filepath.Join(vaultDir, caKeyFilename)
	certPath := filepath.Join(vaultDir, caCertFilename)

	if err := refuseSymlink(keyPath); err != nil {
		return nil, err
	}
	if err := refuseSymlink(certPath); err != nil {
		return nil, err
	}

	_, keyErr := os.Stat(keyPath)
	_, certErr := os.Stat(certPath)
	if keyErr == nil && certErr == nil {
		return loadExisting(keyPath, certPath)
	}
	if keyErr == nil || certErr == nil {
		return nil, fmt.Errorf("incomplete CA state in %q (only one of %s / %s exists); refusing to overwrite", vaultDir, caKeyFilename, caCertFilename)
	}

	return createNew(keyPath, certPath)
}

func loadExisting(keyPath, certPath string) (*Authority, error) {
	keyPEM, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, fmt.Errorf("read CA key: %w", err)
	}
	certPEM, err := os.ReadFile(certPath)
	if err != nil {
		return nil, fmt.Errorf("read CA cert: %w", err)
	}

	keyBlock, _ := pem.Decode(keyPEM)
	if keyBlock == nil {
		return nil, errors.New("decode CA key PEM: empty block")
	}
	var rootKey *ecdsa.PrivateKey
	switch keyBlock.Type {
	case "EC PRIVATE KEY":
		rootKey, err = x509.ParseECPrivateKey(keyBlock.Bytes)
	case "PRIVATE KEY":
		var parsed any
		parsed, err = x509.ParsePKCS8PrivateKey(keyBlock.Bytes)
		if err == nil {
			var ok bool
			rootKey, ok = parsed.(*ecdsa.PrivateKey)
			if !ok {
				err = errors.New("CA private key is not ECDSA")
			}
		}
	default:
		err = fmt.Errorf("unsupported CA key PEM type %q", keyBlock.Type)
	}
	if err != nil {
		return nil, fmt.Errorf("parse CA key: %w", err)
	}

	certBlock, _ := pem.Decode(certPEM)
	if certBlock == nil || certBlock.Type != "CERTIFICATE" {
		return nil, errors.New("decode CA cert PEM: missing CERTIFICATE block")
	}
	rootCert, err := x509.ParseCertificate(certBlock.Bytes)
	if err != nil {
		return nil, fmt.Errorf("parse CA cert: %w", err)
	}
	if !rootCert.IsCA {
		return nil, errors.New("loaded certificate is not a CA")
	}
	if time.Now().After(rootCert.NotAfter) {
		return nil, fmt.Errorf("loaded CA certificate expired at %s", rootCert.NotAfter.Format(time.RFC3339))
	}

	// Verify key matches certificate public key.
	if _, err := tls.X509KeyPair(certPEM, keyPEM); err != nil {
		return nil, fmt.Errorf("CA cert/key mismatch: %w", err)
	}

	// Tighten permissions defensively.
	_ = os.Chmod(keyPath, 0o600)
	_ = os.Chmod(certPath, 0o644)

	return &Authority{
		rootCert:    rootCert,
		rootCertDER: certBlock.Bytes,
		rootCertPEM: certPEM,
		rootKey:     rootKey,
		leaves:      make(map[string]cachedLeaf),
	}, nil
}

func createNew(keyPath, certPath string) (*Authority, error) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("generate CA key: %w", err)
	}

	serial, err := randomSerial()
	if err != nil {
		return nil, err
	}

	ski, err := subjectKeyID(&priv.PublicKey)
	if err != nil {
		return nil, err
	}

	now := time.Now().UTC()
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   "cloud-ai-browser Token Vault Local CA",
			Organization: []string{"cloud-ai-browser"},
		},
		NotBefore:             now.Add(-clockSkewBackdat),
		NotAfter:              now.Add(caValidity),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
		MaxPathLen:            0,
		MaxPathLenZero:        true,
		SubjectKeyId:          ski,
	}

	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		return nil, fmt.Errorf("create CA certificate: %w", err)
	}
	rootCert, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, fmt.Errorf("parse generated CA cert: %w", err)
	}

	keyDER, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		return nil, fmt.Errorf("marshal CA private key: %w", err)
	}
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})

	if err := writeFileAtomic(keyPath, keyPEM, 0o600); err != nil {
		return nil, fmt.Errorf("write CA key: %w", err)
	}
	if err := writeFileAtomic(certPath, certPEM, 0o644); err != nil {
		return nil, fmt.Errorf("write CA cert: %w", err)
	}

	return &Authority{
		rootCert:    rootCert,
		rootCertDER: der,
		rootCertPEM: certPEM,
		rootKey:     priv,
		leaves:      make(map[string]cachedLeaf),
	}, nil
}

// CertPEM returns a copy of the root CA certificate in PEM format.
func (a *Authority) CertPEM() []byte {
	out := make([]byte, len(a.rootCertPEM))
	copy(out, a.rootCertPEM)
	return out
}

// RootCert returns the parsed root CA certificate.
func (a *Authority) RootCert() *x509.Certificate {
	return a.rootCert
}

// LeafForHost returns a cached or freshly minted TLS server certificate for host.
func (a *Authority) LeafForHost(host string) (*tls.Certificate, error) {
	norm := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(host), "."))
	if norm == "" || strings.ContainsAny(norm, " \t\r\n/\\:@") {
		return nil, fmt.Errorf("invalid hostname %q", host)
	}

	now := time.Now().UTC()

	a.mu.RLock()
	if entry, ok := a.leaves[norm]; ok && now.Add(leafRenewMargin).Before(entry.notAfter) {
		a.mu.RUnlock()
		return entry.cert, nil
	}
	a.mu.RUnlock()

	cert, notAfter, err := a.mintLeaf(norm, now)
	if err != nil {
		return nil, err
	}

	a.mu.Lock()
	defer a.mu.Unlock()
	if len(a.leaves) >= maxCachedLeaves {
		// Evict expired entries first; if still full, clear cache (minting is cheap).
		for k, v := range a.leaves {
			if now.Add(leafRenewMargin).After(v.notAfter) {
				delete(a.leaves, k)
			}
		}
		if len(a.leaves) >= maxCachedLeaves {
			a.leaves = make(map[string]cachedLeaf)
		}
	}
	a.leaves[norm] = cachedLeaf{cert: cert, notAfter: notAfter}
	return cert, nil
}

func (a *Authority) mintLeaf(host string, now time.Time) (*tls.Certificate, time.Time, error) {
	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, time.Time{}, fmt.Errorf("generate leaf key: %w", err)
	}
	serial, err := randomSerial()
	if err != nil {
		return nil, time.Time{}, err
	}
	ski, err := subjectKeyID(&leafKey.PublicKey)
	if err != nil {
		return nil, time.Time{}, err
	}

	notAfter := now.Add(leafValidity)
	if notAfter.After(a.rootCert.NotAfter) {
		notAfter = a.rootCert.NotAfter
	}

	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   host,
			Organization: []string{"cloud-ai-browser Token Vault"},
		},
		NotBefore:             now.Add(-clockSkewBackdat),
		NotAfter:              notAfter,
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		SubjectKeyId:          ski,
		AuthorityKeyId:        a.rootCert.SubjectKeyId,
	}

	if ip := net.ParseIP(host); ip != nil {
		tmpl.IPAddresses = []net.IP{ip}
	} else {
		tmpl.DNSNames = []string{host}
	}

	leafDER, err := x509.CreateCertificate(rand.Reader, tmpl, a.rootCert, &leafKey.PublicKey, a.rootKey)
	if err != nil {
		return nil, time.Time{}, fmt.Errorf("sign leaf cert for %q: %w", host, err)
	}
	leafParsed, err := x509.ParseCertificate(leafDER)
	if err != nil {
		return nil, time.Time{}, fmt.Errorf("parse leaf cert: %w", err)
	}

	tlsCert := &tls.Certificate{
		Certificate: [][]byte{leafDER, a.rootCertDER},
		PrivateKey:  leafKey,
		Leaf:        leafParsed,
	}
	return tlsCert, notAfter, nil
}

func randomSerial() (*big.Int, error) {
	limit := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(rand.Reader, limit)
	if err != nil {
		return nil, fmt.Errorf("generate serial number: %w", err)
	}
	if serial.Sign() <= 0 {
		serial.SetInt64(1)
	}
	return serial, nil
}

func subjectKeyID(pub *ecdsa.PublicKey) ([]byte, error) {
	spki, err := x509.MarshalPKIXPublicKey(pub)
	if err != nil {
		return nil, fmt.Errorf("marshal public key: %w", err)
	}
	sum := sha256.Sum256(spki)
	return sum[:20], nil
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

func writeFileAtomic(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if err := tmp.Chmod(mode); err != nil {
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
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}
