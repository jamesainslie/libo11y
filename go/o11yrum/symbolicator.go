package o11yrum

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"

	"github.com/jamesainslie/libo11y/go/o11yrum/internal/stacktrace"
)

// SymbolicationFrameStatus classifies how one stack frame was handled during
// symbolication.
type SymbolicationFrameStatus string

// Frame resolution statuses, matching the result labels recorded in
// o11yrum.symbolication.frames.
const (
	FrameHit      SymbolicationFrameStatus = frameHit
	FrameUnmapped SymbolicationFrameStatus = frameUnmapped
	FrameMiss     SymbolicationFrameStatus = frameMiss
	FrameError    SymbolicationFrameStatus = frameError
	FrameSkipped  SymbolicationFrameStatus = frameSkipped
)

// SymbolicatedFrame describes one frame of a symbolicated stack trace.
type SymbolicatedFrame struct {
	// Function is the resolved function name, or the original name when no
	// caller mapping replaced it.
	Function string `json:"function,omitempty"`
	// Source is the resolved original source path when Status is FrameHit.
	Source string `json:"source,omitempty"`
	// Line is the 1-based original line number when Status is FrameHit.
	Line int `json:"line,omitempty"`
	// Column is the 1-based original column number when Status is FrameHit.
	Column int `json:"column,omitempty"`

	// OriginalFunction, OriginalURL, OriginalLine and OriginalColumn hold
	// the parsed frame before symbolication.
	OriginalFunction string `json:"original_function,omitempty"`
	OriginalURL      string `json:"original_url,omitempty"`
	OriginalLine     int    `json:"original_line,omitempty"`
	OriginalColumn   int    `json:"original_column,omitempty"`

	// Raw is the input line as parsed from the stack trace.
	Raw string `json:"raw,omitempty"`
	// Status records whether the frame resolved, missed, failed or was skipped.
	Status SymbolicationFrameStatus `json:"status"`
	// Error describes a map read or parse error when Status is FrameError.
	Error string `json:"error,omitempty"`
}

// SymbolicateRequest describes one JavaScript stack trace to symbolicate.
type SymbolicateRequest struct {
	// Stack is the raw JavaScript stack trace in V8, Gecko or WebKit format.
	Stack string
	// ExceptionType and ExceptionMessage feed the error fingerprint,
	// matching the gateway's o11y.rum.error.fingerprint calculation.
	ExceptionType    string
	ExceptionMessage string
	// Namespace, Version and UpdateID identify the release when resolving
	// source maps through an ObjectStore. Version and Namespace are required
	// for ObjectStore lookups and ignored by a directory symbolicator.
	Namespace string
	Version   string
	UpdateID  string
	// MaxFrames caps the number of frames parsed and symbolicated. Zero uses
	// the Symbolicator's configured MaxFrames (default 50).
	MaxFrames int
}

// SymbolicateResult is the outcome of symbolicating one stack trace.
type SymbolicateResult struct {
	// Stack is the rewritten V8-formatted stack when at least one frame
	// resolved, or the original Stack unchanged otherwise.
	Stack string `json:"stack"`
	// Resolved reports whether at least one frame mapped to original source.
	Resolved bool `json:"resolved"`
	// Fingerprint is the gateway-compatible error grouping key computed from
	// ExceptionType, ExceptionMessage and the resolved frames.
	Fingerprint string `json:"fingerprint"`
	// Frames lists every parsed frame with its resolution status.
	Frames []SymbolicatedFrame `json:"frames"`
}

// Symbolicator resolves minified JavaScript stack traces through version 3
// source maps and computes gateway-compatible error fingerprints. It is safe
// for concurrent use.
type Symbolicator struct {
	cache     *mapCache
	maxFrames int
	dirMode   bool
}

// NewSymbolicator returns a Symbolicator backed by store, using the gateway's
// source map key layout (sourcemaps/<namespace>/<version>/<update_id>/<hash>.map).
// Zero fields in cfg take the documented defaults.
func NewSymbolicator(store ObjectStore, cfg SymbolicationConfig) (*Symbolicator, error) {
	if store == nil {
		return nil, errors.New("o11yrum: symbolicator: store is nil")
	}
	cfg.applyDefaults()
	if err := cfg.validate(); err != nil {
		return nil, fmt.Errorf("o11yrum: symbolicator: %w", err)
	}
	return &Symbolicator{
		cache:     newMapCache(store, cfg, 0, time.Now),
		maxFrames: cfg.MaxFrames,
	}, nil
}

// NewDirSymbolicator returns a Symbolicator that resolves source maps from a
// local directory of .map files, such as a bundler's dist/ output directory.
// For a frame script path /assets/app.js, it tries assets/app.js.map, suffix
// paths such as app.js.map, and finally a unique basename match anywhere under
// dir. Zero fields in cfg take the documented defaults.
func NewDirSymbolicator(dir string, cfg SymbolicationConfig) (*Symbolicator, error) {
	if dir == "" {
		return nil, errors.New("o11yrum: symbolicator: directory is empty")
	}
	info, err := os.Stat(dir)
	if err != nil {
		return nil, fmt.Errorf("o11yrum: symbolicator: %w", err)
	}
	if !info.IsDir() {
		return nil, fmt.Errorf("o11yrum: symbolicator: %s is not a directory", dir)
	}
	cfg.applyDefaults()
	if err := cfg.validate(); err != nil {
		return nil, fmt.Errorf("o11yrum: symbolicator: %w", err)
	}
	store, err := newDirMapStore(dir)
	if err != nil {
		return nil, fmt.Errorf("o11yrum: symbolicator: %w", err)
	}
	return &Symbolicator{
		cache:     newMapCache(store, cfg, 0, time.Now),
		maxFrames: cfg.MaxFrames,
		dirMode:   true,
	}, nil
}

// Symbolicate parses req.Stack, resolves its frames against the configured
// source maps, applies caller call-site function names, and computes the error
// fingerprint.
func (s *Symbolicator) Symbolicate(ctx context.Context, req SymbolicateRequest) SymbolicateResult {
	maxFrames := req.MaxFrames
	if maxFrames <= 0 {
		maxFrames = s.maxFrames
	}
	tr := stacktrace.Parse(req.Stack, maxFrames)

	if !s.dirMode && (!validSegment(req.Version) || (req.UpdateID != "" && !validSegment(req.UpdateID)) || !validSegment(req.Namespace)) {
		return SymbolicateResult{
			Stack:       req.Stack,
			Resolved:    false,
			Fingerprint: fingerprint(req.ExceptionType, req.ExceptionMessage, tr.Frames),
			Frames:      initialSymbolicatedFrames(tr.Frames),
		}
	}

	keyFor := func(scriptPath string) string {
		if s.dirMode {
			return scriptPath
		}
		return sourcemapKey(req.Namespace, req.Version, req.UpdateID, scriptPath)
	}
	frames, anyResolved := resolveTrace(ctx, s.cache, &tr, keyFor, nil, nil)

	outStack := req.Stack
	if anyResolved {
		outStack = tr.String()
	}

	return SymbolicateResult{
		Stack:       outStack,
		Resolved:    anyResolved,
		Fingerprint: fingerprint(req.ExceptionType, req.ExceptionMessage, tr.Frames),
		Frames:      frames,
	}
}

// dirMapStore is a read-only ObjectStore over a local directory of .map files.
// Keys passed to Get are normalized script paths such as "/assets/app.js".
type dirMapStore struct {
	byRelPath  map[string]string   // slash-separated relative path -> full file path
	byBasename map[string][]string // file basename -> matching full file paths
}

// newDirMapStore indexes every regular .map file under root. If root itself
// is a symlink to a directory it is resolved first; symlinks and other
// non-regular entries inside the tree are skipped so indexing never escapes
// root.
func newDirMapStore(root string) (*dirMapStore, error) {
	absRoot, err := filepath.Abs(root)
	if err != nil {
		return nil, err
	}
	resolvedRoot, err := filepath.EvalSymlinks(absRoot)
	if err != nil {
		return nil, err
	}
	s := &dirMapStore{
		byRelPath:  map[string]string{},
		byBasename: map[string][]string{},
	}
	err = filepath.WalkDir(resolvedRoot, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.IsDir() {
			return nil
		}
		if !d.Type().IsRegular() {
			return nil
		}
		if !strings.HasSuffix(d.Name(), ".map") {
			return nil
		}
		rel, err := filepath.Rel(resolvedRoot, p)
		if err != nil {
			return err
		}
		slashRel := filepath.ToSlash(rel)
		s.byRelPath[slashRel] = p
		base := path.Base(slashRel)
		s.byBasename[base] = append(s.byBasename[base], p)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return s, nil
}

// Put is unsupported on a read-only directory store.
func (*dirMapStore) Put(context.Context, string, []byte) error {
	return errors.New("o11yrum: directory source map store is read-only")
}

// Get locates the .map file for a normalized script path such as "/assets/app.js".
func (s *dirMapStore) Get(_ context.Context, scriptPath string) ([]byte, error) {
	clean := strings.TrimPrefix(path.Clean("/"+scriptPath), "/")
	if clean == "" || clean == "." {
		return nil, ErrNotFound
	}
	// Try the exact relative path and progressively shorter path suffixes
	// (e.g. "static/assets/app.js.map", then "assets/app.js.map", then "app.js.map").
	candidate := clean + ".map"
	for {
		if full, ok := s.byRelPath[candidate]; ok {
			return readMapFile(full)
		}
		_, rest, hasSlash := strings.Cut(candidate, "/")
		if !hasSlash {
			break
		}
		candidate = rest
	}
	// Fall back to a unique basename match anywhere in the directory.
	base := path.Base(clean) + ".map"
	if matches := s.byBasename[base]; len(matches) == 1 {
		return readMapFile(matches[0])
	}
	return nil, ErrNotFound
}

func readMapFile(p string) ([]byte, error) {
	raw, err := os.ReadFile(p)
	if errors.Is(err, os.ErrNotExist) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	return raw, nil
}
