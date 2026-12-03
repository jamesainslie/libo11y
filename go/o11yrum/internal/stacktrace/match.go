package stacktrace

import "strings"

// The frame matchers below capture exactly what these expressions do,
// without a regular expression engine, which spent most of
// symbolication's time backtracking (match_test.go keeps the expressions
// and checks the two agree, by table and by fuzzing):
//
//	V8:    ^at (?:(?:async )?(?:new )?(.*?) \()?(.+?):(\d+)(?::(\d+))?\)?$
//	Gecko: ^(.*?)@(.+?):(\d+)(?::(\d+))?$
//
// Both end in a location tail, ":line" or ":line:col" (then ")" for V8)
// at the end of the line, and a tail can start at only two places: the
// colon before the last number, and the colon before the number before
// it. The lazy groups take the shortest text that leaves a tail, so each
// match comes down to finding the first delimiter and the first tail
// after it.

// frameMatch holds the text a frame line's groups capture.
type frameMatch struct {
	function, url, line, column string
}

// frame turns a match into a Frame whose Raw is raw.
func (m frameMatch) frame(raw string) Frame {
	return Frame{Function: m.function, URL: m.url, Line: atoi(m.line), Column: atoi(m.column), Raw: raw}
}

// tails lists where location tails start in s, in ascending order: the
// colon before ":line:col" (when s has two trailing numbers) and the
// colon before the last number. With paren, a closing ")" may follow the
// numbers. n is how many there are, 0 to 2.
type tails struct {
	start [2]int
	// line and column are the captures for each start.
	line, column [2]string
	n            int
}

func findTails(s string, paren bool) tails {
	var t tails
	end := len(s)
	if paren && end > 0 && s[end-1] == ')' {
		end-- // the optional ")" must be taken, or "$" fails on it
	}
	last := digitsBefore(s, end)
	if last == end || last == 0 || s[last-1] != ':' {
		return t // no ":number" at the end
	}
	inner := last - 1 // the colon before the last number
	first := digitsBefore(s, inner)
	if first < inner && first > 0 && s[first-1] == ':' {
		// ":line:col": its tail starts earlier, so it comes first.
		t.start[t.n], t.line[t.n], t.column[t.n] = first-1, s[first:inner], s[last:end]
		t.n++
	}
	t.start[t.n], t.line[t.n] = inner, s[last:end]
	t.n++
	return t
}

// digitsBefore returns where the run of ASCII digits ending at end begins.
func digitsBefore(s string, end int) int {
	i := end
	for i > 0 && s[i-1] >= '0' && s[i-1] <= '9' {
		i--
	}
	return i
}

// after returns the index of the first tail that leaves at least one byte
// for the URL starting at from.
func (t tails) after(from int) (int, bool) {
	for i := range t.n {
		if t.start[i] > from {
			return i, true
		}
	}
	return 0, false
}

// matchV8 matches a V8 frame line such as "at fn (url:1:2)" or
// "at url:1:2". body must hold no newline, which the expression's "."
// never matches; Parse splits on newlines, so its lines hold none.
func matchV8(body string) (frameMatch, bool) {
	rest, ok := strings.CutPrefix(body, "at ")
	if !ok {
		return frameMatch{}, false
	}
	t := findTails(rest, true)
	if t.n == 0 {
		return frameMatch{}, false
	}
	// "fn (url...)". The expression's greedy optional groups try "async "
	// and "new " before going without them, in this order.
	for _, prefix := range []string{"async new ", "async ", "new ", ""} {
		if !strings.HasPrefix(rest, prefix) {
			continue
		}
		fnStart := len(prefix)
		open := strings.Index(rest[fnStart:], " (")
		if open < 0 {
			continue
		}
		urlStart := fnStart + open + len(" (")
		if i, ok := t.after(urlStart); ok {
			return frameMatch{rest[fnStart : fnStart+open], rest[urlStart:t.start[i]], t.line[i], t.column[i]}, true
		}
	}
	// "url...", with no function.
	if i, ok := t.after(0); ok {
		return frameMatch{"", rest[:t.start[i]], t.line[i], t.column[i]}, true
	}
	return frameMatch{}, false
}

// matchGecko matches a Gecko or WebKit frame line such as "fn@url:1:2".
// body must hold no newline, as for matchV8.
func matchGecko(body string) (frameMatch, bool) {
	at := strings.IndexByte(body, '@')
	if at < 0 {
		return frameMatch{}, false
	}
	t := findTails(body, false)
	if i, ok := t.after(at + 1); ok {
		return frameMatch{body[:at], body[at+1 : t.start[i]], t.line[i], t.column[i]}, true
	}
	return frameMatch{}, false
}
