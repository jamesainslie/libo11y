#!/usr/bin/env bash
# ruby-hygiene.sh: fail on debugging leftovers in the Ruby library code.
#
# Usage: ruby-hygiene.sh [DIR]   (DIR defaults to ruby/lib)
#
# It reads every .rb file under DIR, outside generated/ directories, with
# Ruby's own lexer, so a word in a comment, a string, a symbol or a heredoc
# is never a finding. Findings, one line each on stderr as
# FILE:LINE: WHAT in library code:
#   puts, print, printf, putc, pp  a write to standard output, on any receiver
#   p                      as a call, also Kernel.p. A local variable or a
#                          parameter named p, and a method p of another object,
#                          are not findings
#   binding.pry, binding.irb, binding.break, binding.b, debugger, byebug
#   rescue Exception       it also catches SignalException and SystemExit
# A method defined with one of those names is not a finding. Exits 0 with a
# summary line when there are none, 1 when there are findings or a file does
# not parse, and 2 when DIR is not a directory. Needs ruby.
set -euo pipefail

root="${1:-ruby/lib}"
if [[ ! -d "$root" ]]; then
	echo "ruby-hygiene: $root is not a directory" >&2
	exit 2
fi

ruby -rripper - "$root" <<'RUBY'
root = ARGV.fetch(0)
CALLS = %w[puts print printf putc pp debugger byebug].freeze
BREAKPOINTS = %w[pry irb break b].freeze
BLANK = %i[on_sp on_ignored_nl on_comment].freeze

# Token-based findings: rescue ::Exception (Timeout::Exception is another class).
def rescue_findings(tokens)
  code = tokens.reject { |token| BLANK.include?(token[1]) }
  found = []
  code.each_with_index do |(position, type, text), index|
    if type == :on_kw && text == "rescue" && rescues_exception?(code, index + 1)
      found << [position[0], "rescue Exception"]
    end
  end
  found
end

# AST-based findings for forbidden calls and breakpoints. Using the parser AST
# distinguishes local variables and parameters (such as print = 1 or p = 1)
# from method calls, and catches both dot (.) and safe-navigation (&.) calls.
def ast_findings(tree, found = [])
  return found unless tree.is_a?(Array)

  if %i[command fcall vcall].include?(tree[0]) && ident_node?(tree[1])
    name = tree[1][1]
    found << [tree[1][2][0], name] if CALLS.include?(name) || name == "p"
  elsif %i[command_call call].include?(tree[0]) && ident_node?(tree[3])
    name = tree[3][1]
    line = tree[3][2][0]
    if CALLS.include?(name)
      found << [line, name]
    elsif name == "p" && (kernel?(tree[1]) || self_receiver?(tree[1]))
      found << [line, "p"]
    elsif BREAKPOINTS.include?(name) && binding_call?(tree[1])
      found << [line, "binding.#{name}"]
    end
  end
  tree.each { |node| ast_findings(node, found) }
  found
end

def ident_node?(node)
  node.is_a?(Array) && node[0] == :@ident
end

# Returns all possible tail expression nodes of a receiver, unwrapping
# parentheses, begin/rescue/else blocks, and if/unless/ternary expressions so
# receivers from any branch (such as (begin; raise; rescue; binding; end).pry)
# are inspected.
def receiver_tails(node, out = [])
  return out unless node.is_a?(Array)

  case node[0]
  when :paren
    receiver_tails(node[1].last, out) if node[1].is_a?(Array) && !node[1].empty?
  when :begin
    if node[1].is_a?(Array) && node[1][0] == :bodystmt
      body, rescue_clause, else_clause = node[1][1], node[1][2], node[1][3]
      receiver_tails(body.last, out) if body.is_a?(Array) && !body.empty?
      while rescue_clause.is_a?(Array) && rescue_clause[0] == :rescue
        rbody = rescue_clause[3]
        receiver_tails(rbody.last, out) if rbody.is_a?(Array) && !rbody.empty?
        rescue_clause = rescue_clause[4]
      end
      if else_clause.is_a?(Array)
        else_stmts = else_clause[0] == :else ? else_clause[1] : else_clause
        receiver_tails(else_stmts.last, out) if else_stmts.is_a?(Array) && !else_stmts.empty?
      end
    else
      out << node
    end
  when :if, :unless, :elsif
    body, rest = node[2], node[3]
    receiver_tails(body.last, out) if body.is_a?(Array) && !body.empty?
    receiver_tails(rest, out) if rest.is_a?(Array)
  when :else
    receiver_tails(node[1].last, out) if node[1].is_a?(Array) && !node[1].empty?
  when :ifop
    receiver_tails(node[2], out)
    receiver_tails(node[3], out)
  else
    out << node
  end
  out
end

# Whether a receiver node is the constant Kernel or ::Kernel.
def kernel?(node)
  receiver_tails(node).any? do |tail|
    %i[var_ref top_const_ref].include?(tail[0]) && tail[1].is_a?(Array) && tail[1][0] == :@const && tail[1][1] == "Kernel"
  end
end

def self_receiver?(node)
  receiver_tails(node).any? do |tail|
    tail[0] == :var_ref && tail[1].is_a?(Array) && tail[1][0] == :@kw && tail[1][1] == "self"
  end
end

# Whether a receiver node is a call to binding (bare, with parens, or on Kernel).
def binding_call?(node)
  receiver_tails(node).any? do |tail|
    case tail[0]
    when :vcall, :fcall
      ident_node?(tail[1]) && tail[1][1] == "binding"
    when :method_add_arg
      binding_call?(tail[1])
    when :call
      ident_node?(tail[3]) && tail[3][1] == "binding" && (kernel?(tail[1]) || self_receiver?(tail[1]))
    else
      false
    end
  end
end

# Whether the rescue clause that starts at index lists ::Exception itself.
# Timeout::Exception is another class.
def rescues_exception?(code, index)
  while (token = code[index])
    _, type, text = token
    return false if %i[on_nl on_semicolon].include?(type) || (type == :on_op && text == "=>") || (type == :on_kw && text == "then")

    if type == :on_const && text == "Exception"
      scope = code[index - 1]
      owner = code[index - 2]
      namespaced = scope && scope[1] == :on_op && scope[2] == "::" && owner && owner[1] == :on_const
      return true unless namespaced
    end
    index += 1
  end
  false
end

failed = false
files = Dir.glob(File.join(root, "**", "*.rb")).reject { |path| path.split(File::SEPARATOR).include?("generated") }.sort
files.each do |path|
  source = File.read(path)
  tree = Ripper.sexp(source)
  if tree.nil?
    warn "ruby-hygiene: #{path}: does not parse"
    failed = true
    next
  end
  (rescue_findings(Ripper.lex(source)) + ast_findings(tree)).sort.each do |line, what|
    warn "ruby-hygiene: #{path}:#{line}: #{what} in library code"
    failed = true
  end
end
exit 1 if failed

puts "ruby-hygiene: no forbidden constructs in #{files.length} files under #{root}"
RUBY
