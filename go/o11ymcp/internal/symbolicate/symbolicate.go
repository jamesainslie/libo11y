// Package symbolicate implements the local-only symbolicate MCP tool using
// github.com/jamesainslie/libo11y/go/o11yrum's exported Symbolicator API.
package symbolicate

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/jamesainslie/libo11y/go/o11yrum"
)

// Request is the typed input for the symbolicate tool.
type Request struct {
	Stack            string `json:"stack" jsonschema:"Minified JavaScript stack trace in V8, Gecko, or WebKit format."`
	MapsDir          string `json:"maps_dir" jsonschema:"Directory of .map files (such as dist/) or a gateway filesystem object_store root."`
	Service          string `json:"service,omitempty" jsonschema:"Optional RUM service_name when reading a gateway object_store layout."`
	Namespace        string `json:"namespace,omitempty" jsonschema:"Optional sourcemaps.namespace override (defaults to service) for a gateway object_store layout."`
	Version          string `json:"version,omitempty" jsonschema:"Optional release version (service.version) when reading a gateway object_store layout."`
	UpdateID         string `json:"update_id,omitempty" jsonschema:"Optional OTA update ID (e.g. Expo update id) for a gateway object_store layout."`
	ExceptionType    string `json:"exception_type,omitempty" jsonschema:"Optional exception type name for gateway-compatible error fingerprint computation."`
	ExceptionMessage string `json:"exception_message,omitempty" jsonschema:"Optional exception message for gateway-compatible error fingerprint computation."`
	MaxFrames        int    `json:"max_frames,omitempty" jsonschema:"Optional cap on stack frames processed (default 50)."`
}

// Result is the structured output of the symbolicate tool.
type Result struct {
	Mode        string                      `json:"mode"`
	MapsDir     string                      `json:"maps_dir"`
	Stack       string                      `json:"stack"`
	Resolved    bool                        `json:"resolved"`
	Fingerprint string                      `json:"fingerprint"`
	Frames      []o11yrum.SymbolicatedFrame `json:"frames"`
}

// Run symbolicates req.Stack using source maps found under req.MapsDir.
func Run(ctx context.Context, req Request) (Result, error) {
	if strings.TrimSpace(req.Stack) == "" {
		return Result{}, errors.New("stack is required")
	}
	mapsDir := strings.TrimSpace(req.MapsDir)
	if mapsDir == "" {
		return Result{}, errors.New("maps_dir is required")
	}
	cleanDir := filepath.Clean(mapsDir)
	info, err := os.Stat(cleanDir)
	if err != nil {
		return Result{}, fmt.Errorf("maps_dir %q: %w", cleanDir, err)
	}
	if !info.IsDir() {
		return Result{}, fmt.Errorf("maps_dir %q is not a directory", cleanDir)
	}

	namespace := strings.TrimSpace(req.Namespace)
	if namespace == "" {
		namespace = strings.TrimSpace(req.Service)
	}
	version := strings.TrimSpace(req.Version)
	updateID := strings.TrimSpace(req.UpdateID)

	var (
		sym  *o11yrum.Symbolicator
		mode string
	)
	if hasGatewayStoreLayout(cleanDir) && namespace != "" && version != "" {
		store, err := o11yrum.NewFileStore(cleanDir)
		if err != nil {
			return Result{}, fmt.Errorf("open gateway source map store %q: %w", cleanDir, err)
		}
		sym, err = o11yrum.NewSymbolicator(store, o11yrum.SymbolicationConfig{})
		if err != nil {
			return Result{}, err
		}
		mode = "gateway_store"
	} else {
		sym, err = o11yrum.NewDirSymbolicator(cleanDir, o11yrum.SymbolicationConfig{})
		if err != nil {
			return Result{}, err
		}
		mode = "directory"
	}

	out := sym.Symbolicate(ctx, o11yrum.SymbolicateRequest{
		Stack:            req.Stack,
		ExceptionType:    req.ExceptionType,
		ExceptionMessage: req.ExceptionMessage,
		Namespace:        namespace,
		Version:          version,
		UpdateID:         updateID,
		MaxFrames:        req.MaxFrames,
	})

	return Result{
		Mode:        mode,
		MapsDir:     cleanDir,
		Stack:       out.Stack,
		Resolved:    out.Resolved,
		Fingerprint: out.Fingerprint,
		Frames:      out.Frames,
	}, nil
}

func hasGatewayStoreLayout(dir string) bool {
	info, err := os.Stat(filepath.Join(dir, "sourcemaps"))
	return err == nil && info.IsDir()
}
