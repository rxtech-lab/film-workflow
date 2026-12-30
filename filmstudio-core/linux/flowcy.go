package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"runtime"
	"strings"
	"time"
)

// Never follow a redirect carrying a bearer token or an OAuth grant.
var flowcyHTTP = &http.Client{
	Timeout:       30 * time.Second,
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

func serviceURL(endpoint string) (*url.URL, error) {
	base, err := url.Parse(endpoint)
	if err != nil || base.Hostname() == "" || base.User != nil || base.RawQuery != "" || base.ForceQuery || base.Fragment != "" {
		return nil, invalid("Invalid Flowcy endpoint")
	}
	host := base.Hostname()
	if base.Scheme != "https" && !(base.Scheme == "http" && (host == "127.0.0.1" || host == "::1" || host == "localhost")) {
		return nil, invalid("Flowcy requires HTTPS outside a loopback fixture")
	}
	return base, nil
}

func (s session) flowcy(ctx context.Context, name string, p params) (object, error) {
	if name == "models.list" {
		return s.listFlowcyModels(ctx, p)
	}
	base, err := serviceURL(s.endpoint)
	if err != nil {
		return nil, err
	}
	var auth *standaloneAuth
	if s.auth == "standalone" {
		auth, err = newStandaloneAuth(base)
		if err != nil {
			return nil, err
		}
	}
	if auth == nil {
		return nil, invalid("Use --auth standalone for sign-in and sign-out")
	}
	if name == "auth.login" {
		err = auth.login(ctx, get(p, "noBrowser", false))
	} else {
		err = auth.logout(ctx)
	}
	if err != nil {
		return nil, err
	}
	return object{"ok": true, "mode": "standalone"}, nil
}

func authRequired(base *url.URL) error {
	return &rpcError{Code: -32010, Message: "auth.required", Data: object{"flowcyBillingURL": base.JoinPath("dashboard/settings/billing").String()}}
}

func (s session) request(ctx context.Context, route string, payload object, key string) ([]byte, error) {
	base, err := serviceURL(s.endpoint)
	if err != nil {
		return nil, err
	}
	var auth *standaloneAuth
	if s.auth == "standalone" {
		auth, err = newStandaloneAuth(base)
		if err != nil {
			return nil, err
		}
	}
	var token string
	if auth != nil {
		token, err = auth.accessToken(ctx, "")
		if err != nil {
			return nil, err
		}
	} else {
		token = strings.TrimSpace(os.Getenv("FLOWCY_ACCESS_TOKEN"))
		if s.auth == "host" {
			token = s.token
		}
		if token == "" {
			return nil, authRequired(base)
		}
	}
	verb := http.MethodGet
	var body []byte
	if payload != nil {
		verb = http.MethodPost
		body, err = json.Marshal(payload)
		if err != nil {
			return nil, err
		}
	}
	req, err := http.NewRequestWithContext(ctx, verb, base.JoinPath("api/v1", route).String(), bytes.NewReader(body))

	if err != nil {
		return nil, err
	}
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if key != "" {
		req.Header.Set("Idempotency-Key", key)
	}
	hostName, _ := os.Hostname()
	deviceID := os.Getenv("FILMSTUDIO_DEVICE_ID")
	if deviceID == "" {
		machineID, _ := os.ReadFile("/etc/machine-id")
		// Send a product-specific identifier instead of exposing the OS identifier.
		deviceID = fmt.Sprintf("%x", sha256.Sum256([]byte("filmstudio-core/linux:"+strings.TrimSpace(string(machineID))+":"+hostName)))
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Accept", "application/json")
	req.Header.Set("X-Flowcy-Require-Subscription", "true")
	req.Header.Set("X-Client-Platform", runtime.GOOS)
	req.Header.Set("X-Client-Version", coreVersion)
	req.Header.Set("X-Client-Device-Id", deviceID)
	req.Header.Set("X-Client-Device-Name", hostName)
	resp, err := flowcyHTTP.Do(req)
	if err == nil && resp.StatusCode == http.StatusUnauthorized && auth != nil {
		resp.Body.Close()
		// Retry once if the server rejected the token ahead of its expiry.
		token, err = auth.accessToken(ctx, token)
		if err != nil {
			return nil, err
		}
		if req.GetBody != nil {
			req.Body, err = req.GetBody()
			if err != nil {
				return nil, err
			}
		}
		req.Header.Set("Authorization", "Bearer "+token)
		resp, err = flowcyHTTP.Do(req)
	}
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, fmt.Errorf("Flowcy request failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusUnauthorized {
		return nil, authRequired(base)
	}
	const limit = 64 << 20
	data, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || len(data) > limit {
		return nil, fmt.Errorf("Could not read Flowcy response")
	}
	if resp.StatusCode == http.StatusPaymentRequired {
		billing := base.JoinPath("dashboard/settings/billing").String()
		var problem struct {
			Code      string `json:"code"`
			Available *int64 `json:"available_points"`
			Required  *int64 `json:"required_points"`
		}
		details := object{"flowcyBillingURL": billing, "reason": "billing", "availableCredits": 0, "requiredCredits": 0, "shortfall": 0}
		if json.Unmarshal(data, &problem) == nil {
			switch {
			case problem.Code == "flowcy_subscription_required":
				details["reason"] = problem.Code
			case problem.Available != nil && problem.Required != nil:
				available, required := max(0, *problem.Available), max(0, *problem.Required)
				details["reason"] = "insufficient_credits"
				details["availableCredits"], details["requiredCredits"], details["shortfall"] = available, required, max(0, required-available)
			}
		}
		return nil, &rpcError{Code: -32011, Message: "billing.required", Data: details}
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("Flowcy returned HTTP %d", resp.StatusCode)
	}
	return data, nil
}

func (s session) listFlowcyModels(ctx context.Context, p params) (object, error) {
	data, err := s.request(ctx, "models", nil, "")
	if err != nil {
		return nil, err
	}
	var catalog struct {
		Models []struct {
			ID         string `json:"id"`
			Provider   string `json:"provider"`
			Capability string `json:"capability"`
			Name       string `json:"display_name"`
			Default    *bool  `json:"is_default"`
			Estimate   *struct {
				Unit   string `json:"unit"`
				Points *int64 `json:"points_per_unit"`
			} `json:"estimate"`
		} `json:"models"`
	}
	if json.Unmarshal(data, &catalog) != nil || catalog.Models == nil {
		return nil, fmt.Errorf("Invalid Flowcy catalog")
	}
	models := []object{}
	capability := get(p, "capability", "")
	for _, model := range catalog.Models {
		if model.ID == "" || model.Provider == "" || model.Capability == "" || model.Name == "" {
			return nil, fmt.Errorf("Invalid model in Flowcy catalog")
		}
		if capability != "" && capability != model.Capability {
			continue
		}
		value := object{"id": model.ID, "provider": model.Provider, "capability": model.Capability, "displayName": model.Name}
		if model.Default != nil {
			value["isDefault"] = *model.Default
		}
		if model.Estimate != nil && model.Estimate.Points != nil {
			value["estimate"] = object{"unit": model.Estimate.Unit, "pointsPerUnit": *model.Estimate.Points}
		}
		models = append(models, value)
	}
	return object{"models": models}, nil
}
