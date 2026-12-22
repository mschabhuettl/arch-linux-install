# Helpers for the tests that read the installer scripts in place of running
# them. Sourced by those tests, which define fail.
# shellcheck shell=bash

# blocks_at FILE LINE: print the headers of the if, loop and case blocks that
# are open at that line of a script, the outermost first, one per line and
# without their indentation. The branch after an else or elif is named by
# that line. Comments and the text of here-documents do not count. A script
# whose blocks do not match up is reported, which also happens with scripts
# that carry an awk program in quotes.
blocks_at() {
  awk -v target="$2" -v name="${1##*/}" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function report() { for (i = 1; i <= depth; i++) print stack[i] }
    NR == target { report(); found = 1 }
    heredoc != "" { if (trim($0) == heredoc) heredoc = ""; next }
    {
      line = trim($0)
      if (line ~ /^#/) next
      if (match(line, /<<-?[ \t]*[\047"]?[A-Za-z_][A-Za-z_0-9]*/) && line !~ /<<</) {
        heredoc = substr(line, RSTART, RLENGTH)
        sub(/^<<-?[ \t]*[\047"]?/, "", heredoc)
      }
      if (line ~ /^(if|for|while|until|case|select)[ \t]/) {
        if (line !~ /;[ \t]*(fi|done|esac)[ \t]*$/) stack[++depth] = line
      } else if (line ~ /[|][ \t]*(while|until|for)[ \t].*;[ \t]*do$/) {
        stack[++depth] = line
      } else if (line ~ /^(elif[ \t]|else$)/) {
        if (depth < 1) { bad = NR; exit }
        stack[depth] = line
      } else if (line ~ /^(fi|done|esac)([ \t;|&)<>]|$)/) {
        if (depth < 1) { bad = NR; exit }
        depth--
      }
    }
    END {
      if (bad || depth != 0) {
        printf "%s: the blocks do not match up near line %d\n", name, bad ? bad : NR > "/dev/stderr"
        exit 1
      }
      if (!found) { printf "%s has no line %s\n", name, target > "/dev/stderr"; exit 1 }
    }' "$1"
}

# top_level FILE LINE WHAT: the line runs on every pass through the script.
# It stands outside every block and is no comment.
top_level() {
  local blocks text
  blocks=$(blocks_at "$1" "$2") || fail "cannot read the blocks of ${1##*/}"
  [[ -z $blocks ]] || fail "${1##*/}: $3 is inside a block: ${blocks//$'\n'/ > }"
  text=$(sed -n "$2p" "$1")
  [[ ! $text =~ ^[[:space:]]*(#|:[[:space:]]) ]] || fail "${1##*/}: $3 is disabled: $text"
}

# inside_block FILE LINE WHAT HEADER...: the line stands directly inside a
# block with one of the headers, which itself stands outside every block.
inside_block() {
  local file=$1 at=$2 what=$3 blocks header
  shift 3
  blocks=$(blocks_at "$file" "$at") || fail "cannot read the blocks of ${file##*/}"
  for header in "$@"; do
    [[ $blocks != "$header" ]] || return 0
  done
  fail "${file##*/}: $what is not inside '$1' but inside: ${blocks//$'\n'/ > }"
}
