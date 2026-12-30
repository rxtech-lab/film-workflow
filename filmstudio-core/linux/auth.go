package main

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"time"

	"golang.org/x/oauth2"
)

type standaloneAuth struct {
	base     *url.URL
	config   oauth2.Config
	filename string
}

func newStandaloneAuth(base *url.URL) (*standaloneAuth, error) {
	// Match the public client in Base.xcconfig and the Apple CLI's overrides.
	issuer := strings.TrimSpace(os.Getenv("AppAuthIssuer"))
	if issuer == "" {
		issuer = "https://auth.rxlab.app"
	}
	authURL, err := serviceURL(issuer)
	if err != nil {
		return nil, invalid("Invalid OAuth issuer. Use HTTPS or HTTP on loopback")
	}
	clientID := strings.TrimSpace(os.Getenv("AppAuthClientID"))
	if clientID == "" {
		clientID = "client_87eb0fcb4e8b41f49336255bdeefa5ad"
	}
	scopes := strings.Fields(os.Getenv("AppAuthScopes"))
	if len(scopes) == 0 {
		scopes = []string{"openid"}
	}
	cfg := oauth2.Config{
		ClientID: clientID,
		Scopes:   scopes,
		Endpoint: oauth2.Endpoint{
			AuthURL:   authURL.JoinPath("api/oauth/authorize").String(),
			TokenURL:  authURL.JoinPath("api/oauth/token").String(),
			AuthStyle: oauth2.AuthStyleInParams,
		},
	}
	// An endpoint override must never redirect an existing user's saved tokens.
	key := strings.Join([]string{base.String(), cfg.Endpoint.TokenURL, clientID, strings.Join(scopes, " ")}, "\x00")
	return &standaloneAuth{base: base, config: cfg, filename: fmt.Sprintf("credentials-%x.json", sha256.Sum256([]byte(key)))}, nil
}

// The authorization link goes to stderr so stdout stays machine-readable.
// A manual link also works on headless systems with SSH port forwarding.
func openAuthorizationURL(link string, manual bool) {
	fmt.Fprintln(os.Stderr, "Open this URL to sign in to FlowcyCut:\n"+link)
	if manual {
		return
	}
	cmd := exec.Command("xdg-open", link)
	cmd.Env = withoutFlowcyToken()
	if err := cmd.Start(); err == nil {
		go cmd.Wait()
	}
}

func authorizationCode(ctx context.Context, cfg *oauth2.Config, verifier string, manual bool) (string, error) {
	// Register one exact callback with RxAuth. Bind before opening the browser.
	const host = "127.0.0.1:53682"
	listener, err := net.Listen("tcp4", host)
	if err != nil {
		return "", fmt.Errorf("Cannot start sign-in callback on %s: %w", host, err)
	}
	defer listener.Close()
	cfg.RedirectURL = "http://" + host + "/callback"
	state := oauth2.GenerateVerifier()
	codes := make(chan string, 1)
	serveErr := make(chan error, 1)
	server := &http.Server{
		ReadHeaderTimeout: 5 * time.Second,
		MaxHeaderBytes:    16 << 10,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "no-store")
			w.Header().Set("Referrer-Policy", "no-referrer")
			if r.Host != host || r.Method != http.MethodGet || r.URL.Path != "/callback" {
				http.NotFound(w, r)
				return
			}
			query := r.URL.Query()
			if len(query["state"]) != 1 || query.Get("state") != state {
				http.Error(w, "Invalid sign-in state.", http.StatusBadRequest)
				return
			}
			code := query.Get("code")
			if query.Has("error") || len(query["code"]) != 1 || code == "" {
				code = ""
				http.Error(w, "Sign-in failed. Return to the terminal.", http.StatusBadRequest)
			} else {
				fmt.Fprintln(w, "Return to the terminal to finish signing in to FlowcyCut.")
			}
			select {
			case codes <- code:
			default:
			}
		}),
	}
	go func() { serveErr <- server.Serve(listener) }()
	defer func() {
		shutdown, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		if server.Shutdown(shutdown) != nil {
			server.Close()
		}
	}()
	openAuthorizationURL(cfg.AuthCodeURL(state, oauth2.S256ChallengeOption(verifier)), manual)
	select {
	case code := <-codes:
		return code, nil
	case err := <-serveErr:
		return "", err
	case <-ctx.Done():
		return "", ctx.Err()
	case <-time.After(3 * time.Minute):
		return "", errors.New("Timed out waiting for browser sign-in")
	}
}

func (a *standaloneAuth) login(ctx context.Context, manual bool) error {
	cfg := a.config
	verifier := oauth2.GenerateVerifier()
	code, err := authorizationCode(ctx, &cfg, verifier, manual)
	if err != nil {
		return err
	}
	if code == "" {
		return authRequired(a.base)
	}
	return a.withStore(ctx, func(root *os.Root) error {
		token, err := cfg.Exchange(context.WithValue(ctx, oauth2.HTTPClient, flowcyHTTP), code, oauth2.VerifierOption(verifier))
		return a.saveGrant(ctx, root, token, err)
	})
}

func (a *standaloneAuth) saveGrant(ctx context.Context, root *os.Root, token *oauth2.Token, err error) error {
	// OAuth errors can contain the response body. Never return it to a client.
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		var failure *oauth2.RetrieveError
		if errors.As(err, &failure) {
			status := failure.Response.StatusCode
			if (status == 400 || status == 401) && failure.ErrorCode == "invalid_grant" {
				return authRequired(a.base)
			}
			return fmt.Errorf("OAuth token request returned HTTP %d", status)
		}
		return errors.New("OAuth token request failed")
	}
	if token.Expiry.IsZero() {
		token.Expiry = time.Now().Add(time.Hour)
	}
	return writeAtomic(root, a.filename, token)
}
