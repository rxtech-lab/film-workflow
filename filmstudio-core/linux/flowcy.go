package main

import (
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

func listFlowcyModels(ctx context.Context, p params) (object, error) {
	endpoint := os.Getenv("FLOWCY_BASE_URL")
	if endpoint == "" {
		endpoint = "https://flowcy.dev"
	}
	base, err := url.Parse(endpoint)
	if err != nil || base.Hostname() == "" || base.User != nil || base.RawQuery != "" || base.Fragment != "" {
		return nil, invalid("Invalid Flowcy endpoint")
	}
	host := base.Hostname()
	if base.Scheme != "https" && !(base.Scheme == "http" && (host == "127.0.0.1" || host == "::1" || host == "localhost")) {
		return nil, invalid("Flowcy requires HTTPS outside a loopback fixture")
	}
	billing := base.JoinPath("dashboard/settings/billing").String()
	authRequired := &rpcError{Code: -32010, Message: "auth.required", Data: object{"flowcyBillingURL": billing}}
	token := strings.TrimSpace(os.Getenv("FLOWCY_ACCESS_TOKEN"))
	if token == "" {
		return nil, authRequired
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base.JoinPath("api/v1/models").String(), nil)
	if err != nil {
		return nil, err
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
	client := &http.Client{
		Timeout: 30 * time.Second,
		// Never follow a catalog redirect with the caller's credential.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp, err := client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, fmt.Errorf("Flowcy catalog request failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusUnauthorized {
		return nil, authRequired
	}
	const limit = 8 << 20
	data, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || len(data) > limit {
		return nil, fmt.Errorf("Could not read Flowcy catalog response")
	}
	if resp.StatusCode == http.StatusPaymentRequired {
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
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("Flowcy catalog returned HTTP %d", resp.StatusCode)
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
				Points int64  `json:"points_per_unit"`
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
		if model.Estimate != nil {
			value["estimate"] = object{"unit": model.Estimate.Unit, "pointsPerUnit": model.Estimate.Points}
		}
		models = append(models, value)
	}
	return object{"models": models}, nil
}
