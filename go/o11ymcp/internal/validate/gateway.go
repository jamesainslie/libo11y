package validate

import (
	"context"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"

	"github.com/jamesainslie/libo11y/go/o11yrum"
	"github.com/jamesainslie/libo11y/go/spec"
)

// GatewayAppSummary summarizes one validated app from a gateway config.
type GatewayAppSummary struct {
	ServiceName        string   `json:"service_name"`
	Origins            []string `json:"origins,omitempty"`
	AllowMissingOrigin bool     `json:"allow_missing_origin,omitempty"`
	Disabled           bool     `json:"disabled,omitempty"`
	PII                string   `json:"pii"`
	RemoteConfigFile   string   `json:"remote_config_file,omitempty"`
	SourcemapsEnabled  bool     `json:"sourcemaps_enabled,omitempty"`
	ReplayEnabled      bool     `json:"replay_enabled,omitempty"`
	CustomMetricsCount int      `json:"custom_metrics_count,omitempty"`
	AppMetricLabels    []string `json:"app_metric_labels,omitempty"`
}

// GatewayConfigResult is the outcome of validating a RUM gateway YAML config.
type GatewayConfigResult struct {
	Valid       bool                `json:"valid"`
	Path        string              `json:"path,omitempty"`
	Error       string              `json:"error,omitempty"`
	Warnings    []string            `json:"warnings,omitempty"`
	Listen      string              `json:"listen,omitempty"`
	Environment string              `json:"environment,omitempty"`
	ObjectStore string              `json:"object_store,omitempty"`
	SinkOTLP    string              `json:"sink_otlp_endpoint,omitempty"`
	Apps        []GatewayAppSummary `json:"apps,omitempty"`
}

// CheckGatewayConfigFile validates a RUM gateway YAML file using o11yrum.LoadConfig.
func CheckGatewayConfigFile(path string) GatewayConfigResult {
	cfg, err := o11yrum.LoadConfig(path)
	if err != nil {
		return GatewayConfigResult{Valid: false, Path: path, Error: err.Error()}
	}
	return summarizeGatewayConfig(path, cfg)
}

// CheckGatewayConfigBytes validates inline RUM gateway YAML using o11yrum.ParseConfig.
func CheckGatewayConfigBytes(raw []byte) GatewayConfigResult {
	cfg, err := o11yrum.ParseConfig(raw)
	if err != nil {
		return GatewayConfigResult{Valid: false, Error: err.Error()}
	}
	return summarizeGatewayConfig("", cfg)
}

func summarizeGatewayConfig(path string, cfg *o11yrum.Config) GatewayConfigResult {
	res := GatewayConfigResult{
		Valid:       true,
		Path:        path,
		Listen:      cfg.Listen,
		Environment: cfg.Environment,
		SinkOTLP:    cfg.Sinks.OTLP.Endpoint,
		Apps:        make([]GatewayAppSummary, 0, len(cfg.Apps)),
	}
	switch {
	case cfg.ObjectStore.Filesystem != nil:
		res.ObjectStore = "filesystem"
	case cfg.ObjectStore.S3 != nil:
		res.ObjectStore = "s3"
	default:
		res.ObjectStore = "none"
	}

	validEnvs := []string{
		string(spec.EnvironmentProduction),
		string(spec.EnvironmentStaging),
		string(spec.EnvironmentDevelopment),
		string(spec.EnvironmentTest),
	}
	if cfg.Environment == "" {
		res.Warnings = append(res.Warnings, "environment is unset; the o11yrum-gateway command requires environment (production, staging, development or test)")
	} else if !slices.Contains(validEnvs, cfg.Environment) {
		res.Warnings = append(res.Warnings, fmt.Sprintf("environment %q is not one of production, staging, development or test; o11yrum-gateway will refuse it", cfg.Environment))
	}

	for _, a := range cfg.Apps {
		res.Apps = append(res.Apps, GatewayAppSummary{
			ServiceName:        a.ServiceName,
			Origins:            a.Origins,
			AllowMissingOrigin: a.AllowMissingOrigin,
			Disabled:           a.Disabled,
			PII:                a.PII,
			RemoteConfigFile:   a.RemoteConfigFile,
			SourcemapsEnabled:  a.Sourcemaps.UploadTokenFile != "" || res.ObjectStore != "none",
			ReplayEnabled:      a.Replay.Enabled,
			CustomMetricsCount: len(a.Metrics),
			AppMetricLabels:    a.AppMetricLabels,
		})
	}
	return res
}

// RemoteConfigEntry is the validation outcome for one app's remote config.
type RemoteConfigEntry struct {
	Service   string `json:"service"`
	Path      string `json:"path,omitempty"`
	Valid     bool   `json:"valid"`
	Version   string `json:"version,omitempty"`
	ETag      string `json:"etag,omitempty"`
	SizeBytes int    `json:"size_bytes,omitempty"`
	Error     string `json:"error,omitempty"`
}

// RemoteConfigResult is the outcome of validating one or more remote configs.
type RemoteConfigResult struct {
	Valid   bool                `json:"valid"`
	Error   string              `json:"error,omitempty"`
	Entries []RemoteConfigEntry `json:"entries,omitempty"`
}

// CheckRemoteConfigFromGateway loads a gateway config and validates every
// app's remote_config_file through o11yrum.NewFileConfigProvider.
func CheckRemoteConfigFromGateway(ctx context.Context, gatewayConfigPath string) RemoteConfigResult {
	cfg, err := o11yrum.LoadConfig(gatewayConfigPath)
	if err != nil {
		return RemoteConfigResult{Valid: false, Error: err.Error()}
	}
	baseDir := filepath.Dir(gatewayConfigPath)
	files := map[string]string{}
	for _, a := range cfg.Apps {
		if a.RemoteConfigFile == "" {
			continue
		}
		p := a.RemoteConfigFile
		if !filepath.IsAbs(p) {
			p = filepath.Join(baseDir, p)
		}
		files[a.ServiceName] = p
	}
	if len(files) == 0 {
		return RemoteConfigResult{Valid: true}
	}
	return CheckRemoteConfigFiles(ctx, files)
}

// CheckRemoteConfigFiles validates each service -> JSON file path using
// o11yrum.NewFileConfigProvider.
func CheckRemoteConfigFiles(ctx context.Context, files map[string]string) RemoteConfigResult {
	if len(files) == 0 {
		return RemoteConfigResult{Valid: false, Error: "no remote config files specified"}
	}
	allValid := true
	entries := make([]RemoteConfigEntry, 0, len(files))
	for _, service := range slices.Sorted(maps.Keys(files)) {
		p := files[service]
		entry := RemoteConfigEntry{Service: service, Path: p}
		provider, err := o11yrum.NewFileConfigProvider(map[string]string{service: p}, nil)
		if err != nil {
			entry.Valid = false
			entry.Error = err.Error()
			allValid = false
			entries = append(entries, entry)
			continue
		}
		rc, err := provider.RemoteConfig(ctx, service)
		if err != nil {
			entry.Valid = false
			entry.Error = err.Error()
			allValid = false
			entries = append(entries, entry)
			continue
		}
		entry.Valid = true
		entry.Version = rc.Version
		entry.ETag = `"` + rc.Version + `"`
		entry.SizeBytes = len(rc.Document)
		entries = append(entries, entry)
	}
	return RemoteConfigResult{Valid: allValid, Entries: entries}
}

// CheckRemoteConfigBytes validates an inline remote configuration JSON
// document using o11yrum.NewFileConfigProvider via a temporary file.
func CheckRemoteConfigBytes(ctx context.Context, service string, raw []byte) RemoteConfigResult {
	if service == "" {
		service = "app"
	}
	tmp, err := os.CreateTemp("", "o11ymcp-remote-config-*.json")
	if err != nil {
		return RemoteConfigResult{Valid: false, Error: err.Error()}
	}
	name := tmp.Name()
	defer func() { _ = os.Remove(name) }()
	if _, err := tmp.Write(raw); err != nil {
		_ = tmp.Close()
		return RemoteConfigResult{Valid: false, Error: err.Error()}
	}
	if err := tmp.Close(); err != nil {
		return RemoteConfigResult{Valid: false, Error: err.Error()}
	}
	res := CheckRemoteConfigFiles(ctx, map[string]string{service: name})
	for i := range res.Entries {
		res.Entries[i].Path = ""
	}
	return res
}
