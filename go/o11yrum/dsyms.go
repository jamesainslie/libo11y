package o11yrum

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"time"

	"github.com/libo11y/libo11y/go/o11yrum/internal/dsym"
)

// dsymImage describes one binary a dSYM upload stored.
type dsymImage struct {
	UUID string `json:"uuid"`
	Arch string `json:"arch"`
	Key  string `json:"key"`
}

// dsymUploadTimeout bounds one dSYM upload from when it has a slot to
// its answer. It matches the libo11y-sourcemaps CLI's request timeout.
const dsymUploadTimeout = 2 * time.Minute

// defaultDsymBuildTimeout bounds indexing one dSYM upload, once it is
// read, within dsymUploadTimeout. The 103 MiB main dSYM of the Expo fixture app takes about two
// seconds.
const defaultDsymBuildTimeout = 2 * time.Minute

// builtSlice is one slice of an upload with its index built.
type builtSlice struct {
	slice dsym.Slice
	index []byte
}

// serveDsymUpload stores one dSYM: the Mach-O file in a dSYM bundle's
// Contents/Resources/DWARF directory, thin or universal. For each slice
// with an LC_UUID and DWARF it stores the thin slice and a symbol index
// built from it, under the app's namespace and the slice's UUID, which is
// how native stacks find them. Nothing is served back.
//
// Authorisation and rate limiting of failed attempts are those of source
// map uploads. Once it has a slot, an upload has dsymUploadTimeout for
// the rest, reading and answering included.
func (h *Handler) serveDsymUpload(w http.ResponseWriter, r *http.Request) {
	a, ok := h.authorizeUpload(w, r, h.tel.dsymUpload)
	if !ok {
		return
	}
	ctx := r.Context()
	label := a.cfg.ServiceName
	if !a.cfg.Dsyms.Enabled {
		h.tel.dsymUpload(ctx, label, uploadBadRequest)
		http.Error(w, "dSYM uploads are off for this app; set apps[].dsyms.enabled", http.StatusForbidden)
		return
	}
	if !validSegment(a.namespace) {
		h.tel.dsymUpload(ctx, label, uploadBadRequest)
		http.Error(w, "the app has no usable sourcemaps.namespace", http.StatusBadRequest)
		return
	}
	// A dSYM and the DWARF read from it can take several times
	// max_upload_bytes of memory, so only a few uploads are read and
	// indexed at once. The others wait, without a deadline of their own:
	// the client's give up for them.
	select {
	case h.dsymSlots <- struct{}{}:
		defer func() { <-h.dsymSlots }()
	case <-ctx.Done():
		h.tel.dsymUpload(ctx, label, uploadBadRequest)
		return
	}
	// One deadline covers reading, indexing, storing and answering, in
	// place of the server's read and write timeouts, which suit beacons.
	// It is the CLI's own, after which the CLI has given up.
	deadline := time.Now().Add(dsymUploadTimeout)
	rc := http.NewResponseController(w)
	_ = rc.SetReadDeadline(deadline)
	_ = rc.SetWriteDeadline(deadline)
	ctx, cancelUpload := context.WithDeadline(ctx, deadline)
	defer cancelUpload()
	limit := h.cfg.Dsyms.MaxUploadBytes
	body, err := readCapped(r.Body, r.Header.Get("Content-Encoding"), limit, limit)
	if err != nil {
		h.tel.dsymUpload(ctx, label, uploadBadRequest)
		refuseBody(w, err, "the dSYM", limit)
		return
	}
	buildCtx, cancel := context.WithTimeout(ctx, h.dsymBuildTimeout)
	built, err := buildSlices(buildCtx, body, h.cfg.Symbolication.CacheBytes)
	cancel()
	if ctx.Err() != nil {
		h.tel.dsymUpload(ctx, label, uploadBadRequest)
		return
	}
	if errors.Is(err, context.DeadlineExceeded) {
		err = fmt.Errorf("indexing the dSYM took longer than %s", h.dsymBuildTimeout)
	}
	if err != nil {
		h.tel.dsymUpload(ctx, label, uploadInvalid)
		http.Error(w, err.Error(), http.StatusUnprocessableEntity)
		return
	}
	images := make([]dsymImage, 0, len(built))
	for _, s := range built {
		uuid := dsym.UUIDKey(s.slice.UUID)
		indexKey := dsymKey(a.namespace, uuid, dsymIndexObject)
		// The DWARF goes first, so an index is never stored without the
		// file it was built from.
		err := h.store.Put(ctx, dsymKey(a.namespace, uuid, dsymDWARFObject), s.slice.Data)
		if err == nil {
			err = h.store.Put(ctx, indexKey, s.index)
		}
		if err != nil {
			h.log.WarnContext(ctx, "o11yrum: storing a dSYM failed",
				slog.String(telApp, label), slog.Any("error", err))
			h.tel.dsymUpload(ctx, label, uploadStoreError)
			w.Header().Set("Retry-After", storeRetryAfter)
			http.Error(w, "store unavailable", http.StatusServiceUnavailable)
			return
		}
		h.symbols.invalidate(indexKey)
		images = append(images, dsymImage{UUID: dsym.FormatUUID(s.slice.UUID), Arch: s.slice.Arch, Key: indexKey})
	}
	h.tel.dsymUpload(ctx, label, uploadStored)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	_ = json.NewEncoder(w).Encode(map[string][]dsymImage{"images": images})
}

// buildSlices splits an upload into slices and indexes each one with an
// LC_UUID and DWARF, skipping the others. It fails when the body is not
// Mach-O, when a slice's DWARF cannot be read, is compressed or has sections
// that repeat or overlap, when an
// index would need more memory than cacheBytes (symbolication could not
// keep it), or when no slice qualifies. A UUID seen twice is kept once.
// It stops once ctx ends.
func buildSlices(ctx context.Context, body []byte, cacheBytes int64) ([]builtSlice, error) {
	parts, err := dsym.Slices(body)
	if err != nil {
		if errors.Is(err, dsym.ErrNotMachO) {
			return nil, fmt.Errorf("the body is not a Mach-O file we can read (%w); upload the file in the dSYM bundle's Contents/Resources/DWARF directory", err)
		}
		return nil, err
	}
	seen := map[[16]byte]bool{}
	var out []builtSlice
	for _, s := range parts {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if !s.HasUUID || !s.HasDWARF || seen[s.UUID] {
			continue
		}
		seen[s.UUID] = true
		ix, err := dsym.Build(ctx, s.Data, cacheBytes)
		if errors.Is(err, dsym.ErrTooLarge) {
			return nil, fmt.Errorf("the %s slice %s: its symbol index needs more memory than symbolication.cache_bytes (%d); raise it", s.Arch, dsym.FormatUUID(s.UUID), cacheBytes)
		}
		if err != nil {
			return nil, fmt.Errorf("the %s slice %s: %w", s.Arch, dsym.FormatUUID(s.UUID), err)
		}
		out = append(out, builtSlice{slice: s, index: ix.Encode()})
	}
	if len(out) == 0 {
		return nil, errors.New("no slice has both an LC_UUID and DWARF (a __DWARF,__debug_info section); upload the file in the dSYM bundle's Contents/Resources/DWARF directory")
	}
	return out, nil
}
