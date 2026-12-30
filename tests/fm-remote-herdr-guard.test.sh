#!/usr/bin/env bash
# tests/fm-remote-herdr-guard.test.sh - the fm-remote launch agent's guard.
#
# Drives the real bin/fm-remote-herdr-guard.sh (and the owner library it
# sources) against a fake herdr CLI, a fake lsof that names a real holder
# process as the session-socket owner, and real holder processes whose
# environment and ancestry carry the birth markers the guard reads. It pins
# the decision table: no server -> start; an Aqua-born owner -> leave it; an
# SSH-born or unprovable owner -> stop it, wait for the socket, and start, but
# only on a start the operator's --fix authorized, else leave it. It also pins
# the opt-in detached start (config/remote-herdr-detached-server) and that every
# other setting state starts the server exactly as without the file. Nothing
# here touches the runner's own herdr servers, launch agents, or login
# session, and no live harness guard applies: the verdict comes from process
# environment and ancestry, which are kernel facts rather than vendor output.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (the guard parses herdr's JSON, and jq is the holder process)"; exit 0; }
command -v mkfifo >/dev/null 2>&1 || { echo "skip: mkfifo not found (holder processes block on a fifo)"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-remote-herdr-guard)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
HOLDER_PIDS=()
HOLDER_FD=5
trap 'if [ "${#HOLDER_PIDS[@]}" -gt 0 ]; then kill "${HOLDER_PIDS[@]}" 2>/dev/null || true; fi; fm_test_cleanup || true' EXIT

GUARD="$ROOT/bin/fm-remote-herdr-guard.sh"
JQ=$(command -v jq)
HOLDER_JQ=$(fm_test_nonplatform_binary "$JQ" "$TMP_ROOT") ||
  fail "cannot build a non-platform jq holder on this host"
SESSION=fm-remote

# The guard must see only the fixture and the system tools it really needs,
# so a case can also present a host with NO lsof.
TOOLS="$TMP_ROOT/tools"
mkdir -p "$TOOLS"
for tool in ps awk sed grep tr dirname basename sleep cat cp mv rm env bash sh id head; do
  real=$(command -v "$tool") || fail "test host lacks $tool"
  ln -sf "$real" "$TOOLS/$tool"
done
ln -sf "$JQ" "$TOOLS/jq"
FAKE="$TMP_ROOT/fake"
mkdir -p "$FAKE"
cat > "$FAKE/lsof" <<'SH'
#!/usr/bin/env bash
# Prints the -F pn shape for every pid listed in the owner file.
[ -f "$FM_FAKE_SOCKET_OWNER" ] || exit 0
while IFS= read -r pid; do
  [ -n "$pid" ] || continue
  printf 'p%s\n' "$pid"
  printf 'n%s\n' "$FM_FAKE_HERDR_SOCKET"
done < "$FM_FAKE_SOCKET_OWNER"
SH
cat > "$FAKE/launchctl" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = print ] || exit 0
domain=${2:-}
scope=${domain%%/*}
label=${domain#*/}
label=${label#*/}
state="$FM_FAKE_STATE/launchctl-$scope-$label"
[ -f "$state" ] || exit 113
cat "$state"
SH
cat > "$FAKE/herdr" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_FAKE_HERDR_LOG"
running=$(cat "$FM_FAKE_HERDR_RUNNING" 2>/dev/null || printf 'false')
case "$*" in
  "status --json --session "*)
    if [ -f "$FM_FAKE_STATE/release-after" ]; then
      left=$(cat "$FM_FAKE_STATE/release-after")
      if [ "$left" -gt 0 ]; then
        printf '%s\n' "$((left - 1))" > "$FM_FAKE_STATE/release-after"
      else
        rm -f "$FM_FAKE_STATE/release-after"
        printf 'false\n' > "$FM_FAKE_HERDR_RUNNING"
        running=false
      fi
    fi
    printf '{"server":{"running":%s,"socket":"%s","version":"0.9.0"},"client":{"version":"0.9.0"}}\n' \
      "$running" "$FM_FAKE_HERDR_SOCKET"
    ;;
  "server stop --session "*)
    if [ -f "$FM_FAKE_STATE/stop-ignored" ]; then
      exit 0
    elif [ -f "$FM_FAKE_STATE/stop-releases-after" ]; then
      cp "$FM_FAKE_STATE/stop-releases-after" "$FM_FAKE_STATE/release-after"
    else
      printf 'false\n' > "$FM_FAKE_HERDR_RUNNING"
    fi
    ;;
  "server --session "*)
    printf 'pid=%s session=%s\n' "$$" "${3:-}" > "$FM_FAKE_STATE/started"
    # Only the detached-start cases write a serve file; without one the server
    # returns at once.
    serve=$(cat "$FM_FAKE_STATE/serve" 2>/dev/null || true)
    [ -z "$serve" ] || ps -o ppid=,stat= -p "$$" > "$FM_FAKE_STATE/process"
    case "$serve" in
      exit*) exit "${serve#exit }" ;;
      hold) exec "$FM_HOLDER_JQ" . "$FM_FAKE_STATE/serve.fifo" ;;
      graceful) trap 'exit 0' TERM ;;
      stubborn) trap '' TERM ;;
      *) exit 0 ;;
    esac
    printf 'ready\n' > "$FM_FAKE_STATE/ready"
    while :; do sleep 0.1; done
    ;;
esac
exit 0
SH
chmod +x "$FAKE/lsof" "$FAKE/launchctl" "$FAKE/herdr"
cp "$FAKE/lsof" "$TMP_ROOT/lsof.fake"

# hold <marker-env...> -> HOLDER_PID: a real non-platform process (jq blocked
# on a fifo this test keeps open) whose environment is exactly the markers.
hold() {
  local fifo="$TMP_ROOT/holder-$HOLDER_FD.fifo"
  rm -f "$fifo"
  mkfifo "$fifo"
  # Open read-write so this never blocks on the reader; the holder sees EOF
  # only when the descriptor closes at exit.
  eval "exec ${HOLDER_FD}<>\"\$fifo\""
  env -i "$@" "$HOLDER_JQ" . "$fifo" &
  HOLDER_PID=$!
  HOLDER_PIDS+=("$HOLDER_PID")
  HOLDER_FD=$((HOLDER_FD + 1))
}

# hold_under <argv0> <arg...> -- : a marker-free holder whose PARENT process
# carries the given argv[0] and arguments (the ancestry the guard inspects).
hold_under() {
  local argv0=$1 fifo="$TMP_ROOT/holder-$HOLDER_FD.fifo" pidfile="$TMP_ROOT/holder-$HOLDER_FD.pid"
  shift
  rm -f "$fifo" "$pidfile"
  mkfifo "$fifo"
  eval "exec ${HOLDER_FD}<>\"\$fifo\""
  ( export FM_HOLDER_JQ="$HOLDER_JQ" FM_HOLDER_FIFO="$fifo" FM_HOLDER_PIDFILE="$pidfile"
    exec -a "$argv0" bash -c 'env -i FM_HOLDER=1 "$FM_HOLDER_JQ" . "$FM_HOLDER_FIFO" & printf "%s\n" "$!" > "$FM_HOLDER_PIDFILE"; wait' "$@" ) &
  HOLDER_PIDS+=("$!")
  HOLDER_FD=$((HOLDER_FD + 1))
  local i=0
  while [ ! -s "$pidfile" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$pidfile" ] || fail "holder under $argv0 did not report its pid"
  HOLDER_PID=$(cat "$pidfile")
  HOLDER_PIDS+=("$HOLDER_PID")
}

CASE_N=0
new_case() { # [running|stopped]
  CASE_N=$((CASE_N + 1))
  CASE_STATE="$TMP_ROOT/case$CASE_N"
  mkdir -p "$CASE_STATE"
  CASE_LOG="$CASE_STATE/herdr.log"
  : > "$CASE_LOG"
  CASE_RUNNING="$CASE_STATE/running"
  printf '%s\n' "$([ "${1:-running}" = running ] && printf true || printf false)" > "$CASE_RUNNING"
  CASE_OWNER="$CASE_STATE/socket-owner"
  CASE_SOCKET="$CASE_STATE/herdr.sock"
  CASE_PATH="$FAKE:$TOOLS"
}

load_job() { # <gui|user> <label> [pid]
  if [ -n "${3:-}" ]; then
    printf 'pid = %s\n' "$3" > "$CASE_STATE/launchctl-$1-$2"
  else
    printf 'state = running\n' > "$CASE_STATE/launchctl-$1-$2"
  fi
}

guard() { # [extra env assignments...]
  set +e
  GUARD_OUT=$(
    env -i PATH="$CASE_PATH" HOME="$TMP_ROOT" \
      FM_FAKE_STATE="$CASE_STATE" FM_FAKE_HERDR_LOG="$CASE_LOG" FM_FAKE_HERDR_RUNNING="$CASE_RUNNING" \
      FM_FAKE_SOCKET_OWNER="$CASE_OWNER" FM_FAKE_HERDR_SOCKET="$CASE_SOCKET" \
      FM_HOLDER_JQ="$HOLDER_JQ" \
      FM_REMOTE_HERDR_GUARD_STOP_WAIT_TENTHS=8 \
      "$@" "$GUARD" "$FAKE/herdr" "$SESSION" 2>&1
  )
  GUARD_RC=$?
  set -e
}

herdr_calls() { cat "$CASE_LOG"; }
TAKEOVER_MARKER="$TMP_ROOT/.firstmate/remote-herdr-takeover-$SESSION"
# authorize [pid]: construct the doctor/guard two-line authorization protocol.
# shellcheck source=bin/fm-remote-job-lib.sh
. "$ROOT/bin/fm-remote-job-lib.sh"
authorize() {
  local pid=${1:-$$} start
  mkdir -p "${TAKEOVER_MARKER%/*}"
  start=$(fm_remote_job_process_start "$pid") || start=finished-process
  printf '%s\n%s\n' "$pid" "$start" > "$TAKEOVER_MARKER"
}
assert_started() { # <msg>
  [ -f "$CASE_STATE/started" ] || fail "$1"
  assert_grep "session=$SESSION" "$CASE_STATE/started" "the server was started for the wrong session"
}
assert_not_started() { assert_absent "$CASE_STATE/started" "$1"; }
assert_stop_before_start() {
  local calls stop_line start_line
  calls=$(herdr_calls)
  stop_line=$(printf '%s\n' "$calls" | grep -n "^server stop --session $SESSION$" | head -1 | cut -d: -f1)
  start_line=$(printf '%s\n' "$calls" | grep -n "^server --session $SESSION$" | head -1 | cut -d: -f1)
  [ -n "$stop_line" ] || fail "the guard never asked the foreign server to stop"
  [ -n "$start_line" ] || fail "the guard never started its own server"
  [ "$stop_line" -lt "$start_line" ] || fail "the guard started its server before stopping the foreign one"
}

# Prove the holder construction on this host: the environment of a jq holder
# must be readable, or every marker case would be vacuous.
hold FM_PROBE_MARKER=1
PROBE_PID=$HOLDER_PID
sleep 0.2
# shellcheck source=bin/fm-remote-herdr-owner-lib.sh
. "$ROOT/bin/fm-remote-herdr-owner-lib.sh"
probe_env=$(fm_remote_herdr_process_env "$PROBE_PID")
case "$probe_env" in
  *FM_PROBE_MARKER=1*) ;;
  *) fail "this host does not expose a holder's environment (macOS hides platform-binary environments; the jq holder at $HOLDER_JQ must be a non-platform binary): $probe_env" ;;
esac
pass "holder processes expose their environment to the owner library"

# --- no server: the guard becomes the server ---------------------------------

new_case stopped
guard
expect_code 0 "$GUARD_RC" "the guard failed when no server owned the session"
assert_started "the guard did not start the server when none owned the session"
assert_not_contains "$(herdr_calls)" 'server stop' "the guard stopped something when no server owned the session"
assert_contains "$GUARD_OUT" "no server owns session $SESSION" "the guard did not report the empty session"
pass "an empty session is started inside the launch agent"

# --- an Aqua-born owner is left alone ----------------------------------------

hold XPC_SERVICE_NAME=dev.firstmate.herdr.fm-remote
LAUNCHD_PID=$HOLDER_PID
hold XPC_SERVICE_NAME=dev.firstmate.herdr.fm-remote
BACKGROUND_PID=$HOLDER_PID
hold XPC_SERVICE_NAME=0
XPC_ZERO_PID=$HOLDER_PID
hold FM_REMOTE_JOB_ACTIVE=1
WORKER_PID=$HOLDER_PID
hold SSH_CONNECTION='100.102.217.78 51234 100.100.1.2 22' SSH_CLIENT='100.102.217.78 51234 22'
SSH_PID=$HOLDER_PID
hold FM_NOTHING_TO_SEE=1
UNMARKED_PID=$HOLDER_PID
hold_under herdr --session "$SESSION" remote-client-bridge
BRIDGE_CHILD_PID=$HOLDER_PID
hold_under 'sshd-session:' kunchen@notty
SSHD_CHILD_PID=$HOLDER_PID
sleep 0.3

new_case running
printf '%s\n' "$LAUNCHD_PID" > "$CASE_OWNER"
load_job gui dev.firstmate.herdr.fm-remote "$LAUNCHD_PID"
guard
expect_code 0 "$GUARD_RC" "the guard did not exit 0 for a gui-domain launchd owner"
assert_not_started "the guard started a second server over a gui-domain launchd owner"
assert_not_contains "$(herdr_calls)" 'server stop' "the guard stopped a gui-domain launchd owner"
assert_contains "$GUARD_OUT" "pid $LAUNCHD_PID born in the Aqua login session (launchd)" \
  "the guard did not name the launchd owner"

new_case running
printf '%s\n' "$WORKER_PID" > "$CASE_OWNER"
load_job gui dev.firstmate.remote-job
guard
expect_code 0 "$GUARD_RC" "the guard did not exit 0 for the gui-domain worker owner"
assert_not_started "the guard started a second server over a gui-domain worker owner"
assert_not_contains "$(herdr_calls)" 'server stop' "the guard stopped a gui-domain worker owner"
assert_contains "$GUARD_OUT" "pid $WORKER_PID born in the Aqua login session (worker)" \
  "the guard did not name the worker owner"
pass "launchd and worker markers require gui-domain launchctl proof"

# --- a foreign owner is stopped, then the guard becomes the server -----------

new_case running
printf '%s\n' "$BACKGROUND_PID" > "$CASE_OWNER"
load_job gui dev.firstmate.herdr.fm-remote
load_job user dev.firstmate.herdr.fm-remote
authorize
guard
expect_code 0 "$GUARD_RC" "the guard failed to take over a label also loaded in the user domain"
assert_stop_before_start
assert_contains "$GUARD_OUT" "pid $BACKGROUND_PID born outside the Aqua login session (unknown)" \
  "a user-domain label was trusted as Aqua"

new_case running
printf '%s\n' "$XPC_ZERO_PID" > "$CASE_OWNER"
authorize
guard
expect_code 0 "$GUARD_RC" "the guard failed to take over an XPC_SERVICE_NAME=0 owner"
assert_stop_before_start
assert_contains "$GUARD_OUT" "pid $XPC_ZERO_PID born outside the Aqua login session (unknown)" \
  "XPC_SERVICE_NAME=0 was trusted as Aqua"

for foreign in "ssh $SSH_PID" "ssh $BRIDGE_CHILD_PID" "ssh $SSHD_CHILD_PID" "unknown $UNMARKED_PID"; do
  new_case running
  printf '%s\n' "${foreign#* }" > "$CASE_OWNER"
  authorize
  guard
  expect_code 0 "$GUARD_RC" "the guard failed to take over from a ${foreign%% *} owner (pid ${foreign#* })"
  assert_stop_before_start
  assert_started "the guard did not start its own server after the ${foreign%% *} owner released the socket"
  assert_contains "$GUARD_OUT" "pid ${foreign#* } born outside the Aqua login session (${foreign%% *})" \
    "the guard did not name the foreign owner and its birth"
done
assert_absent "$TAKEOVER_MARKER" "the guard left its one-shot takeover authorization behind"
pass "background, inherited-XPC, SSH-born, SSH-descended, and unprovable owners are taken over when the operator authorizes it"

# --- without the operator's authorization a foreign owner is left alone -----

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
guard
expect_code 0 "$GUARD_RC" "an unauthorized start over a foreign server did not exit 0, so launchd would respawn it"
assert_not_contains "$(herdr_calls)" 'server stop' "an unauthorized start stopped a foreign server"
assert_not_started "an unauthorized start started a second server"
assert_contains "$GUARD_OUT" "pid $SSH_PID born outside the Aqua login session (ssh); leaving it alone" \
  "the guard did not report leaving the foreign server alone"

# A reused PID is modeled deterministically by pairing a live PID with a
# different start identity. The authorization contract requires both to match;
# PID-only acceptance would stop this foreign server.
for start in stale-process-start ''; do
  new_case running
  printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
  mkdir -p "${TAKEOVER_MARKER%/*}"
  printf '%s\n%s\n' "$$" "$start" > "$TAKEOVER_MARKER"
  guard
  expect_code 0 "$GUARD_RC" "a mismatched process identity made the guard fail"
  assert_not_contains "$(herdr_calls)" 'server stop' "a live PID revived stale takeover permission"
  assert_not_started "stale takeover permission started a replacement server"
  assert_absent "$TAKEOVER_MARKER" "stale takeover permission was not consumed"
done
pass "a live PID cannot revive a missing or mismatched process-start identity"

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
( exit 0 ) &
DEAD_PID=$!
wait "$DEAD_PID" 2>/dev/null || true
authorize "$DEAD_PID"
guard
expect_code 0 "$GUARD_RC" "a stale authorization made the guard fail"
assert_not_contains "$(herdr_calls)" 'server stop' "an authorization from a finished doctor stopped a foreign server"
assert_absent "$TAKEOVER_MARKER" "a stale authorization was left for a later start to honor"

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
authorize
guard
assert_stop_before_start
: > "$CASE_LOG"
rm -f "$CASE_STATE/started"
printf 'true\n' > "$CASE_RUNNING"
guard
assert_not_contains "$(herdr_calls)" 'server stop' "one authorization took over the session twice"
pass "a login, KeepAlive, or automatic start never takes over a foreign server, and an authorization is honored once"

# --- an owner nobody can prove is treated as foreign -------------------------

new_case running
authorize
guard
expect_code 0 "$GUARD_RC" "the guard failed when lsof listed no owner"
assert_contains "$GUARD_OUT" 'no herdr process could be proven to own' "the guard did not report the unprovable owner"
assert_stop_before_start
pass "a running session with no provable owner is taken over rather than trusted"

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
rm -f "$FAKE/lsof"
authorize
guard
cp "$TMP_ROOT/lsof.fake" "$FAKE/lsof"
chmod +x "$FAKE/lsof"
expect_code 0 "$GUARD_RC" "the guard failed when lsof was absent"
assert_contains "$GUARD_OUT" 'lsof does not resolve' "the guard did not report the missing lsof"
assert_stop_before_start
pass "a host without lsof cannot prove an Aqua birth, so the session is taken over"

# --- a foreign owner that keeps the socket makes the guard fail for a retry --

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
touch "$CASE_STATE/stop-ignored"
authorize
guard
expect_code 1 "$GUARD_RC" "the guard did not exit 1 when the foreign server kept its socket"
assert_not_started "the guard started a server while the foreign one still held the socket"
assert_contains "$(herdr_calls)" "server stop --session $SESSION" "the guard never asked the foreign server to stop"
assert_contains "$GUARD_OUT" 'did not release its socket within 8 tenths' "the guard did not report the bounded wait"
pass "a foreign server that never releases the socket yields exit 1 so launchd retries"

# --- the release wait is polled, not assumed ---------------------------------

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
printf '3\n' > "$CASE_STATE/stop-releases-after"
authorize
guard
expect_code 0 "$GUARD_RC" "the guard gave up on a server that released its socket after a few polls"
assert_started "the guard did not start after the delayed release"
assert_contains "$GUARD_OUT" 'released its socket after' "the guard did not report the observed release"
[ "$(grep -c "^status --json --session $SESSION$" "$CASE_LOG")" -ge 4 ] \
  || fail "the guard did not keep polling the session status until the socket was released"
pass "the guard starts as soon as the foreign server releases the socket"

# --- the opt-in detached start -----------------------------------------------

# The setting lives under the guard's own code root, so these cases run the real
# scripts from a private root rather than writing config/ in this checkout.
DETACHED_ROOT="$TMP_ROOT/detached-root"
mkdir -p "$DETACHED_ROOT/bin" "$DETACHED_ROOT/config"
for script in "$ROOT"/bin/fm-remote-*.sh; do ln -s "$script" "$DETACHED_ROOT/bin/"; done
SETTING="$DETACHED_ROOT/config/remote-herdr-detached-server"
PERL_TOOLS="$TMP_ROOT/perl-tools"
mkdir -p "$PERL_TOOLS"
REAL_PERL=$(command -v perl) || fail "test host lacks perl"
ln -s "$REAL_PERL" "$PERL_TOOLS/perl"
DETACHED_LABEL=dev.firstmate.herdr.fm-remote

# detached_guard <platform> [path]: start the private root's guard as a direct
# child, the way launchd runs it, leaving GUARD_PID and $CASE_STATE/out.
detached_guard() {
  env -i PATH="${2:-$PERL_TOOLS:$CASE_PATH}" HOME="$TMP_ROOT" XPC_SERVICE_NAME="$DETACHED_LABEL" \
    FM_REMOTE_JOB_PLATFORM_OVERRIDE="$1" \
    FM_FAKE_STATE="$CASE_STATE" FM_FAKE_HERDR_LOG="$CASE_LOG" FM_FAKE_HERDR_RUNNING="$CASE_RUNNING" \
    FM_FAKE_SOCKET_OWNER="$CASE_OWNER" FM_FAKE_HERDR_SOCKET="$CASE_SOCKET" FM_HOLDER_JQ="$HOLDER_JQ" \
    FM_REAL_PERL="$REAL_PERL" \
    "$DETACHED_ROOT/bin/fm-remote-herdr-guard.sh" "$FAKE/herdr" "$SESSION" > "$CASE_STATE/out" 2>&1 &
  GUARD_PID=$!
  HOLDER_PIDS+=("$GUARD_PID")
}
wait_guard() {
  set +e
  wait "$GUARD_PID" 2>/dev/null
  GUARD_RC=$?
  set -e
  GUARD_OUT=$(cat "$CASE_STATE/out")
}
wait_for_file() { # <file> <msg>
  local i=0
  while [ ! -s "$1" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$1" ] || fail "$2: $(cat "$CASE_STATE/out")"
}
served_pid() { sed -n 's/^pid=\([0-9]*\) .*/\1/p' "$CASE_STATE/started"; }
assert_gone() { # <pid> <msg>
  local i=0
  while kill -0 "$1" 2>/dev/null && [ "$i" -lt 40 ]; do sleep 0.05; i=$((i + 1)); done
  ! kill -0 "$1" 2>/dev/null || fail "$2"
}
ORDINARY_OUT="fm-remote-herdr-guard: no server owns session $SESSION
fm-remote-herdr-guard: starting the herdr server for session $SESSION inside this launch agent (pid GUARD)"
# assert_ordinary_start <msg> [extra log line]: the guard process itself became
# the server and printed exactly the ordinary log.
assert_ordinary_start() {
  local expected=$ORDINARY_OUT
  [ -z "${2:-}" ] || expected="${ORDINARY_OUT%%$'\n'*}
fm-remote-herdr-guard: $2
${ORDINARY_OUT#*$'\n'}"
  expect_code 0 "$GUARD_RC" "$1: the guard failed"
  [ "$(served_pid)" = "$GUARD_PID" ] || fail "$1: the server is not the launch agent's own process"
  [ "$GUARD_OUT" = "${expected/GUARD/$GUARD_PID}" ] || fail "$1: unexpected log: $GUARD_OUT"
}

new_case stopped
rm -f "$SETTING"
detached_guard darwin
wait_guard
assert_ordinary_start "no setting"
printf 'off\n' > "$SETTING"
new_case stopped
detached_guard darwin
wait_guard
assert_ordinary_start "setting off"
printf 'on\n' > "$SETTING"
new_case stopped
detached_guard linux
wait_guard
assert_ordinary_start "setting on outside darwin"
pass "without an enabled setting on darwin the guard process itself becomes the server"

new_case stopped
detached_guard darwin "$CASE_PATH"
wait_guard
assert_ordinary_start "no perl" "$SETTING is on but no perl with setsid resolves; starting the server the ordinary way"
printf 'yes\n' > "$SETTING"
new_case stopped
detached_guard darwin
wait_guard
assert_ordinary_start "unknown word" "$SETTING says neither on nor off; starting the server the ordinary way"
rm -f "$SETTING"
mkdir "$SETTING"
new_case stopped
detached_guard darwin
wait_guard
assert_ordinary_start "unreadable setting" "$SETTING cannot be read; starting the server the ordinary way"
rmdir "$SETTING"
pass "a missing perl and a setting that cannot be read or understood are logged and start the server the ordinary way"

printf 'on\n' > "$SETTING"
FORK_FAIL_TOOLS="$TMP_ROOT/fork-fail-tools"
mkdir -p "$FORK_FAIL_TOOLS"
cat > "$FORK_FAIL_TOOLS/perl" <<'SH'
#!/usr/bin/env bash
if [ "$1" = -MPOSIX=setsid ]; then
  exec "$FM_REAL_PERL" "$@"
fi
[ "$1" = -e ] || exit 99
shift
printf 'injected\n' > "$FM_FAKE_STATE/fork-injected"
exec "$FM_REAL_PERL" -e 'BEGIN { *CORE::GLOBAL::fork = sub { undef } } my $script = shift @ARGV; eval $script; die $@ if $@' "$@"
SH
chmod +x "$FORK_FAIL_TOOLS/perl"
new_case stopped
detached_guard darwin "$FORK_FAIL_TOOLS:$CASE_PATH"
wait_guard
expect_code 1 "$GUARD_RC" "a failed fork did not ask launchd to retry"
assert_grep 'injected' "$CASE_STATE/fork-injected" "the fork failure was not injected"
assert_not_started "a failed fork started an ordinary server"
assert_not_contains "$(herdr_calls)" "server --session $SESSION" "a failed fork called the server"
assert_contains "$GUARD_OUT" 'fm-remote-herdr-guard: fork failed; exiting so launchd retries' \
  "a failed fork did not report why launchd must retry"
pass "a failed fork logs once and exits for launchd to retry without starting an ordinary server"

new_case stopped
printf 'hold\n' > "$CASE_STATE/serve"
mkfifo "$CASE_STATE/serve.fifo"
eval "exec ${HOLDER_FD}<>\"\$CASE_STATE/serve.fifo\""
HOLDER_FD=$((HOLDER_FD + 1))
detached_guard darwin
wait_for_file "$CASE_STATE/process" "the detached server never started"
SERVED=$(served_pid)
HOLDER_PIDS+=("$SERVED")
read -r served_parent served_stat < "$CASE_STATE/process"
[ "$served_parent" = "$GUARD_PID" ] || fail "the launch agent's process is not the detached server's parent"
case "$served_stat" in *s*) ;; *) fail "the detached server does not lead its own session (stat $served_stat)" ;; esac
kill -0 "$GUARD_PID" 2>/dev/null || fail "the guard did not stay as the launch agent's process"
i=0
while ! fm_remote_herdr_process_env "$SERVED" | grep -q '^XPC_SERVICE_NAME=' && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
load_job gui "$DETACHED_LABEL" "$GUARD_PID"
birth=$(PATH="$FAKE:$PATH" FM_FAKE_STATE="$CASE_STATE" fm_remote_herdr_owner_birth "$SERVED")
[ "$birth" = launchd ] || fail "the detached server's birth is $birth, not launchd"
pass "an enabled setting runs the server as its own session leader under the launch agent, still born of launchd"

printf 'true\n' > "$CASE_RUNNING"
printf '%s\n' "$SERVED" > "$CASE_OWNER"
first_guard=$GUARD_PID
rm -f "$CASE_STATE/started"
detached_guard darwin
wait_guard
expect_code 0 "$GUARD_RC" "a second start beside a healthy detached server did not rest"
assert_not_started "a second start beside a healthy detached server started another"
assert_contains "$GUARD_OUT" "pid $SERVED born in the Aqua login session (launchd); nothing to do" \
  "a second start did not recognize the healthy detached server"
GUARD_PID=$first_guard
kill -KILL "$SERVED"
wait_guard
expect_code 137 "$GUARD_RC" "a killed server did not end the launch agent with the same signal"
pass "a second start beside a detached server rests, and a killed server ends the job with its signal"

new_case stopped
printf 'exit 7\n' > "$CASE_STATE/serve"
detached_guard darwin
wait_guard
expect_code 7 "$GUARD_RC" "the launch agent did not end with the server's own exit status"
for serve in graceful:0 stubborn:137; do
  new_case stopped
  printf '%s\n' "${serve%:*}" > "$CASE_STATE/serve"
  detached_guard darwin
  wait_for_file "$CASE_STATE/ready" "the ${serve%:*} server never became ready"
  HOLDER_PIDS+=("$(served_pid)")
  kill -TERM "$GUARD_PID"
  wait_guard
  expect_code "${serve#*:}" "$GUARD_RC" "TERM on a ${serve%:*} server ended the launch agent with the wrong status"
  assert_gone "$(served_pid)" "TERM on the launch agent left the ${serve%:*} server running"
done
rm -f "$SETTING"
pass "the launch agent passes on the exit status, and TERM ends even a server that ignores it"

# --- usage errors never touch a server ---------------------------------------

new_case running
set +e
env -i PATH="$CASE_PATH" "$GUARD" "$FAKE/herdr" >/dev/null 2>&1
rc=$?
set -e
expect_code 2 "$rc" "a missing session argument was not a usage error"
set +e
env -i PATH="$CASE_PATH" "$GUARD" "$TMP_ROOT/no-such-herdr" "$SESSION" >/dev/null 2>&1
rc=$?
set -e
expect_code 1 "$rc" "a non-executable herdr path was not refused"
[ ! -s "$CASE_LOG" ] || fail "a refused invocation still called herdr"
pass "argument errors are refused before any herdr call"
