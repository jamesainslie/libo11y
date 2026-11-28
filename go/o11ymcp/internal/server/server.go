// Package server wires the libo11y MCP server over the official Go MCP SDK.
// In read-only mode (used by the hosted service at mcp.o11y.ing), only lookup
// tools backed by embedded data are registered and every response is capped.
package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/docs"
	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/doctor"
	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/platforms"
	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/probe"
	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/registry"
	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/symbolicate"
	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/validate"
)

// Default response size caps in bytes.
const (
	DefaultMaxResponseBytesReadOnly = 64 << 10
	DefaultMaxResponseBytesLocal    = 256 << 10
)

// Options configures a libo11y MCP server instance.
type Options struct {
	Version          string
	ReadOnly         bool
	MaxResponseBytes int
	Registry         *registry.Index
	Docs             *docs.Corpus
}

// New constructs a configured MCP server with all lookup tools, embedded docs
// resources, and (when ReadOnly is false) local validation and doctor tools.
func New(opts Options) (*mcp.Server, error) {
	if opts.Version == "" {
		opts.Version = "dev"
	}
	if opts.MaxResponseBytes <= 0 {
		if opts.ReadOnly {
			opts.MaxResponseBytes = DefaultMaxResponseBytesReadOnly
		} else {
			opts.MaxResponseBytes = DefaultMaxResponseBytesLocal
		}
	}
	reg := opts.Registry
	if reg == nil {
		var err error
		reg, err = registry.Default()
		if err != nil {
			return nil, err
		}
	}
	corpus := opts.Docs
	if corpus == nil {
		var err error
		corpus, err = docs.Default()
		if err != nil {
			return nil, err
		}
	}

	s := mcp.NewServer(&mcp.Implementation{
		Name:    "libo11y-mcp",
		Title:   "libo11y MCP Server",
		Version: opts.Version,
	}, &mcp.ServerOptions{
		Instructions: "Use spec_lookup or spec_search before writing libo11y attribute, event, metric or span names. Use docs_search or attached doc resources for platform and RUM guidance. In local mode, run doctor first when troubleshooting a project.",
	})

	h := &handlers{
		opts:   opts,
		reg:    reg,
		corpus: corpus,
	}

	h.registerResources(s)
	h.registerReadOnlyTools(s)
	if !opts.ReadOnly {
		h.registerLocalTools(s)
	}
	return s, nil
}

type handlers struct {
	opts   Options
	reg    *registry.Index
	corpus *docs.Corpus
}

func boolPtr(v bool) *bool { return &v }

func readOnlyAnnotations(title string) *mcp.ToolAnnotations {
	return &mcp.ToolAnnotations{
		Title:           title,
		ReadOnlyHint:    true,
		IdempotentHint:  true,
		DestructiveHint: boolPtr(false),
		OpenWorldHint:   boolPtr(false),
	}
}

func (h *handlers) registerResources(s *mcp.Server) {
	for _, d := range h.corpus.Documents() {
		doc := d
		mimeType := "text/markdown"
		if strings.HasPrefix(doc.Path, "spec/schemas/") {
			mimeType = "text/yaml"
		}
		s.AddResource(&mcp.Resource{
			URI:      doc.URI,
			Name:     doc.Path,
			Title:    doc.Title,
			MIMEType: mimeType,
			Size:     int64(doc.Bytes),
		}, func(_ context.Context, req *mcp.ReadResourceRequest) (*mcp.ReadResourceResult, error) {
			entry, text, ok := h.corpus.ReadURI(req.Params.URI)
			if !ok {
				return nil, mcp.ResourceNotFoundError(req.Params.URI)
			}
			if len(text) > h.opts.MaxResponseBytes {
				text = truncateUTF8(text, h.opts.MaxResponseBytes-64) + "\n\n[truncated to server response size limit]"
			}
			return &mcp.ReadResourceResult{
				Contents: []*mcp.ResourceContents{{
					URI:      entry.URI,
					MIMEType: mimeType,
					Text:     text,
				}},
			}, nil
		})
	}
}

// --- Read-only lookup tool types ---

type serverInfoInput struct{}

type serverInfoOutput struct {
	ServerVersion  string              `json:"server_version"`
	Mode           string              `json:"mode"`
	SpecVersion    string              `json:"spec_version"`
	SchemaURL      string              `json:"schema_url"`
	SemconvVersion string              `json:"semconv_version"`
	DocCount       int                 `json:"doc_count"`
	Releases       []platforms.Release `json:"releases"`
}

type specLookupInput struct {
	Name string `json:"name" jsonschema:"Exact attribute, event, metric, span shape ID/name or legacy key name."`
	Kind string `json:"kind,omitempty" jsonschema:"Optional filter: attribute, event, metric, span, or any."`
}

type specSearchInput struct {
	Query string `json:"query" jsonschema:"Search query matched against names, briefs, groups and enum values."`
	Kind  string `json:"kind,omitempty" jsonschema:"Optional filter: attribute, event, metric, span, or any."`
	Limit int    `json:"limit,omitempty" jsonschema:"Maximum number of results (default 20, max 50)."`
}

type specSearchOutput struct {
	Query string               `json:"query"`
	Count int                  `json:"count"`
	Hits  []registry.SearchHit `json:"hits"`
}

type specListInput struct {
	Group string `json:"group,omitempty" jsonschema:"Exact registry group ID (e.g. registry.o11y.rum or libo11y.rum.span.view). Omit to list every group ID."`
}

type specGroupSummary struct {
	ID         string `json:"id"`
	Type       string `json:"type"`
	Brief      string `json:"brief,omitempty"`
	EntryCount int    `json:"entry_count"`
}

type specListOutput struct {
	Group  *registry.Group    `json:"group,omitempty"`
	Groups []specGroupSummary `json:"groups,omitempty"`
}

type specChangesInput struct {
	From string `json:"from,omitempty" jsonschema:"Starting spec version (e.g. 1.2.0). Defaults to the previous spec version."`
	To   string `json:"to,omitempty" jsonschema:"Target spec version (e.g. 1.3.0). Defaults to the current spec version."`
}

type platformsInput struct {
	Platform string `json:"platform,omitempty" jsonschema:"Optional platform filter (e.g. go, ts-server, browser, webext, react-native, rust, python, java, ruby, dotnet, c, zig, ops)."`
	Product  string `json:"product,omitempty" jsonschema:"Optional product filter: core, rum, gateway, or ops."`
}

type platformsOutput struct {
	Count     int               `json:"count"`
	Platforms []platforms.Entry `json:"platforms"`
}

type docsSearchInput struct {
	Query    string `json:"query" jsonschema:"Search query across libo11y docs, READMEs and skill references."`
	Category string `json:"category,omitempty" jsonschema:"Optional category filter: docs, readme, skill, or spec."`
	Limit    int    `json:"limit,omitempty" jsonschema:"Maximum number of section hits (default 10, max 30)."`
}

type docsSearchOutput struct {
	Query string            `json:"query"`
	Count int               `json:"count"`
	Hits  []docs.SectionHit `json:"hits"`
}

func (h *handlers) registerReadOnlyTools(s *mcp.Server) {
	mcp.AddTool(s, &mcp.Tool{
		Name:        "server_info",
		Description: "Return the libo11y-mcp version, mode, spec version and the library releases this server describes.",
		Annotations: readOnlyAnnotations("Server Info"),
	}, func(_ context.Context, _ *mcp.CallToolRequest, _ serverInfoInput) (*mcp.CallToolResult, serverInfoOutput, error) {
		mode := "local"
		if h.opts.ReadOnly {
			mode = "read-only"
		}
		out, err := checkResponseSize(serverInfoOutput{
			ServerVersion:  h.opts.Version,
			Mode:           mode,
			SpecVersion:    h.reg.Doc.SpecVersion,
			SchemaURL:      h.reg.Doc.SchemaURL,
			SemconvVersion: h.reg.Doc.SemconvVersion,
			DocCount:       len(h.corpus.Documents()),
			Releases:       platforms.Releases(),
		}, h.opts.MaxResponseBytes)
		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "spec_lookup",
		Description: "Look up one attribute, event, metric or span shape by exact name, returning its full registry entry.",
		Annotations: readOnlyAnnotations("Spec Lookup"),
	}, func(_ context.Context, _ *mcp.CallToolRequest, in specLookupInput) (*mcp.CallToolResult, registry.LookupResult, error) {
		if strings.TrimSpace(in.Name) == "" {
			return nil, registry.LookupResult{}, errors.New("name is required")
		}
		out, err := checkResponseSize(h.reg.Lookup(in.Name, in.Kind), h.opts.MaxResponseBytes)
		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "spec_search",
		Description: "Search the libo11y spec registry for attributes, events, metrics and span shapes matching a query.",
		Annotations: readOnlyAnnotations("Spec Search"),
	}, func(_ context.Context, _ *mcp.CallToolRequest, in specSearchInput) (*mcp.CallToolResult, specSearchOutput, error) {
		if strings.TrimSpace(in.Query) == "" {
			return nil, specSearchOutput{}, errors.New("query is required")
		}
		hits := h.reg.Search(in.Query, in.Kind, in.Limit)
		out, err := checkResponseSize(specSearchOutput{Query: in.Query, Count: len(hits), Hits: hits}, h.opts.MaxResponseBytes)
		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "spec_list",
		Description: "List every entry in one registry group (such as registry.o11y.rum or libo11y.rum.span.view), or list all registry groups when group is omitted.",
		Annotations: readOnlyAnnotations("Spec List"),
	}, func(_ context.Context, _ *mcp.CallToolRequest, in specListInput) (*mcp.CallToolResult, specListOutput, error) {
		if strings.TrimSpace(in.Group) == "" {
			summaries := make([]specGroupSummary, 0, len(h.reg.Doc.Groups))
			for _, g := range h.reg.Doc.Groups {
				summaries = append(summaries, specGroupSummary{
					ID:         g.ID,
					Type:       g.Type,
					Brief:      g.Brief,
					EntryCount: len(g.Attributes),
				})
			}
			out, err := checkResponseSize(specListOutput{Groups: summaries}, h.opts.MaxResponseBytes)
			return nil, out, err
		}
		g, ok := h.reg.Group(in.Group)
		if !ok {
			return nil, specListOutput{}, fmt.Errorf("unknown registry group %q", in.Group)
		}
		out, err := checkResponseSize(specListOutput{Group: g}, h.opts.MaxResponseBytes)
		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "spec_changes",
		Description: "Show what changed between two libo11y spec versions using spec/schemas and spec/CHANGELOG.md.",
		Annotations: readOnlyAnnotations("Spec Changes"),
	}, func(_ context.Context, _ *mcp.CallToolRequest, in specChangesInput) (*mcp.CallToolResult, docs.SpecChangesResult, error) {
		res, err := h.corpus.SpecChanges(in.From, in.To)
		if err != nil {
			return nil, docs.SpecChangesResult{}, err
		}
		out, err := checkResponseSize(res, h.opts.MaxResponseBytes)
		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "platforms",
		Description: "List which libo11y package implements each product on each platform, with its released version and install command.",
		Annotations: readOnlyAnnotations("Platforms"),
	}, func(_ context.Context, _ *mcp.CallToolRequest, in platformsInput) (*mcp.CallToolResult, platformsOutput, error) {
		list := platforms.Filter(in.Platform, in.Product)
		out, err := checkResponseSize(platformsOutput{Count: len(list), Platforms: list}, h.opts.MaxResponseBytes)
		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "docs_search",
		Description: "Search sections of the embedded libo11y documentation corpus, READMEs and skill references.",
		Annotations: readOnlyAnnotations("Docs Search"),
	}, func(_ context.Context, _ *mcp.CallToolRequest, in docsSearchInput) (*mcp.CallToolResult, docsSearchOutput, error) {
		if strings.TrimSpace(in.Query) == "" {
			return nil, docsSearchOutput{}, errors.New("query is required")
		}
		hits := h.corpus.Search(in.Query, in.Category, in.Limit)
		out, err := checkResponseSize(docsSearchOutput{Query: in.Query, Count: len(hits), Hits: hits}, h.opts.MaxResponseBytes)
		return nil, out, err
	})
}

// --- Local-only tool types ---

type registryCheckInput struct {
	Path     string `json:"path,omitempty" jsonschema:"Path to an application attribute registry YAML file."`
	Content  string `json:"content,omitempty" jsonschema:"Inline application attribute registry YAML content (alternative to path)."`
	Filename string `json:"filename,omitempty" jsonschema:"Optional display filename when using inline content."`
}

type gatewayConfigCheckInput struct {
	Path    string `json:"path,omitempty" jsonschema:"Path to a RUM gateway YAML configuration file."`
	Content string `json:"content,omitempty" jsonschema:"Inline RUM gateway YAML configuration content (alternative to path)."`
}

type remoteConfigCheckInput struct {
	GatewayConfigPath string            `json:"gateway_config_path,omitempty" jsonschema:"Path to a RUM gateway YAML config whose apps' remote_config_file entries will be validated."`
	Files             map[string]string `json:"files,omitempty" jsonschema:"Map of service_name to remote config JSON file path."`
	Service           string            `json:"service,omitempty" jsonschema:"Service name when validating inline content."`
	Content           string            `json:"content,omitempty" jsonschema:"Inline remote configuration JSON object string."`
}

type doctorInput struct {
	Path string `json:"path,omitempty" jsonschema:"Project directory path to inspect statically (defaults to current working directory)."`
}

func (h *handlers) registerLocalTools(s *mcp.Server) {
	mcp.AddTool(s, &mcp.Tool{
		Name:        "registry_check",
		Description: "Validate an application attribute registry YAML file using the same rules as `libo11y registry check`.",
		Annotations: readOnlyAnnotations("Registry Check"),
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in registryCheckInput) (*mcp.CallToolResult, validate.RegistryResult, error) {
		switch {
		case strings.TrimSpace(in.Path) != "":
			p, err := validate.CleanPath(in.Path)
			if err != nil {
				return nil, validate.RegistryResult{}, err
			}
			out, err := checkResponseSize(validate.CheckRegistryFile(ctx, p), h.opts.MaxResponseBytes)
			return nil, out, err
		case in.Content != "":
			name := in.Filename
			if name == "" {
				name = "inline-registry.yaml"
			}
			out, err := checkResponseSize(validate.CheckRegistryBytes(ctx, name, []byte(in.Content)), h.opts.MaxResponseBytes)
			return nil, out, err
		default:
			return nil, validate.RegistryResult{}, errors.New("either path or content is required")
		}
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "gateway_config_check",
		Description: "Validate a RUM gateway YAML configuration file using o11yrum.ParseConfig / LoadConfig.",
		Annotations: readOnlyAnnotations("Gateway Config Check"),
	}, func(_ context.Context, _ *mcp.CallToolRequest, in gatewayConfigCheckInput) (*mcp.CallToolResult, validate.GatewayConfigResult, error) {
		switch {
		case strings.TrimSpace(in.Path) != "":
			p, err := validate.CleanPath(in.Path)
			if err != nil {
				return nil, validate.GatewayConfigResult{}, err
			}
			out, err := checkResponseSize(validate.CheckGatewayConfigFile(p), h.opts.MaxResponseBytes)
			return nil, out, err
		case in.Content != "":
			out, err := checkResponseSize(validate.CheckGatewayConfigBytes([]byte(in.Content)), h.opts.MaxResponseBytes)
			return nil, out, err
		default:
			return nil, validate.GatewayConfigResult{}, errors.New("either path or content is required")
		}
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "remote_config_check",
		Description: "Validate the remote configuration JSON documents a RUM gateway serves using o11yrum.NewFileConfigProvider.",
		Annotations: readOnlyAnnotations("Remote Config Check"),
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in remoteConfigCheckInput) (*mcp.CallToolResult, validate.RemoteConfigResult, error) {
		switch {
		case strings.TrimSpace(in.GatewayConfigPath) != "":
			p, err := validate.CleanPath(in.GatewayConfigPath)
			if err != nil {
				return nil, validate.RemoteConfigResult{}, err
			}
			out, err := checkResponseSize(validate.CheckRemoteConfigFromGateway(ctx, p), h.opts.MaxResponseBytes)
			return nil, out, err
		case len(in.Files) > 0:
			out, err := checkResponseSize(validate.CheckRemoteConfigFiles(ctx, in.Files), h.opts.MaxResponseBytes)
			return nil, out, err
		case in.Content != "":
			out, err := checkResponseSize(validate.CheckRemoteConfigBytes(ctx, in.Service, []byte(in.Content)), h.opts.MaxResponseBytes)
			return nil, out, err
		default:
			return nil, validate.RemoteConfigResult{}, errors.New("one of gateway_config_path, files, or content is required")
		}
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "doctor",
		Description: "Statically inspect a project directory's manifests and source files to report libo11y version, lockstep, spec, RUM pairing and setup call issues.",
		Annotations: readOnlyAnnotations("Project Doctor"),
	}, func(_ context.Context, _ *mcp.CallToolRequest, in doctorInput) (*mcp.CallToolResult, doctor.Report, error) {
		rep, err := doctor.Run(in.Path)
		if err != nil {
			return nil, doctor.Report{}, err
		}
		out, err := checkResponseSize(rep, h.opts.MaxResponseBytes)
		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "symbolicate",
		Description: "Map a minified JavaScript stack trace to original source frames using a local directory of .map files or a gateway filesystem source map store.",
		Annotations: readOnlyAnnotations("Symbolicate Stack"),
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in symbolicate.Request) (*mcp.CallToolResult, symbolicate.Result, error) {
		res, err := symbolicate.Run(ctx, in)
		if err != nil {
			return nil, symbolicate.Result{}, err
		}
		out, err := checkResponseSize(res, h.opts.MaxResponseBytes)
		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "gateway_probe",
		Description: "Repeat the RUM gateway smoke test against a URL: allowed config returns 200 with an ETag, a foreign origin returns 403, and an unknown service returns 403.",
		Annotations: &mcp.ToolAnnotations{
			Title:           "Gateway Probe",
			ReadOnlyHint:    true,
			IdempotentHint:  true,
			DestructiveHint: boolPtr(false),
			OpenWorldHint:   boolPtr(true),
		},
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in probe.Request) (*mcp.CallToolResult, probe.Result, error) {
		res, err := probe.Run(ctx, in)
		if err != nil {
			return nil, probe.Result{}, err
		}
		out, err := checkResponseSize(res, h.opts.MaxResponseBytes)
		return nil, out, err
	})
}

func checkResponseSize[T any](out T, maxBytes int) (T, error) {
	raw, err := json.Marshal(out)
	if err != nil {
		var zero T
		return zero, err
	}
	if maxBytes > 0 && len(raw) > maxBytes {
		var zero T
		return zero, fmt.Errorf("response exceeds %d byte limit (%d bytes); narrow the query or lower limit", maxBytes, len(raw))
	}
	return out, nil
}

func truncateUTF8(s string, maxBytes int) string {
	if maxBytes <= 0 || len(s) <= maxBytes {
		return s
	}
	n := maxBytes
	for n > 0 && (s[n]&0xc0) == 0x80 {
		n--
	}
	return s[:n]
}
