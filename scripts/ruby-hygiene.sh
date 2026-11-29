#!/usr/bin/env bash
# ruby-hygiene.sh: fail on debugging leftovers in the Ruby library code.
#
# Usage: ruby-hygiene.sh [DIR]   (DIR defaults to ruby/lib)
#
# It reads every .rb file under DIR, outside generated/ directories, with
# Ruby's own lexer, so a word in a comment, a string, a symbol or a heredoc
# is never a finding. Findings, one line each on stderr as
# FILE:LINE: WHAT in library code:
#   puts, print, pp        a write to standard output, on any receiver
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
CALLS = %w[puts print pp debugger byebug].freeze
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

def unwrap_paren(node)
  loop do
    if node.is_a?(Array) && node[0] == :paren && node[1].is_a?(Array) && !node[1].empty?
      node = node[1].last
    elsif node.is_a?(Array) && node[0] == :begin && node[1].is_a?(Array) && node[1][0] == :bodystmt &&
          node[1][1].is_a?(Array) && !node[1][1].empty?
      node = node[1][1].last
    else
      break
    end
  end
  node
end

# Whether a receiver node is the constant Kernel or ::Kernel.
def kernel?(node)
  node = unwrap_paren(node)
  node.is_a?(Array) && %i[var_ref top_const_ref].include?(node[0]) && node[1].is_a?(Array) && node[1][0] == :@const && node[1][1] == "Kernel"
end

def self_receiver?(node)
  node = unwrap_paren(node)
  node.is_a?(Array) && node[0] == :var_ref && node[1].is_a?(Array) && node[1][0] == :@kw && node[1][1] == "self"
end

# Whether a receiver node is a call to binding (bare, with parens, or on Kernel).
def binding_call?(node)
  node = unwrap_paren(node)
  return false unless node.is_a?(Array)

  case node[0]
  when :vcall, :fcall
    ident_node?(node[1]) && node[1][1] == "binding"
  when :method_add_arg
    binding_call?(node[1])
  when :call
    ident_node?(node[3]) && node[3][1] == "binding" && (kernel?(node[1]) || self_receiver?(node[1]))
  else
    false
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
