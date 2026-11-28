// Package validate implements the local validation tools of libo11y-mcp:
// application attribute registries, RUM gateway configs, and remote configs.
package validate

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing/fstest"

	"gopkg.in/yaml.v3"

	o11y "github.com/jamesainslie/libo11y/go"
	"github.com/jamesainslie/libo11y/go/spec"
)

// RegistryViolation is one policy violation returned by RegistryCheck.
type RegistryViolation struct {
	RuleID    string `json:"rule_id"`
	Attribute string `json:"attribute,omitempty"`
	Detail    string `json:"detail"`
	Message   string `json:"message"`
}

// RegistryResult is the structured verdict of checking an application
// attribute registry file.
type RegistryResult struct {
	Valid          bool                `json:"valid"`
	Path           string              `json:"path,omitempty"`
	Schema         string              `json:"schema,omitempty"`
	Namespace      string              `json:"namespace,omitempty"`
	AttributeCount int                 `json:"attribute_count,omitempty"`
	ParseError     string              `json:"parse_error,omitempty"`
	Violations     []RegistryViolation `json:"violations,omitempty"`
}

// CheckRegistryFile validates an application attribute registry file on disk.
func CheckRegistryFile(ctx context.Context, path string) RegistryResult {
	raw, err := os.ReadFile(path)
	if err != nil {
		return RegistryResult{
			Valid:      false,
			Path:       path,
			ParseError: err.Error(),
		}
	}
	return CheckRegistryBytes(ctx, path, raw)
}

// CheckRegistryBytes validates raw application attribute registry YAML bytes
// using github.com/jamesainslie/libo11y/go's WithAppRegistry validator so the
// verdicts match `libo11y registry check`.
func CheckRegistryBytes(ctx context.Context, displayPath string, raw []byte) RegistryResult {
	const virtualName = "app-registry.yaml"
	fsys := fstest.MapFS{
		virtualName: &fstest.MapFile{Data: raw},
	}

	sdk, err := o11y.New(ctx,
		o11y.WithoutOTELEnv(),
		o11y.WithServiceName("libo11y-mcp-check"),
		o11y.WithEnvironment(spec.EnvironmentTest),
		o11y.WithoutConsoleLog(),
		o11y.WithoutRuntimeMetrics(),
		o11y.WithoutBuildInfo(),
		o11y.WithoutStartupSummary(),
		o11y.WithAppRegistry(fsys, virtualName),
	)
	if err == nil {
		_ = sdk.Shutdown(ctx)
		meta := extractRegistryMeta(raw)
		return RegistryResult{
			Valid:          true,
			Path:           displayPath,
			Schema:         meta.Schema,
			Namespace:      meta.Namespace,
			AttributeCount: len(meta.Attributes),
		}
	}

	res := RegistryResult{
		Valid: false,
		Path:  displayPath,
	}
	if errors.Is(err, o11y.ErrInvalidAppRegistry) {
		meta := extractRegistryMeta(raw)
		res.Schema = meta.Schema
		res.Namespace = meta.Namespace
		res.AttributeCount = len(meta.Attributes)
		res.Violations = parseViolationError(err.Error(), virtualName)
		if len(res.Violations) == 0 {
			res.Violations = []RegistryViolation{{Message: err.Error(), Detail: err.Error()}}
		}
		return res
	}
	// Parse or structural YAML error (empty file, unknown field, syntax, second doc).
	msg := err.Error()
	msg = strings.TrimPrefix(msg, "o11y: "+virtualName+": ")
	res.ParseError = msg
	return res
}

type registryMeta struct {
	Schema     string         `yaml:"schema"`
	Namespace  string         `yaml:"namespace"`
	Attributes map[string]any `yaml:"attributes"`
}

func extractRegistryMeta(raw []byte) registryMeta {
	var m registryMeta
	_ = yaml.Unmarshal(raw, &m)
	return m
}

// parseViolationError splits the formatted ErrInvalidAppRegistry string emitted
// by o11y.WithAppRegistry ("<err>: <path>: <v1>; <v2>...") back into structured
// violations matching appregistry.Violation.String().
func parseViolationError(errMsg, virtualName string) []RegistryViolation {
	marker := ": " + virtualName + ": "
	_, rest, ok := strings.Cut(errMsg, marker)
	if !ok {
		return nil
	}
	parts := strings.Split(rest, "; ")
	out := make([]RegistryViolation, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		v := RegistryViolation{Message: p}
		rule, afterRule, hasRule := strings.Cut(p, ": ")
		if hasRule {
			v.RuleID = rule
			if attrRest, isAttr := strings.CutPrefix(afterRule, "attribute "); isAttr {
				attrName, detail, hasDetail := strings.Cut(attrRest, ": ")
				if hasDetail {
					v.Attribute = attrName
					v.Detail = detail
				} else {
					v.Detail = afterRule
				}
			} else {
				v.Detail = afterRule
			}
		} else {
			v.Detail = p
		}
		out = append(out, v)
	}
	return out
}

// CleanPath normalizes a file path for display and rejects empty paths.
func CleanPath(p string) (string, error) {
	p = strings.TrimSpace(p)
	if p == "" {
		return "", fmt.Errorf("path is empty")
	}
	return filepath.Clean(p), nil
}
