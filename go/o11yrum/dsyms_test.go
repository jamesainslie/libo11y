package o11yrum

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/libo11y/libo11y/go/o11yrum/internal/dsym"
	"github.com/libo11y/libo11y/go/o11ytest"
)

func readDsymFixture(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "dsym", name))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// dsymEnabled turns dSYMs on for shop-web in an upload configuration.
func dsymEnabled(yaml string) string {
	return strings.Replace(yaml,
		"    sourcemaps: {upload_token_file: token}\n",
		"    sourcemaps: {upload_token_file: token}\n    dsyms: {enabled: true}\n", 1)
}

// dsymConfig turns dSYMs on for shop-web and caps uploads between the
// thin fixture files (about 14 KB) and the universal one (about 46 KB).
var dsymConfig = dsymEnabled(uploadConfig) + "dsyms: {max_upload_bytes: 20000}\n"

func newDsymHandler(t *testing.T, yaml string, opts ...Option) (*Handler, string) {
	t.Helper()
	cfg, dir := writeConfig(t, yaml)
	h, err := NewHandler(append([]Option{WithConfig(cfg)}, opts...)...)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })
	return h, dir
}

func uploadDsym(h http.Handler, method, query, auth, encoding string, body []byte) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, "/_o11y/v1/dsyms"+query, bytes.NewReader(body))
	r.Header.Set("Content-Type", "application/octet-stream")
	if auth != "" {
		r.Header.Set("Authorization", auth)
	}
	if encoding != "" {
		r.Header.Set("Content-Encoding", encoding)
	}
	r.RemoteAddr = "203.0.113.5:1000"
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

type dsymUploadResponse struct {
	Images []struct{ UUID, Arch, Key string }
}

func decodeDsymResponse(t *testing.T, w *httptest.ResponseRecorder) dsymUploadResponse {
	t.Helper()
	if w.Code != http.StatusCreated {
		t.Fatalf("status %d: %s", w.Code, w.Body)
	}
	if ct := w.Header().Get("Content-Type"); ct != "application/json" {
		t.Fatalf("Content-Type %q", ct)
	}
	var resp dsymUploadResponse
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	return resp
}

func TestDsymUploadStoresThinFile(t *testing.T) {
	for name, encoding := range map[string]string{"plain": "", "gzip": "gzip"} {
		t.Run(name, func(t *testing.T) {
			h, dir := newDsymHandler(t, dsymConfig)
			raw := readDsymFixture(t, "crash-arm64.dwarf")
			body := raw
			if encoding != "" {
				body = gzipped(t, raw)
			}
			resp := decodeDsymResponse(t, uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", encoding, body))
			wantKey := "dsyms/shop-web/be4b73df86b03bc2802f18dea11ae090/symbols.v1"
			if len(resp.Images) != 1 || resp.Images[0].UUID != dsymArm64UUID || resp.Images[0].Arch != "arm64" || resp.Images[0].Key != wantKey {
				t.Fatalf("%+v", resp)
			}
			root := filepath.Join(dir, "maps")
			stored, err := os.ReadFile(filepath.Join(root, "dsyms", "shop-web", "be4b73df86b03bc2802f18dea11ae090", "dwarf"))
			if err != nil || !bytes.Equal(stored, raw) {
				t.Fatalf("stored DWARF of %d bytes, %v", len(stored), err)
			}
			idx, err := os.ReadFile(filepath.Join(root, filepath.FromSlash(wantKey)))
			if err != nil {
				t.Fatal(err)
			}
			ix, err := dsym.Decode(idx)
			if err != nil {
				t.Fatal(err)
			}
			if got := ix.Lookup(0x1500); len(got) != 2 || got[0].Function != "scale" {
				t.Fatalf("stored index resolves %+v", got)
			}
		})
	}
}

func TestDsymUploadSplitsUniversalFile(t *testing.T) {
	store := newMemStore()
	h, _ := newDsymHandler(t, dsymEnabled(uploadConfig), WithObjectStore(store))
	resp := decodeDsymResponse(t, uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-universal.dwarf")))
	got := map[string]string{}
	for _, im := range resp.Images {
		got[im.UUID] = im.Arch
	}
	if len(got) != 2 || got[dsymArm64UUID] != "arm64" || got[dsymX8664UUID] != "x86_64" {
		t.Fatalf("%+v", resp)
	}
	for _, tc := range []struct{ uuid, thin string }{{dsymArm64UUID, "crash-arm64.dwarf"}, {dsymX8664UUID, "crash-x86_64.dwarf"}} {
		u, _ := dsym.ParseUUID(tc.uuid)
		if !bytes.Equal(store.objects[dsymKey("shop-web", dsym.UUIDKey(u), dsymDWARFObject)], readDsymFixture(t, tc.thin)) {
			t.Errorf("%s: the stored slice is not the thin file", tc.uuid)
		}
		if _, ok := store.objects[dsymKey("shop-web", dsym.UUIDKey(u), dsymIndexObject)]; !ok {
			t.Errorf("%s: no index stored", tc.uuid)
		}
	}
	if len(store.objects) != 4 {
		t.Fatalf("%d objects stored", len(store.objects))
	}
}

// machOWithoutDWARF is a thin arm64 Mach-O header with an LC_UUID and no
// other load command, so no DWARF.
func machOWithoutDWARF() []byte {
	var b bytes.Buffer
	le := binary.LittleEndian
	for _, v := range []uint32{0xfeedfacf, 0x0100000c, 0, 0xa, 1, 24, 0, 0} {
		_ = binary.Write(&b, le, v)
	}
	_ = binary.Write(&b, le, uint32(0x1b))
	_ = binary.Write(&b, le, uint32(24))
	b.Write(bytes.Repeat([]byte{0x42}, 16))
	return b.Bytes()
}

func TestDsymUploadRefusals(t *testing.T) {
	thin := readDsymFixture(t, "crash-arm64.dwarf")
	universal := readDsymFixture(t, "crash-universal.dwarf")
	for name, tc := range map[string]struct {
		method, query, auth, encoding string
		body                          []byte
		want                          int
		contains                      string
	}{
		"no token":          {"POST", "?service=shop-web", "", "", thin, 401, ""},
		"wrong token":       {"POST", "?service=shop-web", "Bearer secret-2", "", thin, 401, ""},
		"unknown app":       {"POST", "?service=nope", "Bearer secret-1", "", thin, 401, ""},
		"app without token": {"POST", "?service=shop-admin", "Bearer secret-1", "", thin, 401, ""},
		"get":               {"GET", "?service=shop-web", "Bearer secret-1", "", nil, 405, ""},
		"too large":         {"POST", "?service=shop-web", "Bearer secret-1", "", universal, 413, "20000"},
		"gzip too large":    {"POST", "?service=shop-web", "Bearer secret-1", "gzip", gzipped(t, universal), 413, "20000"},
		"bad encoding":      {"POST", "?service=shop-web", "Bearer secret-1", "br", thin, 415, ""},
		"bad gzip":          {"POST", "?service=shop-web", "Bearer secret-1", "gzip", []byte("nope"), 400, ""},
		"not mach-o":        {"POST", "?service=shop-web", "Bearer secret-1", "", []byte("not a Mach-O file"), 422, "Mach-O"},
		"no dwarf":          {"POST", "?service=shop-web", "Bearer secret-1", "", machOWithoutDWARF(), 422, "DWARF"},
		"empty":             {"POST", "?service=shop-web", "Bearer secret-1", "", nil, 422, "Mach-O"},
	} {
		t.Run(name, func(t *testing.T) {
			store := newMemStore()
			h, _ := newDsymHandler(t, dsymConfig, WithObjectStore(store))
			w := uploadDsym(h, tc.method, tc.query, tc.auth, tc.encoding, tc.body)
			if w.Code != tc.want {
				t.Fatalf("status %d, want %d: %s", w.Code, tc.want, w.Body)
			}
			if tc.want == 401 && w.Header().Get("WWW-Authenticate") != "Bearer" {
				t.Errorf("WWW-Authenticate %q", w.Header().Get("WWW-Authenticate"))
			}
			if tc.want == 405 && w.Header().Get("Allow") != "POST" {
				t.Errorf("Allow %q", w.Header().Get("Allow"))
			}
			if !strings.Contains(w.Body.String(), tc.contains) {
				t.Errorf("body %q does not mention %q", w.Body, tc.contains)
			}
			if len(store.objects) != 0 {
				t.Errorf("%d objects stored", len(store.objects))
			}
		})
	}
}

// TestDsymUploadRefusalsLookAlike checks an unknown app and a wrong token
// get the same answer, so the endpoint reveals no app names.
func TestDsymUploadRefusalsLookAlike(t *testing.T) {
	h, _ := newDsymHandler(t, dsymConfig)
	a := uploadDsym(h, http.MethodPost, "?service=nope", "Bearer secret-1", "", nil)
	b := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer wrong", "", nil)
	if a.Code != http.StatusUnauthorized || a.Code != b.Code || a.Body.String() != b.Body.String() {
		t.Fatalf("%d %q, %d %q", a.Code, a.Body, b.Code, b.Body)
	}
}

func TestDsymUploadFailedAuthIsRateLimited(t *testing.T) {
	h, _ := newDsymHandler(t, dsymConfig)
	last := 0
	for range 5 {
		last = uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer wrong", "", nil).Code
	}
	if last != http.StatusTooManyRequests {
		t.Fatalf("status %d after repeated bad tokens", last)
	}
	if w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-arm64.dwarf")); w.Code != http.StatusCreated {
		t.Fatalf("authenticated upload: %d", w.Code)
	}
}

func TestDsymUploadRouteNeedsAStore(t *testing.T) {
	h := newTestHandler(t)
	if w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", nil); w.Code != http.StatusNotFound {
		t.Fatalf("status %d without an object store", w.Code)
	}
}

func TestDsymUploadStoreFailure(t *testing.T) {
	h, _ := newDsymHandler(t, dsymConfig, WithObjectStore(failingStore{}))
	w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-arm64.dwarf"))
	if w.Code != http.StatusServiceUnavailable || w.Header().Get("Retry-After") != "5" {
		t.Fatalf("status %d, Retry-After %q", w.Code, w.Header().Get("Retry-After"))
	}
}

func TestDsymUploadTelemetry(t *testing.T) {
	rec := o11ytest.Start(t)
	h, _ := newDsymHandler(t, dsymConfig, WithSDK(rec.SDK))
	uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-arm64.dwarf"))
	uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer nope", "", nil)
	uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", []byte("nope"))
	got := sumPoints(t, metricByName(t, rec.Metrics(), "o11yrum.dsyms.uploads"))
	for _, want := range []struct {
		outcome string
		n       int64
	}{{"stored", 1}, {"unauthorized", 1}, {"invalid", 1}} {
		if n := got[set(telApp, "shop-web", telOutcome, want.outcome)]; n != want.n {
			t.Errorf("%s: %d, want %d (all: %v)", want.outcome, n, want.n, got)
		}
	}
}

// TestDsymUploadInvalidatesCachedMiss checks a frame looked up before its
// dSYM was uploaded resolves at once after the upload, without waiting
// out the negative TTL.
func TestDsymUploadInvalidatesCachedMiss(t *testing.T) {
	sink := &recordingSink{}
	h, _ := newDsymHandler(t, dsymConfig, WithSinks(sink))
	stack, images := nativeStack(0x102a40000)
	sendNative := func() string {
		ld, lr := nativeLogs(stack, images)
		lr.Attributes().PutStr("session.id", "s1")
		lr.Attributes().PutStr("o11y.rum.view.id", "v1")
		w := send(h, http.MethodPost, "/_o11y/v1/logs", "application/json", "https://shop.example", "203.0.113.5:1000", logsBody(t, ld))
		if w.Code != http.StatusOK {
			t.Fatalf("ingest: %d %s", w.Code, w.Body)
		}
		got := sink.batches[len(sink.batches)-1].Logs.ResourceLogs().At(0).ScopeLogs().At(0).LogRecords().At(0)
		return attrStr(t, got, keyExcStacktrace)
	}
	if got := sendNative(); got != stack {
		t.Fatalf("symbolicated before the upload: %q", got)
	}
	if w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-arm64.dwarf")); w.Code != http.StatusCreated {
		t.Fatalf("upload: %d", w.Code)
	}
	if got := sendNative(); got != wantNativeStack(0x102a40000) {
		t.Fatalf("not symbolicated after the upload: %q", got)
	}
}

// TestIngestSymbolicatesNativeCrash sends a native crash through the
// gateway after uploading its dSYM, twice with different load addresses.
func TestIngestSymbolicatesNativeCrash(t *testing.T) {
	rec := o11ytest.Start(t)
	sink := &recordingSink{}
	h, _ := newDsymHandler(t, dsymConfig, WithSDK(rec.SDK), WithSinks(sink))
	if w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-arm64.dwarf")); w.Code != http.StatusCreated {
		t.Fatalf("upload: %d %s", w.Code, w.Body)
	}
	var fps []string
	for i, load := range []uint64{0x102a40000, 0x104b28000} {
		stack, images := nativeStack(load)
		ld, lr := nativeLogs(stack, images)
		lr.Attributes().PutStr("session.id", "s1")
		lr.Attributes().PutStr("o11y.rum.view.id", "v1")
		lr.Attributes().PutStr(keyErrorFingerprint, "client-chosen")
		w := send(h, http.MethodPost, "/_o11y/v1/logs", "application/json", "https://shop.example", "203.0.113.5:1000", logsBody(t, ld))
		if w.Code != http.StatusOK {
			t.Fatalf("ingest: %d %s", w.Code, w.Body)
		}
		got := sink.batches[i].Logs.ResourceLogs().At(0).ScopeLogs().At(0).LogRecords().At(0)
		if st := attrStr(t, got, keyExcStacktrace); st != wantNativeStack(load) {
			t.Fatalf("load %#x:\n%s\nwant\n%s", load, st, wantNativeStack(load))
		}
		if im := attrStr(t, got, keyErrorBinaryImages); im != images {
			t.Fatalf("binary images %q", im)
		}
		fps = append(fps, attrStr(t, got, keyErrorFingerprint))
	}
	if fps[0] != fps[1] || len(fps[0]) != 32 || fps[0] == "client-chosen" {
		t.Fatalf("fingerprints %q", fps)
	}
	frames := sumPoints(t, metricByName(t, rec.Metrics(), "o11yrum.symbolication.frames"))
	if hit, miss := frames[set(telApp, "shop-web", telResult, "hit")], frames[set(telApp, "shop-web", telResult, "miss")]; hit != 4 || miss != 2 {
		t.Fatalf("hits %d, misses %d: %v", hit, miss, frames)
	}
}

func TestDsymsConfig(t *testing.T) {
	base := "apps:\n  - {service_name: a, origins: [\"https://a\"]}\n"
	cfg, err := ParseConfig([]byte(base))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Dsyms.MaxUploadBytes != defaultDsymUploadBytes || cfg.Dsyms.MaxConcurrent != 1 {
		t.Fatalf("defaults: max_upload_bytes %d, max_concurrent %d", cfg.Dsyms.MaxUploadBytes, cfg.Dsyms.MaxConcurrent)
	}
	if cfg.Apps[0].Dsyms.Enabled {
		t.Fatal("dSYMs are on for an app that did not ask")
	}
	cfg, err = ParseConfig([]byte("dsyms: {max_concurrent: 3}\napps:\n  - {service_name: a, origins: [\"https://a\"], sourcemaps: {upload_token_file: t}, dsyms: {enabled: true}}\n"))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Dsyms.MaxConcurrent != 3 || !cfg.Apps[0].Dsyms.Enabled {
		t.Fatalf("max_concurrent %d, enabled %v", cfg.Dsyms.MaxConcurrent, cfg.Apps[0].Dsyms.Enabled)
	}
	cfg, err = ParseConfig([]byte("dsyms: {max_upload_bytes: 1048576}\n" + base))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Dsyms.MaxUploadBytes != 1<<20 {
		t.Fatalf("max_upload_bytes %d", cfg.Dsyms.MaxUploadBytes)
	}
	for yaml, want := range map[string]string{
		"dsyms: {max_upload_bytes: -1}\n": "dsyms.max_upload_bytes must be positive",
		"dsyms: {max_concurrent: -1}\n":   "dsyms.max_concurrent must be positive",
		"dsyms: {max_bytes: 1}\n":         "max_bytes",
	} {
		if _, err := ParseConfig([]byte(yaml + base)); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: err %v, want %q", yaml, err, want)
		}
	}
}

// TestExampleConfigsStillLoad checks configurations written before the
// dsyms section load unchanged, with the default cap.
func TestExampleConfigsStillLoad(t *testing.T) {
	for _, p := range []string{"cmd/o11yrum-gateway/testdata/gateway.yaml", "testdata/config/valid.yaml"} {
		cfg, err := LoadConfig(p)
		if err != nil {
			t.Fatalf("%s: %v", p, err)
		}
		if cfg.Dsyms.MaxUploadBytes != defaultDsymUploadBytes {
			t.Errorf("%s: max_upload_bytes %d", p, cfg.Dsyms.MaxUploadBytes)
		}
		for _, a := range cfg.Apps {
			if a.Dsyms.Enabled {
				t.Errorf("%s: dSYMs on for %s", p, a.ServiceName)
			}
		}
	}
}

// TestDsymUploadWaitsForASlot checks an upload waits while the builds
// allowed at once are running, and gives up when its client does.
func TestDsymUploadWaitsForASlot(t *testing.T) {
	store := newMemStore()
	h, _ := newDsymHandler(t, dsymConfig, WithObjectStore(store))
	for range cap(h.dsymSlots) {
		h.dsymSlots <- struct{}{}
	}
	ctx, cancel := context.WithCancel(context.Background())
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, "/_o11y/v1/dsyms?service=shop-web", bytes.NewReader(readDsymFixture(t, "crash-arm64.dwarf")))
	r.Header.Set("Authorization", "Bearer secret-1")
	r.RemoteAddr = "203.0.113.5:1000"
	done := make(chan struct{})
	go func() {
		defer close(done)
		h.ServeHTTP(httptest.NewRecorder(), r)
	}()
	select {
	case <-done:
		t.Fatal("the upload did not wait for a slot")
	case <-time.After(50 * time.Millisecond):
	}
	cancel()
	<-done
	if len(store.objects) != 0 {
		t.Fatalf("%d objects stored by a cancelled upload", len(store.objects))
	}
	for range cap(h.dsymSlots) {
		<-h.dsymSlots
	}
	if w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-arm64.dwarf")); w.Code != http.StatusCreated {
		t.Fatalf("status %d once a slot is free", w.Code)
	}
}

// TestDsymsAreOptIn checks an app without dsyms.enabled accepts no dSYM
// upload, after authentication so the answer reveals nothing to a
// stranger, and gets no native symbolication from dSYMs already stored.
func TestDsymsAreOptIn(t *testing.T) {
	store := newMemStore()
	h, _ := newDsymHandler(t, uploadConfig, WithObjectStore(store))
	if w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer wrong", "", readDsymFixture(t, "crash-arm64.dwarf")); w.Code != http.StatusUnauthorized {
		t.Fatalf("wrong token: %d", w.Code)
	}
	w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-arm64.dwarf"))
	if w.Code != http.StatusForbidden || !strings.Contains(w.Body.String(), "dsyms.enabled") {
		t.Fatalf("status %d: %s", w.Code, w.Body)
	}
	if len(store.objects) != 0 {
		t.Fatalf("%d objects stored", len(store.objects))
	}
	key := putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	sink := &recordingSink{}
	h2, _ := newDsymHandler(t, uploadConfig, WithObjectStore(store), WithSinks(sink))
	stack, images := nativeStack(0x102a40000)
	ld, lr := nativeLogs(stack, images)
	lr.Attributes().PutStr("session.id", "s1")
	lr.Attributes().PutStr("o11y.rum.view.id", "v1")
	if w := send(h2, http.MethodPost, "/_o11y/v1/logs", "application/json", "https://shop.example", "203.0.113.5:1000", logsBody(t, ld)); w.Code != http.StatusOK {
		t.Fatalf("ingest: %d %s", w.Code, w.Body)
	}
	got := sink.batches[0].Logs.ResourceLogs().At(0).ScopeLogs().At(0).LogRecords().At(0)
	if st := attrStr(t, got, keyExcStacktrace); st != stack {
		t.Fatalf("an app without dSYMs had its stack rewritten:\n%s", st)
	}
	if n := store.getCount(key); n != 0 {
		t.Fatalf("%d reads of an index for an app without dSYMs", n)
	}
	if len(attrStr(t, got, keyErrorFingerprint)) != 32 {
		t.Fatal("no fingerprint")
	}
}

// TestDsymUploadWaitsForOneSlotByDefault checks one upload is indexed at
// a time unless dsyms.max_concurrent says otherwise.
func TestDsymUploadWaitsForOneSlotByDefault(t *testing.T) {
	h, _ := newDsymHandler(t, dsymConfig)
	if cap(h.dsymSlots) != 1 {
		t.Fatalf("%d slots", cap(h.dsymSlots))
	}
	h2, _ := newDsymHandler(t, dsymEnabled(uploadConfig)+"dsyms: {max_concurrent: 2}\n")
	if cap(h2.dsymSlots) != 2 {
		t.Fatalf("%d slots", cap(h2.dsymSlots))
	}
}

// TestDsymUploadRefusesAnIndexLargerThanTheCache checks an upload whose
// symbol index would not fit symbolication.cache_bytes is refused, since
// symbolication could never keep it and would read it for every batch.
func TestDsymUploadRefusesAnIndexLargerThanTheCache(t *testing.T) {
	h, _ := newDsymHandler(t, dsymConfig+"symbolication: {cache_bytes: 64}\n")
	w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-arm64.dwarf"))
	if w.Code != http.StatusUnprocessableEntity || !strings.Contains(w.Body.String(), "symbolication.cache_bytes") {
		t.Fatalf("status %d: %s", w.Code, w.Body)
	}
}

// TestDsymUploadRefusesCompressedDWARF checks a dSYM with zlib-compressed
// debug sections is refused before it is inflated.
func TestDsymUploadRefusesCompressedDWARF(t *testing.T) {
	raw := bytes.Clone(readDsymFixture(t, "crash-arm64.dwarf"))
	i := bytes.Index(raw, []byte("__debug_str\x00"))
	if i < 0 {
		t.Fatal("no __debug_str")
	}
	copy(raw[i:], "__zdebug_str")
	h, _ := newDsymHandler(t, dsymConfig)
	w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", raw)
	if w.Code != http.StatusUnprocessableEntity || !strings.Contains(w.Body.String(), "compressed") {
		t.Fatalf("status %d: %s", w.Code, w.Body)
	}
}

// TestDsymUploadGivesUpOnASlowIndex checks indexing an upload has a
// deadline of its own, so a client that keeps its connection open cannot
// hold the upload slot while a slow build runs.
func TestDsymUploadGivesUpOnASlowIndex(t *testing.T) {
	h, _ := newDsymHandler(t, dsymConfig)
	if h.dsymBuildTimeout != defaultDsymBuildTimeout {
		t.Fatalf("timeout %s", h.dsymBuildTimeout)
	}
	h.dsymBuildTimeout = time.Nanosecond
	w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", readDsymFixture(t, "crash-arm64.dwarf"))
	if w.Code != http.StatusUnprocessableEntity || !strings.Contains(w.Body.String(), "took longer than") {
		t.Fatalf("status %d: %s", w.Code, w.Body)
	}
	select {
	case h.dsymSlots <- struct{}{}:
		<-h.dsymSlots
	default:
		t.Fatal("the slot was not given back")
	}
}

// TestDsymUploadRefusesOverlappingMembers checks a universal file whose
// members share bytes is refused, and says why.
func TestDsymUploadRefusesOverlappingMembers(t *testing.T) {
	thin := readDsymFixture(t, "crash-arm64.dwarf")
	const off = 1 << 14
	var b bytes.Buffer
	_ = binary.Write(&b, binary.BigEndian, []uint32{0xcafebabe, 2})
	for sub := range uint32(2) {
		_ = binary.Write(&b, binary.BigEndian, []uint32{0x0100000c, sub, off, uint32(len(thin)), 14})
	}
	raw := make([]byte, off+len(thin))
	copy(raw, b.Bytes())
	copy(raw[off:], thin)
	h, _ := newDsymHandler(t, dsymEnabled(uploadConfig))
	w := uploadDsym(h, http.MethodPost, "?service=shop-web", "Bearer secret-1", "", raw)
	if w.Code != http.StatusUnprocessableEntity || !strings.Contains(w.Body.String(), "overlap") {
		t.Fatalf("status %d: %s", w.Code, w.Body)
	}
}

// TestDsymsEnabledNeedsAnUploadToken checks an app that turns dSYMs on
// without sourcemaps.upload_token_file is refused at load, rather than
// answering every upload 401.
func TestDsymsEnabledNeedsAnUploadToken(t *testing.T) {
	_, err := ParseConfig([]byte("apps:\n  - {service_name: a, origins: [\"https://a\"], dsyms: {enabled: true}}\n"))
	if err == nil || !strings.Contains(err.Error(), "dsyms.enabled needs sourcemaps.upload_token_file") {
		t.Fatalf("err %v", err)
	}
}

// slowPutStore is a memStore whose writes take delay.
type slowPutStore struct {
	*memStore
	delay time.Duration
}

func (s slowPutStore) Put(ctx context.Context, key string, data []byte) error {
	time.Sleep(s.delay)
	return s.memStore.Put(ctx, key, data)
}

// TestDsymUploadAnswersPastTheServerWriteTimeout checks an upload that is
// read, indexed and stored after the server's write timeout still gets
// its answer: an upload has one deadline of its own for all of it, as
// the CLI does, so a stored dSYM is never reported to the CLI as failed.
func TestDsymUploadAnswersPastTheServerWriteTimeout(t *testing.T) {
	h, _ := newDsymHandler(t, dsymConfig, WithObjectStore(slowPutStore{newMemStore(), 300 * time.Millisecond}))
	srv := httptest.NewUnstartedServer(h)
	srv.Config.WriteTimeout = 100 * time.Millisecond
	srv.Start()
	defer srv.Close()
	req, err := http.NewRequest(http.MethodPost, srv.URL+"/_o11y/v1/dsyms?service=shop-web", bytes.NewReader(readDsymFixture(t, "crash-arm64.dwarf")))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer secret-1")
	req.Header.Set("Content-Type", "application/octet-stream")
	resp, err := srv.Client().Do(req)
	if err != nil {
		t.Fatalf("no answer: %v", err)
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("status %d", resp.StatusCode)
	}
}
