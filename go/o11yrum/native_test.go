package o11yrum

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/collector/pdata/plog"
	"go.opentelemetry.io/collector/pdata/ptrace"

	"github.com/libo11y/libo11y/go/o11yrum/internal/dsym"
)

// The dSYM fixture, built by testdata/dsym/generate.sh. Both slices put
// __TEXT at 0x100000000.
const (
	dsymArm64UUID = "BE4B73DF-86B0-3BC2-802F-18DEA11AE090"
	dsymX8664UUID = "B6193D59-F3F2-34A4-89A6-A658C03C4C14"
	// systemUUID names a binary no dSYM is uploaded for.
	systemUUID = "5F1C2D3E-4A5B-3C6D-8E7F-901A2B3C4D5E"
)

func TestParseNativeFrame(t *testing.T) {
	for _, tc := range []struct {
		line   string
		ok     bool
		binary string
		addr   string
		load   uint64
		offset uint64
		rest   string
	}{
		{"0   crash                          0x0000000102a414a4 0x102a40000 + 5284", true, "crash", "0x0000000102a414a4", 0x102a40000, 5284, "   crash                          0x0000000102a414a4 0x102a40000 + 5284"},
		{"12 My App Helper 0x10 0x0 + 16", true, "My App Helper", "0x10", 0, 16, " My App Helper 0x10 0x0 + 16"},
		{"\t3\tlibsystem_kernel.dylib\t0x00000001e4f2a1b0\t0x1E4F25000 + 20912 ", true, "libsystem_kernel.dylib", "0x00000001e4f2a1b0", 0x1e4f25000, 20912, "\tlibsystem_kernel.dylib\t0x00000001e4f2a1b0\t0x1E4F25000 + 20912 "},
		{"0 crash 0x10 0x0 - 16", false, "", "", 0, 0, ""},
		{"0 0x10 0x0 + 16", false, "", "", 0, 0, ""},
		{"x crash 0x10 0x0 + 16", false, "", "", 0, 0, ""},
		{"0 crash 10 0x0 + 16", false, "", "", 0, 0, ""},
		{"0 crash 0x10 0x0 + 0x10", false, "", "", 0, 0, ""},
		{"0 crash 0xzz 0x0 + 16", false, "", "", 0, 0, ""},
		{"Thread 0 Crashed:", false, "", "", 0, 0, ""},
		{"", false, "", "", 0, 0, ""},
	} {
		f := parseNativeFrame(tc.line)
		if f.ok != tc.ok || f.binary != tc.binary || f.addr != tc.addr || f.load != tc.load || f.offset != tc.offset || (tc.ok && f.rest != tc.rest) {
			t.Errorf("%q: got %+v", tc.line, f)
		}
	}
}

func TestParseBinaryImages(t *testing.T) {
	images := parseBinaryImages(dsymArm64UUID + " 0x102a40000 crash\n" +
		"5f1c2d3e4a5b3c6d8e7f901a2b3c4d5e 0x1e4f25000 libsystem kernel.dylib\n" +
		"not an image line\n" +
		"ZZZZ 0x1 bad\n" +
		dsymX8664UUID + " 1000 no hex prefix\n")
	if len(images) != 2 {
		t.Fatalf("%d images: %+v", len(images), images)
	}
	if dsym.FormatUUID(images[0].uuid) != dsymArm64UUID || images[0].load != 0x102a40000 || images[0].name != "crash" {
		t.Errorf("%+v", images[0])
	}
	if dsym.FormatUUID(images[1].uuid) != systemUUID || images[1].name != "libsystem kernel.dylib" {
		t.Errorf("%+v", images[1])
	}
}

func TestNativeFingerprint(t *testing.T) {
	resolved := func(binary, fn string) nativeOut {
		return nativeOut{frame: true, resolved: true, binary: binary, function: fn}
	}
	raw := func(binary string, off uint64) nativeOut { return nativeOut{frame: true, binary: binary, offset: off} }
	a := nativeFingerprint("EXC_BAD_ACCESS", "x", []nativeOut{resolved("crash", "scale"), resolved("crash", "crash_now"), raw("libsystem_kernel.dylib", 20912)})
	if len(a) != 32 {
		t.Fatalf("fingerprint %q", a)
	}
	if b := nativeFingerprint("EXC_BAD_ACCESS", "other message", []nativeOut{resolved("crash", "scale"), raw("libsystem_kernel.dylib", 1), resolved("crash", "crash_now")}); a != b {
		t.Fatal("unresolved frames or the message changed a resolved fingerprint")
	}
	if nativeFingerprint("SIGABRT", "x", []nativeOut{resolved("crash", "scale"), resolved("crash", "crash_now")}) == a {
		t.Fatal("the exception type did not change the fingerprint")
	}
	if nativeFingerprint("EXC_BAD_ACCESS", "x", []nativeOut{resolved("crash", "main"), resolved("crash", "crash_now")}) == a {
		t.Fatal("a function did not change the fingerprint")
	}
	// Six resolved frames: only the first five count.
	six := make([]nativeOut, 0, 6)
	for i := range 6 {
		six = append(six, resolved("crash", fmt.Sprintf("f%d", i)))
	}
	changed := append([]nativeOut(nil), six...)
	changed[5].function = "other"
	if nativeFingerprint("E", "", six) != nativeFingerprint("E", "", changed) {
		t.Fatal("a sixth frame changed the fingerprint")
	}
	// Nothing resolved: binaries and offsets, which ASLR does not move.
	u1 := nativeFingerprint("E", "x", []nativeOut{raw("crash", 5376), raw("libsystem_kernel.dylib", 20912)})
	if u1 == nativeFingerprint("E", "x", []nativeOut{raw("crash", 5380), raw("libsystem_kernel.dylib", 20912)}) {
		t.Fatal("an offset did not change an unresolved fingerprint")
	}
	if u1 == nativeFingerprint("E", "x", nil) {
		t.Fatal("frames did not count")
	}
	// No frames: the message with digits folded.
	if nativeFingerprint("E", "hang 2 s", nil) != nativeFingerprint("E", "hang 9 s", nil) {
		t.Fatal("digits split a message fingerprint")
	}
	if nativeFingerprint("E", "", nil) == fingerprint("E", "", nil) {
		t.Fatal("native and JavaScript fingerprints share a prefix")
	}
}

// putFixtureIndex stores the fixture's symbol index for one slice under
// namespace, as an upload would.
func putFixtureIndex(t *testing.T, store ObjectStore, namespace, file string) string {
	t.Helper()
	slices, err := dsym.Slices(readDsymFixture(t, file))
	if err != nil || len(slices) != 1 {
		t.Fatalf("%d slices, %v", len(slices), err)
	}
	ix, err := dsym.Build(context.Background(), slices[0].Data, 0)
	if err != nil {
		t.Fatal(err)
	}
	key := dsymKey(namespace, dsym.UUIDKey(slices[0].UUID), dsymIndexObject)
	if err := store.Put(context.Background(), key, ix.Encode()); err != nil {
		t.Fatal(err)
	}
	return key
}

// nativeStack is a crash in the fixture's arm64 binary loaded at load: the
// store inlined from scale into crash_now (offset 5376), the return
// address in main after its call to crash_now (offset 5436), and a frame
// in a system library without a dSYM.
func nativeStack(load uint64) (stack, images string) {
	stack = fmt.Sprintf("0   crash                          0x%016x 0x%x + 5376\n", load+5376, load) +
		fmt.Sprintf("1   crash                          0x%016x 0x%x + 5436\n", load+5436, load) +
		"2   libsystem_kernel.dylib        0x00000001e4f2a1b0 0x1e4f25000 + 20912"
	images = fmt.Sprintf("%s 0x%x crash\n%s 0x1e4f25000 libsystem_kernel.dylib", dsymArm64UUID, load, systemUUID)
	return stack, images
}

// wantNativeStack is nativeStack(load) symbolicated.
func wantNativeStack(load uint64) string {
	return fmt.Sprintf("0 crash 0x%016x scale (crash.c:8)\n", load+5376) +
		fmt.Sprintf("1 crash 0x%016x crash_now (crash.c:13)\n", load+5376) +
		fmt.Sprintf("2 crash 0x%016x main (crash.c:24)\n", load+5436) +
		"3   libsystem_kernel.dylib        0x00000001e4f2a1b0 0x1e4f25000 + 20912"
}

// nativeLogs builds one native o11y.rum.error record of shop-web. It
// carries no service.version: native stacks are found by UUID.
func nativeLogs(stack, images string) (plog.Logs, plog.LogRecord) {
	ld, lr := errorLogs("EXC_BAD_ACCESS", "KERN_INVALID_ADDRESS at 0x0000000000000000", stack)
	ld.ResourceLogs().At(0).Resource().Attributes().Remove("service.version")
	lr.Attributes().PutStr("o11y.rum.error.source", "crash")
	if images != "" {
		lr.Attributes().PutStr(keyErrorBinaryImages, images)
	}
	return ld, lr
}

func TestSymbolicateNativeRecord(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	s := newTestSymbolicator(store, time.Now)
	var fps []string
	for _, load := range []uint64{0x102a40000, 0x104b28000} {
		stack, images := nativeStack(load)
		ld, lr := nativeLogs(stack, images)
		s.logs(context.Background(), "shop-web", "shop-web", ld)
		if got, want := attrStr(t, lr, keyExcStacktrace), wantNativeStack(load); got != want {
			t.Fatalf("load %#x:\n%s\nwant\n%s", load, got, want)
		}
		if got := attrStr(t, lr, keyErrorBinaryImages); got != images {
			t.Fatalf("binary images changed: %q", got)
		}
		fps = append(fps, attrStr(t, lr, keyErrorFingerprint))
	}
	if fps[0] != fps[1] || len(fps[0]) != 32 {
		t.Fatalf("fingerprints %q differ across load addresses", fps)
	}
	want := nativeFingerprint("EXC_BAD_ACCESS", "", []nativeOut{
		{frame: true, resolved: true, binary: "crash", function: "scale"},
		{frame: true, resolved: true, binary: "crash", function: "crash_now"},
		{frame: true, resolved: true, binary: "crash", function: "main"},
	})
	if fps[0] != want {
		t.Fatalf("fingerprint %s, want %s", fps[0], want)
	}
}

func TestSymbolicateNativeX8664(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-x86_64.dwarf")
	s := newTestSymbolicator(store, time.Now)
	stack := "0 crash 0x00000001000014f6 0x100000000 + 5366"
	ld, lr := nativeLogs(stack, dsymX8664UUID+" 0x100000000 crash")
	s.logs(context.Background(), "shop-web", "shop-web", ld)
	want := "0 crash 0x00000001000014f6 scale (crash.c:8)\n1 crash 0x00000001000014f6 crash_now (crash.c:13)"
	if got := attrStr(t, lr, keyExcStacktrace); got != want {
		t.Fatalf("%q\nwant %q", got, want)
	}
}

func TestSymbolicateNativeEdgeCases(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	images := dsymArm64UUID + " 0x100000000 crash"
	for name, tc := range map[string]struct{ stack, images, want string }{
		"nothing resolves keeps the stack": {
			stack:  "0   libsystem_kernel.dylib 0x00000001e4f2a1b0 0x1e4f25000 + 20912",
			images: systemUUID + " 0x1e4f25000 libsystem_kernel.dylib",
			want:   "0   libsystem_kernel.dylib 0x00000001e4f2a1b0 0x1e4f25000 + 20912",
		},
		"unparsed lines are kept and not numbered": {
			stack:  "Thread 0 Crashed:\n7 crash 0x0000000100001500 0x100000000 + 5376\n9 crash 0x0000000100000010 0x100000000 + 16",
			images: images,
			want:   "Thread 0 Crashed:\n0 crash 0x0000000100001500 scale (crash.c:8)\n1 crash 0x0000000100001500 crash_now (crash.c:13)\n2 crash 0x0000000100000010 0x100000000 + 16",
		},
		"symbol table name has no file": {
			stack:  "0 crash 0x0000000100001554 0x100000000 + 5460",
			images: images,
			want:   "0 crash 0x0000000100001554 nodebug_helper",
		},
		"falls back to the image name when load addresses differ": {
			stack:  "0 crash 0x0000000100001500 0x1 + 5376",
			images: images,
			want:   "0 crash 0x0000000100001500 scale (crash.c:8)\n1 crash 0x0000000100001500 crash_now (crash.c:13)",
		},
		"frame of no listed image": {
			stack:  "0 other 0x0000000100001500 0x2 + 5376",
			images: images,
			want:   "0 other 0x0000000100001500 0x2 + 5376",
		},
		"lower-case uuid without dashes": {
			stack:  "0 crash 0x0000000100001500 0x100000000 + 5376",
			images: strings.ToLower(strings.ReplaceAll(dsymArm64UUID, "-", "")) + " 0x100000000 crash",
			want:   "0 crash 0x0000000100001500 scale (crash.c:8)\n1 crash 0x0000000100001500 crash_now (crash.c:13)",
		},
	} {
		t.Run(name, func(t *testing.T) {
			s := newTestSymbolicator(store, time.Now)
			ld, lr := nativeLogs(tc.stack, tc.images)
			s.logs(context.Background(), "shop-web", "shop-web", ld)
			if got := attrStr(t, lr, keyExcStacktrace); got != tc.want {
				t.Fatalf("%q\nwant %q", got, tc.want)
			}
			if fp := attrStr(t, lr, keyErrorFingerprint); len(fp) != 32 {
				t.Fatalf("fingerprint %q", fp)
			}
		})
	}
}

func TestSymbolicateNativeNeedsANamespace(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	s := newTestSymbolicator(store, time.Now)
	stack, images := nativeStack(0x100000000)
	ld, lr := nativeLogs(stack, images)
	s.logs(context.Background(), "a/b", "", ld)
	if got := attrStr(t, lr, keyExcStacktrace); got != stack {
		t.Fatalf("symbolicated without a namespace: %q", got)
	}
	if n := totalReads(store); n != 0 {
		t.Fatalf("%d store reads", n)
	}
	if fp := attrStr(t, lr, keyErrorFingerprint); len(fp) != 32 {
		t.Fatalf("fingerprint %q", fp)
	}
}

func TestSymbolicateNativeTruncatesToValueCap(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	s := newSymbolicator(store, testSymCfg, symbolicatorDeps{maxValueLen: 100})
	stack, images := nativeStack(0x100000000)
	ld, lr := nativeLogs(stack, images)
	s.logs(context.Background(), "shop-web", "shop-web", ld)
	got := attrStr(t, lr, keyExcStacktrace)
	if len(got) > 100 || !strings.HasPrefix(got, "0 crash 0x0000000100001500 scale (crash.c:8)\n") || strings.HasSuffix(got, "\n") {
		t.Fatalf("%d bytes: %q", len(got), got)
	}
}

// TestSymbolicateNativeBudget checks a batch naming many unknown UUIDs
// starts at most maxLoadsPerBatch store reads, reads each image at most
// once, and that a second batch finds the loaded index in the cache.
func TestSymbolicateNativeBudget(t *testing.T) {
	store := newMemStore()
	indexKey := putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	s := newTestSymbolicator(store, time.Now)
	ld := plog.NewLogs()
	records := ld.ResourceLogs().AppendEmpty().ScopeLogs().AppendEmpty().LogRecords()
	// The known image first, three times, then 20 unknown ones.
	for range 3 {
		lr := records.AppendEmpty()
		stack, images := nativeStack(0x100000000)
		lr.Attributes().PutStr(keyExcStacktrace, stack)
		lr.Attributes().PutStr(keyErrorBinaryImages, images)
	}
	for i := range 20 {
		lr := records.AppendEmpty()
		lr.Attributes().PutStr(keyEventName, eventRUMError)
		lr.Attributes().PutStr(keyExcStacktrace, fmt.Sprintf("0 lib%d 0x0000000100001500 0x100000000 + 5376", i))
		lr.Attributes().PutStr(keyErrorBinaryImages, fmt.Sprintf("%08X-0000-0000-0000-000000000000 0x100000000 lib%d", i, i))
	}
	s.logs(context.Background(), "shop-web", "shop-web", ld)
	if n := totalReads(store); n > maxLoadsPerBatch {
		t.Fatalf("%d store reads for one batch", n)
	}
	if n := store.getCount(indexKey); n != 1 {
		t.Fatalf("the fixture index was read %d times", n)
	}
	before := totalReads(store)
	stack, images := nativeStack(0x100000000)
	ld2, lr := nativeLogs(stack, images)
	s.logs(context.Background(), "shop-web", "shop-web", ld2)
	if n := totalReads(store); n != before {
		t.Fatalf("a cached index was read again: %d reads, then %d", before, n)
	}
	if got := attrStr(t, lr, keyExcStacktrace); got != wantNativeStack(0x100000000) {
		t.Fatalf("%q", got)
	}
}

// TestSymbolicateNativeUncacheableIndexIsRememberedTooLarge checks an
// index too large for the cache is read once and then remembered as too
// large, so batches naming its UUID never read and decode it again.
func TestSymbolicateNativeUncacheableIndexIsRememberedTooLarge(t *testing.T) {
	store := newMemStore()
	key := putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	cfg := testSymCfg
	cfg.CacheBytes = 1
	s := newSymbolicator(store, cfg, symbolicatorDeps{})
	ld := plog.NewLogs()
	records := ld.ResourceLogs().AppendEmpty().ScopeLogs().AppendEmpty().LogRecords()
	for range 5 {
		lr := records.AppendEmpty()
		stack, images := nativeStack(0x100000000)
		lr.Attributes().PutStr(keyExcStacktrace, stack)
		lr.Attributes().PutStr(keyErrorBinaryImages, images)
	}
	s.logs(context.Background(), "shop-web", "shop-web", ld)
	stack, _ := nativeStack(0x100000000)
	for range 2 {
		s.logs(context.Background(), "shop-web", "shop-web", ld)
	}
	if n := store.getCount(key); n != 1 {
		t.Fatalf("%d reads of one too large index over three batches", n)
	}
	for i := range records.Len() {
		if got, _ := records.At(i).Attributes().Get(keyExcStacktrace); got.Str() != stack {
			t.Fatalf("record %d resolved through an index too large for the cache: %q", i, got.Str())
		}
	}
}

func TestSymbolicateNativeTally(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	_ = store.Put(context.Background(), dsymKey("shop-web", strings.Repeat("ab", 16), dsymIndexObject), []byte("not an index"))
	s := newTestSymbolicator(store, time.Now)
	stack := "0 crash 0x0000000100001500 0x100000000 + 5376\n" + // hit
		"1 crash 0x0000000100000010 0x100000000 + 16\n" + // unmapped
		"2 sys 0x0000000100000010 0x200000000 + 16\n" + // miss
		"3 broken 0x0000000100000010 0x300000000 + 16\n" + // error
		"4 nowhere 0x0000000100000010 0x400000000 + 16" // skipped: no image
	images := dsymArm64UUID + " 0x100000000 crash\n" + systemUUID + " 0x200000000 sys\n" + strings.Repeat("AB", 16) + " 0x300000000 broken"
	ld, _ := nativeLogs(stack, images)
	tally := frameTally{}
	s.resolve(context.Background(), release{namespace: "shop-web"}, ld.ResourceLogs().At(0).ScopeLogs().At(0).LogRecords().At(0).Attributes(), tally, s.newBudget())
	want := frameTally{frameHit: 1, frameUnmapped: 1, frameMiss: 1, frameError: 1, frameSkipped: 1}
	if fmt.Sprint(tally) != fmt.Sprint(want) {
		t.Fatalf("tally %v, want %v", tally, want)
	}
}

func TestSymbolicateNativeSpanEvent(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	s := newTestSymbolicator(store, time.Now)
	td := ptrace.NewTraces()
	span := td.ResourceSpans().AppendEmpty().ScopeSpans().AppendEmpty().Spans().AppendEmpty()
	ev := span.Events().AppendEmpty()
	ev.SetName("exception")
	stack, images := nativeStack(0x102a40000)
	ev.Attributes().PutStr(keyExcType, "EXC_BAD_ACCESS")
	ev.Attributes().PutStr(keyExcStacktrace, stack)
	ev.Attributes().PutStr(keyErrorBinaryImages, images)
	s.traces(context.Background(), "shop-web", "shop-web", td)
	if got, _ := ev.Attributes().Get(keyExcStacktrace); got.Str() != wantNativeStack(0x102a40000) {
		t.Fatalf("%q", got.Str())
	}
	if _, ok := ev.Attributes().Get(keyErrorFingerprint); !ok {
		t.Fatal("no fingerprint")
	}
}

// TestSymbolicateNativeBatchHoldsNoIndex checks a batch keeps no decoded
// index of its own: an index the shared cache evicts while the batch
// runs is freed, so the cache's byte budget bounds what indexes hold.
func TestSymbolicateNativeBatchHoldsNoIndex(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	putFixtureIndex(t, store, "shop-web", "crash-x86_64.dwarf")
	cfg := testSymCfg
	cfg.CacheMaps = 1
	s := newSymbolicator(store, cfg, symbolicatorDeps{})
	stack := "0 crash 0x0000000100001500 0x100000000 + 5376\n" +
		"1 crash 0x00000002000014f7 0x200000000 + 5367"
	images := dsymArm64UUID + " 0x100000000 crash\n" + dsymX8664UUID + " 0x200000000 crash"
	_, lr := nativeLogs(stack, images)
	budget := s.newBudget()
	s.resolve(context.Background(), release{namespace: "shop-web"}, lr.Attributes(), frameTally{}, budget)
	if got := attrStr(t, lr, keyExcStacktrace); !strings.Contains(got, "0 crash 0x0000000100001500 scale") || !strings.Contains(got, "0x00000002000014f7 scale") {
		t.Fatalf("both binaries should resolve:\n%s", got)
	}
	for key, r := range budget.indexes {
		if r.ix != nil {
			t.Fatalf("the batch holds the index of %s", key)
		}
	}
}

// TestSymbolicateNativeStopsAtTheBatchDeadline checks frames are not
// looked up past the batch's deadline, even in an index the cache holds:
// lookups cost work as store reads do.
func TestSymbolicateNativeStopsAtTheBatchDeadline(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	s := newTestSymbolicator(store, time.Now)
	stack, images := nativeStack(0x100000000)
	warm, _ := nativeLogs(stack, images)
	s.logs(context.Background(), "shop-web", "shop-web", warm)
	_, lr := nativeLogs(stack, images)
	budget := s.newBudget()
	budget.deadline = time.Now().Add(-time.Second)
	tally := frameTally{}
	s.resolve(context.Background(), release{namespace: "shop-web"}, lr.Attributes(), tally, budget)
	if got := attrStr(t, lr, keyExcStacktrace); got != stack {
		t.Fatalf("resolved past the deadline: %q", got)
	}
	if tally[frameHit] != 0 || tally[frameSkipped] != 3 {
		t.Fatalf("tally %v", tally)
	}
}

// TestSymbolicateNativeStopsAtTheValueCap checks frames are looked up
// and formatted only until the output passes the value cap, which
// truncation would cut the rest of anyway.
func TestSymbolicateNativeStopsAtTheValueCap(t *testing.T) {
	store := newMemStore()
	putFixtureIndex(t, store, "shop-web", "crash-arm64.dwarf")
	s := newSymbolicator(store, testSymCfg, symbolicatorDeps{maxValueLen: 100})
	var b strings.Builder
	for i := range testSymCfg.MaxFrames {
		fmt.Fprintf(&b, "%d crash 0x0000000100001500 0x100000000 + 5376\n", i)
	}
	_, lr := nativeLogs(b.String(), dsymArm64UUID+" 0x100000000 crash")
	tally := frameTally{}
	s.resolve(context.Background(), release{namespace: "shop-web"}, lr.Attributes(), tally, s.newBudget())
	if tally[frameHit] > 2 {
		t.Fatalf("%d frames looked up for 100 bytes of output", tally[frameHit])
	}
	if got := attrStr(t, lr, keyExcStacktrace); len(got) > 100 || !strings.HasPrefix(got, "0 crash 0x0000000100001500 scale (crash.c:8)\n") {
		t.Fatalf("%d bytes: %q", len(got), got)
	}
}

// TestIndexLoadsRunOneAtATime checks only one symbol index is read and
// decoded at a time across the gateway: a load of another index while
// one runs is refused as busy, without a store read, and is not
// remembered.
func TestIndexLoadsRunOneAtATime(t *testing.T) {
	store := &gatedFirstGetStore{memStore: newMemStore(), started: make(chan struct{}), release: make(chan struct{})}
	first := putFixtureIndex(t, store.memStore, "shop-web", "crash-arm64.dwarf")
	second := putFixtureIndex(t, store.memStore, "shop-web", "crash-x86_64.dwarf")
	c := newMapCache(store, testSymCfg, 0, time.Now)
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _ = c.getIndex(context.Background(), first)
	}()
	<-store.started
	if _, err := c.getIndex(context.Background(), second); !errors.Is(err, errIndexBusy) {
		t.Fatalf("err %v, want errIndexBusy", err)
	}
	if n := store.getCount(second); n != 0 {
		t.Fatalf("%d store reads of a busy load", n)
	}
	close(store.release)
	<-done
	if ix, err := c.getIndex(context.Background(), second); err != nil || ix == nil {
		t.Fatalf("after the first load: %v, %v", ix, err)
	}
	// A frame whose index is busy is skipped, not counted as an error.
	s := &symbolicator{cache: c, maxFrames: 50, batchBudget: time.Minute}
	c.indexSlot <- struct{}{}
	defer func() { <-c.indexSlot }()
	c.invalidate(second)
	reads := store.getCount(second)
	tally := frameTally{}
	budget := s.newBudget()
	_, lr := nativeLogs("0 crash 0x00000001000014f6 0x100000000 + 5366", dsymX8664UUID+" 0x100000000 crash")
	s.resolve(context.Background(), release{namespace: "shop-web"}, lr.Attributes(), tally, budget)
	if tally[frameSkipped] != 1 {
		t.Fatalf("tally %v", tally)
	}
	// The load was allowed and reached the occupied slot, which refused it
	// without a store read.
	if budget.loads != 1 || store.getCount(second) != reads || !budget.indexes[second].skipped {
		t.Fatalf("the busy path did not run: %d loads, %d reads, %+v", budget.loads, store.getCount(second)-reads, budget.indexes[second])
	}
}

// TestSymbolicateNativeWaitsNoLongerThanTheBatchDeadline checks a cold
// index load holds the batch no longer than its deadline, and its frame
// is then skipped, not resolved after the deadline.
func TestSymbolicateNativeWaitsNoLongerThanTheBatchDeadline(t *testing.T) {
	store := &gatedFirstGetStore{memStore: newMemStore(), started: make(chan struct{}), release: make(chan struct{})}
	putFixtureIndex(t, store.memStore, "shop-web", "crash-arm64.dwarf")
	s := newTestSymbolicator(store, time.Now)
	timer := time.AfterFunc(3*time.Second, func() { close(store.release) })
	defer func() {
		if timer.Stop() {
			close(store.release)
		}
	}()
	budget := s.newBudget()
	budget.deadline = time.Now().Add(100 * time.Millisecond)
	_, lr := nativeLogs("0 crash 0x0000000100001500 0x100000000 + 5376", dsymArm64UUID+" 0x100000000 crash")
	tally := frameTally{}
	start := time.Now()
	s.resolve(context.Background(), release{namespace: "shop-web"}, lr.Attributes(), tally, budget)
	if took := time.Since(start); took > time.Second {
		t.Fatalf("the batch waited %s for a load past its deadline", took)
	}
	if tally[frameSkipped] != 1 || tally[frameHit] != 0 {
		t.Fatalf("tally %v", tally)
	}
}
