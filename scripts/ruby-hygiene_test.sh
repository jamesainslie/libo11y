#!/usr/bin/env bash
# Tests for ruby-hygiene.sh against fixture trees. Needs ruby.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/ruby-hygiene.sh"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

failures=0
fail() {
	echo "FAIL $1" >&2
	failures=$((failures + 1))
}

# tree <name> <path=content>...: writes each file under a new directory and
# prints the directory. \n in content is a newline.
tree() {
	local dir="$work/$1"
	shift
	mkdir -p "$dir"
	local file
	for file in "$@"; do
		mkdir -p "$(dirname "$dir/${file%%=*}")"
		printf '%b\n' "${file#*=}" >"$dir/${file%%=*}"
	done
	printf '%s\n' "$dir"
}

expect_pass() {
	local name="$1"
	shift
	if ! "$script" "$@" >"$work/out" 2>"$work/err"; then
		fail "$name: exited non-zero"
		cat "$work/out" "$work/err" >&2
		return
	fi
	if ! grep -qF "no forbidden constructs" "$work/out"; then
		fail "$name: stdout lacks the summary line"
		cat "$work/out" >&2
		return
	fi
	echo "ok   $name"
}

expect_failure() {
	local name="$1" want_status="$2" want_err="$3"
	shift 3
	local status=0
	"$script" "$@" >"$work/out" 2>"$work/err" || status=$?
	if [[ "$status" -ne "$want_status" ]]; then
		fail "$name: exited $status, want $want_status"
		cat "$work/out" "$work/err" >&2
		return
	fi
	if ! grep -qF -- "$want_err" "$work/err"; then
		fail "$name: stderr lacks \"$want_err\""
		cat "$work/err" >&2
		return
	fi
	echo "ok   $name"
}

expect_failure_all() {
	local name="$1" want_status="$2" dir="$3"
	shift 3
	local status=0
	"$script" "$dir" >"$work/out" 2>"$work/err" || status=$?
	if [[ "$status" -ne "$want_status" ]]; then
		fail "$name: exited $status, want $want_status"
		cat "$work/out" "$work/err" >&2
		return
	fi
	local want_err
	for want_err in "$@"; do
		if ! grep -qF -- "$want_err" "$work/err"; then
			fail "$name: stderr lacks \"$want_err\""
			cat "$work/err" >&2
			return
		fi
	done
	echo "ok   $name"
}

expect_pass "passes clean library code" "$(tree clean 'a.rb=def add(a, b)\n  a + b\nrescue ArgumentError\n  0\nend')"

expect_failure "fails puts" 1 "a.rb:2: puts in library code" "$(tree puts 'a.rb=def f\n  puts "hello"\nend')"
expect_failure "fails puts on a receiver" 1 "a.rb:2: puts in library code" "$(tree io-puts 'a.rb=def f\n  $stdout.puts "hello"\nend')"
expect_failure "fails print" 1 "a.rb:2: print in library code" "$(tree print 'a.rb=def f\n  print "hello"\nend')"
expect_failure "fails print on a receiver" 1 "a.rb:1: print in library code" "$(tree io-print 'a.rb=$stdout.print "hello"')"
expect_failure "fails p with an argument" 1 "a.rb:2: p in library code" "$(tree p-command 'a.rb=def f(value)\n  p value\nend')"
expect_failure "fails p with parentheses" 1 "a.rb:1: p in library code" "$(tree p-call 'a.rb=p(value)')"
expect_failure "fails a bare p" 1 "a.rb:2: p in library code" "$(tree p-bare 'a.rb=def f\n  p\nend')"
expect_failure "fails p on Kernel" 1 "a.rb:1: p in library code" "$(tree p-kernel 'a.rb=Kernel.p value')"
expect_failure "fails p on Kernel with parentheses" 1 "a.rb:1: p in library code" "$(tree p-kernel-call 'a.rb=::Kernel.p(value)')"
expect_failure "fails binding.break" 1 "a.rb:1: binding.break in library code" "$(tree break 'a.rb=binding.break')"
expect_failure "fails binding.b" 1 "a.rb:1: binding.b in library code" "$(tree b 'a.rb=binding.b')"
expect_failure "fails pp" 1 "a.rb:1: pp in library code" "$(tree pp 'a.rb=pp(value)')"
expect_failure "fails binding.pry" 1 "a.rb:2: binding.pry in library code" "$(tree pry 'a.rb=def f\n  binding.pry\nend')"
expect_failure "fails safe-navigation binding&.pry" 1 "a.rb:1: binding.pry in library code" "$(tree safe-pry 'a.rb=binding&.pry')"
expect_failure "fails safe-navigation binding&.break" 1 "a.rb:1: binding.break in library code" "$(tree safe-break 'a.rb=binding&.break(1)')"
expect_failure "fails safe-navigation puts" 1 "a.rb:1: puts in library code" "$(tree safe-puts 'a.rb=$stdout&.puts "hi"')"
expect_failure "fails safe-navigation Kernel&.p" 1 "a.rb:1: p in library code" "$(tree safe-p 'a.rb=Kernel&.p(1)')"
expect_failure "fails parenthesized (binding).pry" 1 "a.rb:1: binding.pry in library code" "$(tree paren-pry 'a.rb=(binding).pry')"
expect_failure "fails begin-wrapped (begin; binding; end).pry" 1 "a.rb:1: binding.pry in library code" "$(tree begin-pry 'a.rb=(begin; binding; end).pry')"
expect_failure "fails rescue-branch binding.pry" 1 "a.rb:1: binding.pry in library code" "$(tree rescue-pry 'a.rb=(begin; raise "x"; rescue RuntimeError; binding; end).pry')"
expect_failure "fails else-branch binding.pry" 1 "a.rb:1: binding.pry in library code" "$(tree else-pry 'a.rb=(begin; Object.new; rescue RuntimeError; Object.new; else; binding; end).pry')"
expect_failure_all "fails if-branch and ternary binding.pry" 1 \
	"$(tree if-pry 'a.rb=(if ok; binding; else; nil; end).pry\n(ok ? binding : nil).pry')" \
	"a.rb:1: binding.pry in library code" "a.rb:2: binding.pry in library code"
expect_failure_all "fails modifier-if and modifier-unless binding.pry" 1 \
	"$(tree mod-pry 'a.rb=(binding if true).pry\n(binding unless false).pry')" \
	"a.rb:1: binding.pry in library code" "a.rb:2: binding.pry in library code"
expect_failure_all "fails rescue-modifier binding.irb and fallback binding.pry" 1 \
	"$(tree rescue-mod-pry 'a.rb=(binding rescue nil).irb\n(foo rescue binding).pry')" \
	"a.rb:1: binding.irb in library code" "a.rb:2: binding.pry in library code"
expect_failure_all "fails boolean and case receiver binding.pry" 1 \
	"$(tree binary-case-pry 'a.rb=(x || binding).pry\n(case y; when 1 then binding; end).pry')" \
	"a.rb:1: binding.pry in library code" "a.rb:2: binding.pry in library code"
expect_failure "fails rescue Object::Exception" 1 "a.rb:3: rescue Exception in library code" \
	"$(tree rescue-object 'a.rb=begin\n  work\nrescue Object::Exception\n  nil\nend')"
expect_failure "reports exact line for multi-line rescue Foo::Exception, Exception" 1 "a.rb:4: rescue Exception in library code" \
	"$(tree rescue-multiline 'a.rb=begin\n  work\nrescue Foo::Exception,\n       Exception => e\n  e\nend')"
expect_failure "fails printf" 1 "a.rb:1: printf in library code" "$(tree printf 'a.rb=printf("%s", x)')"
expect_failure "fails putc" 1 "a.rb:1: putc in library code" "$(tree putc 'a.rb=putc(65)')"
expect_failure "fails parenthesized (::Kernel).p" 1 "a.rb:1: p in library code" "$(tree paren-kernel-p 'a.rb=(::Kernel).p(3)')"
expect_failure "fails self.p" 1 "a.rb:1: p in library code" "$(tree self-p 'a.rb=self.p 1')"
expect_failure "fails binding.irb" 1 "a.rb:1: binding.irb in library code" "$(tree irb 'a.rb=binding.irb')"
expect_failure "fails binding.irb via pattern-matching case in branch" 1 "a.rb:1: binding.irb in library code" \
	"$(tree binding-case-in 'a.rb=(case [1]; in [1] then binding; else Object.new; end).irb')"
expect_failure "fails Object::Kernel.p" 1 "a.rb:1: p in library code" \
	"$(tree object-kernel-p 'a.rb=Object::Kernel.p("debug")')"
expect_failure "fails ::Object::Kernel.binding.irb" 1 "a.rb:1: binding.irb in library code" \
	"$(tree object-kernel-irb 'a.rb=::Object::Kernel.binding.irb')"
expect_failure "fails debugger" 1 "a.rb:1: debugger in library code" "$(tree debugger 'a.rb=debugger')"
expect_failure "fails byebug" 1 "a.rb:1: byebug in library code" "$(tree byebug 'a.rb=byebug')"
expect_failure "fails rescue Exception" 1 "a.rb:3: rescue Exception in library code" \
	"$(tree rescue 'a.rb=begin\n  work\nrescue Exception => e\n  nil\nend')"
expect_failure "fails rescue of a list with Exception" 1 "a.rb:3: rescue Exception in library code" \
	"$(tree rescue-list 'a.rb=begin\n  work\nrescue ArgumentError, ::Exception\n  nil\nend')"
expect_failure_all "reports every finding" 1 "$(tree two 'a.rb=puts 1\npp 2')" \
	"a.rb:1: puts in library code" "a.rb:2: pp in library code"
expect_failure "reads nested directories" 1 "deep/b.rb:1: puts in library code" "$(tree nested 'a.rb=x = 1' 'deep/b.rb=puts 1')"

expect_pass "passes the words in comments, strings, symbols and heredocs" "$(tree words \
	'a.rb=# puts nearly every request in the first bucket\nMSG = "puts pp debugger rescue Exception"\nNAMES = %i[puts pp byebug]\nTEXT = <<~T\n  binding.pry\n  rescue Exception\nT\nx = :puts')"
expect_pass "passes a method that is defined with a listed name" "$(tree def 'a.rb=class Sink\n  def puts(line) = write(line)\nend')"
expect_pass "passes rescue of a namespaced Exception class" "$(tree namespaced 'a.rb=begin\n  work\nrescue Timeout::Exception, MyLib::Exception\n  nil\nend')"
expect_pass "passes inline modifier rescue returning Exception.new" "$(tree rescue-mod 'a.rb=Integer("x") rescue Exception.new("fallback")')"
expect_pass "passes rescue calling a helper with Exception argument" "$(tree rescue-call 'a.rb=begin\n  work\nrescue choose(Exception)\n  nil\nend')"
expect_pass "passes identifiers that only contain a listed name" "$(tree idents 'a.rb=inputs = outputs\nppid = Process.pid\ndebugger_enabled = false')"
expect_pass "passes p as a local variable, a parameter and a method of another object" "$(tree p-var \
	'a.rb=def f(list)\n  p = list.first\n  q = p + 1\n  list.each { |p| q += p }\n  point.p\n  q\nend')"
expect_pass "passes print and puts as local variables or parameters" "$(tree print-var \
	'a.rb=def f(puts)\n  print = 1\n  pp = print + puts\n  pp\nend')"
expect_pass "passes a singleton method that is defined with a listed name" "$(tree def-self 'a.rb=class Sink\n  def self.print(value) = value\n  def self.puts(line)\n    line\n  end\nend')"
expect_pass "skips generated files" "$(tree generated 'spec/generated/tables.rb=puts 1' 'a.rb=x = 1')"

expect_failure "fails on a file that does not parse" 1 "a.rb: does not parse" "$(tree broken 'a.rb=def f(')"
expect_failure "fails on a missing directory" 2 "is not a directory" "$work/nope"

if [[ "$failures" -gt 0 ]]; then
	echo "$failures case(s) failed" >&2
	exit 1
fi
echo "all cases passed"
