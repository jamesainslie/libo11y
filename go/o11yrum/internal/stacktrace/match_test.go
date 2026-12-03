package stacktrace

import (
	"regexp"
	"strings"
	"testing"
	"time"
)

// The regular expressions the hand-written matchers replace. They stay
// here as the specification: matchV8 and matchGecko must capture exactly
// what they capture, line for line.
var (
	v8FrameSpec    = regexp.MustCompile(`^at (?:(?:async )?(?:new )?(.*?) \()?(.+?):(\d+)(?::(\d+))?\)?$`)
	geckoFrameSpec = regexp.MustCompile(`^(.*?)@(.+?):(\d+)(?::(\d+))?$`)
)

// agree fails the test when a matcher and its specification disagree on
// line.
func agree(t *testing.T, line string) {
	t.Helper()
	for _, c := range []struct {
		name  string
		spec  *regexp.Regexp
		match func(string) (frameMatch, bool)
	}{{"v8", v8FrameSpec, matchV8}, {"gecko", geckoFrameSpec, matchGecko}} {
		want := c.spec.FindStringSubmatch(line)
		got, ok := c.match(line)
		if ok != (want != nil) {
			t.Fatalf("%s %q: matched %v, the expression %v", c.name, line, ok, want != nil)
		}
		if !ok {
			continue
		}
		if g := [4]string{got.function, got.url, got.line, got.column}; g != [4]string{want[1], want[2], want[3], want[4]} {
			t.Fatalf("%s %q: captured %q, the expression %q", c.name, line, g, want[1:])
		}
	}
}

func TestMatchersAgreeWithExpressions(t *testing.T) {
	for _, line := range matcherCases {
		agree(t, line)
	}
}

// matcherCases are lines that probe each choice the expressions make:
// the optional async and new prefixes, the lazy function and URL, colons
// and parentheses inside URLs, the optional column and closing
// parenthesis, and lines that almost match.
var matcherCases = []string{
	"at fn (https://a/b.js:1:2)",
	"at https://a/b.js:1:2",
	"at https://a/b.js:1",
	"at fn (https://a/b.js:1)",
	"at async fn (https://a/b.js:1:2)",
	"at new C (https://a:1/b.js:3:4)",
	"at async new C (https://a/b.js:3:4)",
	"at async https://a/b.js:3:4",
	"at new https://a/b.js:3:4",
	"at async (https://a/b.js:3:4)",
	"at new (https://a/b.js:3:4)",
	"at  (https://a/b.js:3:4)",
	"at fn (a (b) c (https://a/b.js:1:2)",
	"at fn (https://a/b.js:1:2",
	"at https://a/b.js:1:2)",
	"at fn (https://a/b.js:1:2))",
	"at fn (:1:2)",
	"at :1:2",
	"at x:1:2",
	"at fn (x:1:2:3)",
	"at fn (x:12:34:56)",
	"at fn (x:1:)",
	"at fn (x::1)",
	"at fn (x:a:1)",
	"at fn (x:1:a)",
	"at Array.map (<anonymous>)",
	"at eval (eval at f (https://a/b.js:1:2), <anonymous>:3:4)",
	"at Object.<anonymous> (/srv/app.js:10:5)",
	"at fn (https://a/b.js:99999999999999999999:1)",
	"at fn (https://a/b.js:1:2) ",
	"at",
	"at ",
	"at (",
	"at :1",
	"at :",
	"at fn (",
	"at fn ()",
	"at fn (x)",
	"fn@https://a/b.js:1:2",
	"@https://a/b.js:2:15",
	"fn@https://a/b.js:9",
	"a@b@c:1:2",
	"@:1",
	"@x:1",
	"fn@:1:2",
	"fn@x:1:2:3",
	"fn@x:1:2)",
	"[native code]",
	"fn@",
	"@",
	"",
	"x:1:2",
	"at fn (https://a/b.js:1:2)é",
	"at fé (https://é/b.js:1:2)",
	"at fn (https://a/b.js:1:2)\xff",
	"\xffat fn (x:1:2)",
	"at fn (x:1:2)\r",
	"at \x00 (x:1:2)",
	strings.Repeat("at ", 50) + "x:1:2",
	"at " + strings.Repeat(" (", 50) + "x:1:2",
	strings.Repeat("@", 50) + "x:1:2",
}

// FuzzMatchersAgreeWithExpressions checks the matchers against their
// specification on arbitrary lines. CI runs the seed corpus only.
func FuzzMatchersAgreeWithExpressions(f *testing.F) {
	for _, line := range matcherCases {
		f.Add(line)
	}
	f.Fuzz(func(t *testing.T, line string) {
		if strings.Contains(line, "\n") {
			return // Parse splits on newlines, so no line holds one
		}
		agree(t, line)
	})
}

func BenchmarkParse(b *testing.B) {
	stack := "TypeError: Cannot read properties of undefined (reading 'items')\n" +
		strings.Repeat("    at e.value (https://shop.example/assets/index-4f9a1c2b.js:1:48213)\n", 14) +
		"    at HTMLButtonElement.<anonymous> (https://shop.example/assets/vendor-8c1d2e3f.js:2:1187)"
	b.ReportAllocs()
	for b.Loop() {
		_ = Parse(stack, 50)
	}
}

// TestMatchersAreLinear guards against a change that rescans the line per
// candidate delimiter: matching a line 64 times longer must take well
// under 64 squared times as long. The old expressions took about 60 ms on
// a 512 KB line of repeated " (".
func TestMatchersAreLinear(t *testing.T) {
	if testing.Short() {
		t.Skip("timing test")
	}
	for _, unit := range []string{" (", "@", ":1", "async new f (", "9"} {
		small, large := "at "+strings.Repeat(unit, 1<<10), "at "+strings.Repeat(unit, 1<<16)
		cost := func(line string) time.Duration {
			best := time.Duration(1 << 62)
			for range 5 {
				start := time.Now()
				matchV8(line)
				matchGecko(line)
				best = min(best, time.Since(start))
			}
			return best
		}
		cs, cl := cost(small), cost(large)
		// Linear is 64x; allow plenty for timer noise, far below 4096x.
		if cl > 64*16*max(cs, time.Microsecond) {
			t.Errorf("unit %q: %v for 1 Ki repeats, %v for 64 Ki: not linear", unit, cs, cl)
		}
	}
}
