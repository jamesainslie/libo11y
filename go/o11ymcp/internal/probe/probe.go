// Package probe implements the local-only gateway_probe MCP tool. It repeats
// the RUM gateway smoke test against a running gateway URL:
//  1. GET /_o11y/v1/config for the configured service and origin returns 200 with an ETag.
//  2. The same request with a foreign Origin returns 403.
//  3. A request for an unknown service returns 403.
package probe

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

const (
	defaultTimeoutSeconds = 5
	maxTimeoutSeconds     = 15
	maxBodySnippetBytes   = 1024
	foreignProbeOrigin    = "https://untrusted.o11ymcp-probe.invalid"
	unknownProbeService   = "o11ymcp-probe-unknown-service"
)

// Request is the typed input for the gateway_probe tool.
type Request struct {
	BaseURL        string `json:"base_url" jsonschema:"Base URL of the RUM gateway or origin hosting /_o11y/v1/* (http or https)."`
	Service        string `json:"service" jsonschema:"Configured RUM app service_name to test."`
	Origin         string `json:"origin,omitempty" jsonschema:"Browser Origin header to test (defaults to scheme://host of base_url)."`
	ClientToken    string `json:"client_token,omitempty" jsonschema:"Optional public client_token query parameter if the app requires one."`
	TimeoutSeconds int    `json:"timeout_seconds,omitempty" jsonschema:"Per-request timeout in seconds (default 5, max 15)."`
}

// CheckResult records the outcome of one probe request.
type CheckResult struct {
	Name       string `json:"name"`
	Passed     bool   `json:"passed"`
	Method     string `json:"method"`
	URL        string `json:"url"`
	Origin     string `json:"origin"`
	StatusCode int    `json:"status_code,omitempty"`
	Expected   string `json:"expected"`
	ETag       string `json:"etag,omitempty"`
	Detail     string `json:"detail,omitempty"`
	Error      string `json:"error,omitempty"`
}

// Result is the structured output of gateway_probe.
type Result struct {
	OK      bool          `json:"ok"`
	BaseURL string        `json:"base_url"`
	Service string        `json:"service"`
	Origin  string        `json:"origin"`
	Checks  []CheckResult `json:"checks"`
	Summary string        `json:"summary"`
}

// Run executes the three gateway smoke checks against req.BaseURL.
func Run(ctx context.Context, req Request) (Result, error) {
	baseRaw := strings.TrimSpace(req.BaseURL)
	if baseRaw == "" {
		return Result{}, errors.New("base_url is required")
	}
	parsed, err := url.Parse(baseRaw)
	if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
		return Result{}, fmt.Errorf("base_url %q must be an http or https URL with a host", baseRaw)
	}
	service := strings.TrimSpace(req.Service)
	if service == "" {
		return Result{}, errors.New("service is required")
	}

	origin := strings.TrimSpace(req.Origin)
	if origin == "" {
		origin = parsed.Scheme + "://" + parsed.Host
	} else {
		op, err := url.Parse(origin)
		if err != nil || (op.Scheme != "http" && op.Scheme != "https") || op.Host == "" {
			return Result{}, fmt.Errorf("origin %q must be an http or https origin (scheme://host[:port])", origin)
		}
		origin = op.Scheme + "://" + op.Host
	}

	timeoutSec := req.TimeoutSeconds
	if timeoutSec <= 0 {
		timeoutSec = defaultTimeoutSeconds
	}
	if timeoutSec > maxTimeoutSeconds {
		timeoutSec = maxTimeoutSeconds
	}

	client := &http.Client{
		Timeout: time.Duration(timeoutSec) * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	baseClean := strings.TrimRight(parsed.Scheme+"://"+parsed.Host+parsed.Path, "/")
	configURL := buildConfigURL(baseClean, service, strings.TrimSpace(req.ClientToken))
	unknownURL := buildConfigURL(baseClean, unknownProbeService, "")

	checks := []CheckResult{
		probeAllowedConfig(ctx, client, configURL, origin),
		probeForbidden(ctx, client, "foreign_origin_rejected", configURL, foreignProbeOrigin, "foreign Origin header must be rejected with HTTP 403"),
		probeForbidden(ctx, client, "unknown_service_rejected", unknownURL, origin, "unregistered service_name must be rejected with HTTP 403"),
	}

	passedCount := 0
	for _, c := range checks {
		if c.Passed {
			passedCount++
		}
	}
	ok := passedCount == len(checks)
	summary := fmt.Sprintf("%d/%d gateway smoke checks passed", passedCount, len(checks))
	if !ok {
		var failed []string
		for _, c := range checks {
			if !c.Passed {
				failed = append(failed, c.Name)
			}
		}
		summary += " (failed: " + strings.Join(failed, ", ") + ")"
	}

	return Result{
		OK:      ok,
		BaseURL: baseClean,
		Service: service,
		Origin:  origin,
		Checks:  checks,
		Summary: summary,
	}, nil
}

func buildConfigURL(base, service, clientToken string) string {
	q := url.Values{}
	q.Set("service", service)
	if clientToken != "" {
		q.Set("client_token", clientToken)
	}
	return base + "/_o11y/v1/config?" + q.Encode()
}

func doGet(ctx context.Context, client *http.Client, targetURL, origin string) (int, http.Header, string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		return 0, nil, "", err
	}
	if origin != "" {
		req.Header.Set("Origin", origin)
	}
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, "", err
	}
	defer func() { _ = resp.Body.Close() }()
	snippet, _ := io.ReadAll(io.LimitReader(resp.Body, maxBodySnippetBytes))
	return resp.StatusCode, resp.Header, strings.TrimSpace(string(snippet)), nil
}

func probeAllowedConfig(ctx context.Context, client *http.Client, targetURL, origin string) CheckResult {
	res := CheckResult{
		Name:     "config_allowed",
		Method:   http.MethodGet,
		URL:      targetURL,
		Origin:   origin,
		Expected: "200 with ETag",
	}
	status, hdr, body, err := doGet(ctx, client, targetURL, origin)
	if err != nil {
		res.Error = err.Error()
		res.Detail = "request failed before receiving a gateway response"
		return res
	}
	res.StatusCode = status
	res.ETag = hdr.Get("ETag")
	switch {
	case status == http.StatusOK && res.ETag != "":
		res.Passed = true
		res.Detail = "gateway served remote config with ETag"
	case status == http.StatusOK:
		res.Detail = "gateway returned 200 but omitted ETag header"
	case status == http.StatusForbidden:
		res.Detail = "HTTP 403: verify service_name, origins allowlist, disabled flag, and client_token in o11yrum-gateway config"
	case status == http.StatusNotFound:
		res.Detail = "HTTP 404: app is allowed but has no remote_config_file configured (or /_o11y/v1/config is not routed to the gateway)"
	default:
		res.Detail = fmt.Sprintf("unexpected HTTP %d", status)
		if body != "" {
			res.Detail += ": " + body
		}
	}
	return res
}

func probeForbidden(ctx context.Context, client *http.Client, name, targetURL, origin, okMsg string) CheckResult {
	res := CheckResult{
		Name:     name,
		Method:   http.MethodGet,
		URL:      targetURL,
		Origin:   origin,
		Expected: "403",
	}
	status, _, body, err := doGet(ctx, client, targetURL, origin)
	if err != nil {
		res.Error = err.Error()
		res.Detail = "request failed before receiving a gateway response"
		return res
	}
	res.StatusCode = status
	if status == http.StatusForbidden {
		res.Passed = true
		res.Detail = okMsg
		return res
	}
	res.Detail = fmt.Sprintf("expected HTTP 403, got HTTP %d", status)
	if body != "" {
		res.Detail += ": " + body
	}
	return res
}
