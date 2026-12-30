#!/usr/bin/env bash
set -u

# shellcheck source=tests/supervision-host-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/supervision-host-helpers.sh"
# shellcheck source=tests/program-start-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/program-start-helpers.sh"

test_recorded_tasks_scan_with_literal_home_paths() {
  local variant suffix home trace polls starts missed=''
  for variant in bracket right_bracket star question; do
    case "$variant" in
      bracket) suffix='[1]' ;;
      right_bracket) suffix=']' ;;
      star) suffix='*' ;;
      question) suffix='?' ;;
    esac
    home=$(make_home "idle-glob-$suffix" attended)
    mkdir -p "$home/state/terminal-outcomes"
    : > "$home/state/.inactive-outcome-reconcile"
    trace="$TMP_ROOT/trace-$variant"
    fm_trace_install "$trace" || fail "fixture: could not trace $variant"
    mkdir -p "$trace/scan-shims"
    cat > "$trace/scan-shims/bash" <<SH
#!/bin/sh
case "\${1:-}:\${2:-}" in
  */fm-inactive-reconcile.sh:scan) printf 'scan\n' >> "$trace/scan-starts" ;;
esac
exec "$trace/shims/bash" "\$@"
SH
    chmod +x "$trace/scan-shims/bash"
    FM_POLL=1 BASH_ENV="$trace/bash-env" PATH="$trace/scan-shims:$trace/shims:$PATH" start_host "$home"
    wait_until_deadline 60 test -e "$home/state/.last-watcher-beat" \
      || fail "fixture: $variant watcher never completed its first poll"
    : > "$trace/log"
    : > "$trace/scan-starts"
    sleep 4
    polls=$(awk -F '\t' '$1 == "fm-watch.sh" && $2 == "touch" { n++ } END { print n + 0 }' "$trace/log")
    starts=$(wc -l < "$trace/scan-starts")
    [ "$polls" -ge 2 ] || fail "fixture: $variant watcher did not poll twice"
    printf 'case=%s scans=%s polls=%s\n' "$variant" "$starts" "$polls"
    [ "$starts" -ge 2 ] || missed="$missed $variant"
    stop_home_processes "$home"
  done
  [ -z "$missed" ] || fail "recorded tasks missed per-poll scan in:$missed"
  pass "recorded tasks scan with literal glob characters in the home path"
}

fm_test_run test_recorded_tasks_scan_with_literal_home_paths
