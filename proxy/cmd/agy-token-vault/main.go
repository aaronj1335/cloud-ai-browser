// Command agy-token-vault runs the root/service-isolated Antigravity Token-Vault
// Forward Proxy. It keeps real Google OAuth access and refresh tokens out of
// the untrusted sandbox UID and injects them only on strictly allowlisted
// Antigravity API endpoints.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/ca"
	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/policy"
	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/proxy"
	"github.com/aaronj1335/cloud-ai-browser/proxy/internal/vault"
)

func main() {
	var (
		listenAddr        = flag.String("listen", "127.0.0.1:8888", "Loopback address to listen on")
		vaultDir          = flag.String("vault-dir", "/data/token-vault", "Directory owned by agy-vault (0700) for CA key and tokens.json")
		extraAllowedHosts = flag.String("extra-allowed-hosts", "", "Comma-separated extra allowlisted hosts or host/path rules")
		extraEgressPorts  = flag.String("extra-egress-ports", "", "Comma-separated extra allowed outbound TCP ports/ranges")
		initCAOnly        = flag.Bool("init-ca-only", false, "Initialize or validate the local CA in --vault-dir and exit")
		showStatus        = flag.Bool("status", false, "Print non-sensitive vault counts and exit")
	)
	flag.Parse()

	logger := log.New(os.Stderr, "[agy-token-vault] ", log.LstdFlags)

	authority, err := ca.LoadOrCreate(*vaultDir)
	if err != nil {
		logger.Fatalf("initialize CA: %v", err)
	}

	if *initCAOnly {
		logger.Printf("local CA ready in %s (subject=%q, expires=%s)",
			*vaultDir, authority.RootCert().Subject.CommonName, authority.RootCert().NotAfter.Format(time.RFC3339))
		return
	}

	storePath := filepath.Join(*vaultDir, "tokens.json")
	store, err := vault.Open(storePath)
	if err != nil {
		logger.Fatalf("open token vault: %v", err)
	}

	if *showStatus {
		accessCnt, refreshCnt := store.Stats()
		fmt.Printf("vault_dir=%s\nca_expires=%s\naccess_tokens=%d\nrefresh_tokens=%d\n",
			*vaultDir, authority.RootCert().NotAfter.Format(time.RFC3339), accessCnt, refreshCnt)
		return
	}

	pol, err := policy.New(*extraAllowedHosts, *extraEgressPorts)
	if err != nil {
		logger.Fatalf("parse policy: %v", err)
	}

	srv, err := proxy.New(proxy.Config{
		ListenAddr: *listenAddr,
		Authority:  authority,
		Vault:      store,
		Policy:     pol,
		Dialer:     policy.NewSafeDialer(pol),
		Logger:     logger,
	})
	if err != nil {
		logger.Fatalf("create proxy server: %v", err)
	}

	errCh := make(chan error, 1)
	go func() {
		logger.Printf("listening on %s (vault_dir=%s)", *listenAddr, *vaultDir)
		errCh <- srv.ListenAndServe()
	}()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	select {
	case sig := <-sigCh:
		logger.Printf("received %s, shutting down...", sig)
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := srv.Shutdown(ctx); err != nil {
			logger.Printf("shutdown error: %v", err)
		}
	case err := <-errCh:
		if err != nil {
			logger.Fatalf("proxy exited with error: %v", err)
		}
	}
}
