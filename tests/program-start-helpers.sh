#!/usr/bin/env bash
# tests/program-start-helpers.sh - count the programs a script tree starts.
#
# fm_trace_install <dir> builds one shim per system command in <dir>/shims plus
# the file <dir>/bash-env. A process tree started with those shims first in PATH
# and with BASH_ENV naming that file appends one "<calling-script>\t<command>"
# line to <dir>/log for every program it starts, then runs the real program.
# <calling-script> is the nearest bash script above the caller. A shell fork
# that runs no program is not counted.
#
# Source this from a test file.
set -u

FM_TRACE_SYSTEM_DIRS="/bin /usr/bin /sbin /usr/sbin"

fm_trace_install() {  # <dir>
  local dir=$1 system path name
  mkdir -p "$dir/shims" || return 1
  : > "$dir/log"
  for system in $FM_TRACE_SYSTEM_DIRS; do
    for path in "$system"/*; do
      name=${path##*/}
      [ -f "$path" ] && [ -x "$path" ] && [ ! -e "$dir/shims/$name" ] || continue
      fm_trace_shim "$dir" "$name" "$path"
    done
  done
  # Tools a machine keeps outside the system directories.
  for name in bash jq node git python3 perl timeout gtimeout; do
    path=$(command -v "$name" 2>/dev/null) || continue
    case "$path" in "$dir"/*) continue ;; esac
    fm_trace_shim "$dir" "$name" "$path"
  done
  chmod +x "$dir"/shims/* || return 1
  # A call by absolute path skips PATH, so route the ones bin/ makes through
  # the shims with functions of the same name.
  {
    for path in /usr/bin/stat /bin/ps /usr/bin/ps /bin/sleep; do
      [ -x "$path" ] || continue
      printf 'function %s { "%s" "$@"; }\n' "$path" "$dir/shims/${path##*/}"
    done
  } > "$dir/bash-env"
}

fm_trace_shim() {  # <dir> <name> <real-path>
  {
    printf '#!/bin/sh\n'
    # shellcheck disable=SC2016 # the shim expands its own variables
    printf 'printf "%%s\\t%%s\\n" "${FM_TRACE_SCRIPT:-none}" "%s" >> "%s/log"\n' "$2" "$1"
    # Every script in bin/ starts through "env bash", so bash's own shim is
    # where the script that makes the next calls is known.
    # shellcheck disable=SC2016
    [ "$2" != bash ] || printf 'case "${1:-}" in ""|-*) ;; *) FM_TRACE_SCRIPT=${1##*/}; export FM_TRACE_SCRIPT ;; esac\n'
    printf 'exec "%s" "$@"\n' "$3"
  } > "$1/shims/$2"
}

fm_trace_count() {  # <dir> [calling-script]
  awk -F '\t' -v script="${2:-}" 'script == "" || $1 == script { n++ } END { print n + 0 }' "$1/log"
}

fm_trace_report() {  # <dir>: starts per calling script, then per command
  awk -F '\t' '{ by[$1]++; cmd[$1 " " $2]++ }
    END { for (s in by) printf "%d\t%s\n", by[s], s; for (c in cmd) printf "%d\t  %s\n", cmd[c], c }' "$1/log" | sort -rn
}
