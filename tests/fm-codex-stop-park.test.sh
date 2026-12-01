#!/usr/bin/env bash
# Behavior tests for the native Codex Stop-hook park (bin/fm-codex-stop-park.sh)
# and the two hooks it relies on in the watcher (bin/fm-watch.sh owner-gone
# exit) and the supervision host (bin/fm-supervision-host.sh retained quiet
# boundary).
#
# The hook runs hermetically as a descendant of a fake `codex`: a compiled
# stand-in that stays alive as the session's harness ancestor, so the real
# ancestry walk, session-lock ownership check, and version gate all run. It
# forks bash on the impl script written below, which answers `--version`
# with FM_FAKE_CODEX_VERSION, records `queue` deliveries in the home's
# queue.log (exiting FM_FAKE_CODEX_QUEUE_RC) after refusing as many calls as
# the home's queue-refusals names into queue-refused.log, and otherwise runs
# bash. A plain
# script or bash symlink cannot stand in: the version gate reads the running
# ancestor's own executable (/proc/<pid>/exe on Linux), which must be a
# `codex`-named binary that also answers `--version`.
#
# Each case runs its hooks from one driver script under one fake codex, the
# way every hook of a real session shares one Codex process, and that process
# holds the fixture home's session lock. The arm, session start, and turn-end
# guard are per-suite fixtures in a fixture checkout, so no real watcher arm,
# digest, model, or fleet state is touched; the watcher and host cases run the
# real scripts against a private home.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME and $PPID expand inside the fake codex's driver
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset CLAUDECODE PI_CODING_AGENT FM_PI_HARNESS GROK_AGENT CURSOR_AGENT CURSOR_INVOKED_AS \
  FM_SUPERVISION_ACTOR FM_SUPERVISION_PRIMARY_HARNESS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE \
  FM_CONFIG_OVERRIDE FM_CODEX_PARK_SESSION FM_CODEX_MODEL_FREE_PARK FM_CODEX_PARK_OWNER_PID \
  FM_CODEX_PARK_OWNER_IDENTITY

command -v jq >/dev/null 2>&1 || { echo "skip: jq is required by the Codex park"; exit 0; }
CC_BIN=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
[ -n "$CC_BIN" ] || { echo "skip: no C compiler for the fake codex binary"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-codex-stop-park)
fm_git_identity fmtest fmtest@example.invalid
SESSION_ID=sess-park-1
PAYLOAD='{"session_id":"sess-park-1","stop_hook_active":false}'

# The fake codex binary and its impl script.
FAKE_DIR="$TMP_ROOT/fake-codex"
mkdir -p "$FAKE_DIR/bin"
cat > "$FAKE_DIR/impl.sh" <<'SH'
case "${1:-}" in
  --version)
    printf '%s\n' "${FM_FAKE_CODEX_OUTPUT-codex-cli ${FM_FAKE_CODEX_VERSION:-0.163.0}}"
    exit "${FM_FAKE_CODEX_VERSION_RC:-0}"
    ;;
  queue)
    refusals=$(cat "$FM_HOME/queue-refusals" 2>/dev/null || echo 0)
    if [ "$refusals" -gt 0 ]; then
      echo $((refusals - 1)) > "$FM_HOME/queue-refusals"
      printf '%s\n' "$*" >> "$FM_HOME/queue-refused.log"
      exit 1
    fi
    printf '%s\n' "$*" >> "$FM_HOME/queue.log"
    exit "${FM_FAKE_CODEX_QUEUE_RC:-0}"
    ;;
esac
exec bash "$@"
SH
cat > "$FAKE_DIR/codex.c" <<'C'
#include <stdlib.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
int main(int argc, char **argv) {
  char **args = calloc((size_t)argc + 2, sizeof *args);
  int i, status;
  pid_t pid;
  if (!args) return 127;
  args[0] = "bash";
  args[1] = FAKE_CODEX_IMPL;
  for (i = 1; i < argc; i++) args[i + 1] = argv[i];
  pid = fork();
  if (pid == 0) {
    execvp("bash", args);
    _exit(127);
  }
  if (pid < 0 || waitpid(pid, &status, 0) < 0) return 127;
  return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
C
"$CC_BIN" -DFAKE_CODEX_IMPL="\"$FAKE_DIR/impl.sh\"" -o "$FAKE_DIR/bin/codex" "$FAKE_DIR/codex.c" \
  || fail "could not compile the fake codex binary"
FAKE_CODEX="$FAKE_DIR/bin/codex"

# A plain fixture checkout holding the hook, its libraries, and fixtures for
# the scripts it delegates to.
CODE="$TMP_ROOT/code"
mkdir -p "$CODE/bin"
git init -q "$CODE"
git -C "$CODE" commit -q --allow-empty -m init
: > "$CODE/AGENTS.md"
cp "$ROOT/bin/fm-codex-stop-park.sh" "$ROOT/bin/fm-harness.sh" "$ROOT"/bin/*-lib.sh \
  "$ROOT/bin/fm-supervision-instructions.sh" "$ROOT/bin/fm-operational-input.sh" \
  "$ROOT/bin/fm-watch-checkpoint.sh" "$CODE/bin/"
mkdir -p "$CODE/docs"
cp -R "$ROOT/docs/supervision-protocols" "$CODE/docs/"
PARK="$CODE/bin/fm-codex-stop-park.sh"

# The arm fixture reads its behavior from the home: `wake` reports a signal at
# once, `fail` exits 1 with no wake, and `park` reports a signal only once
# arm-hold is removed. Every arm appends its environment's park binding to
# arm-ran.
cat > "$CODE/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'pid=%s model_free=%s owner=%s\n' "$$" "${FM_CODEX_MODEL_FREE_PARK:-}" \
  "${FM_CODEX_PARK_OWNER_PID:-}" >> "$FM_HOME/arm-ran"
case "$(cat "$FM_HOME/arm-mode" 2>/dev/null)" in
  fail)
    printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
    exit 1
    ;;
  park)
    printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
    while [ -e "$FM_HOME/arm-hold" ]; do sleep 0.1; done
    ;;
esac
printf 'signal: fixture-task finished\n'
SH
cat > "$CODE/bin/fm-sessionstart-run.sh" <<'SH'
#!/usr/bin/env bash
cat > "$FM_HOME/sessionstart-payload"
printf '%s\n' "${FM_CODEX_PARK_SESSION:-}" > "$FM_HOME/sessionstart-park-session"
SH
cat > "$CODE/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf 'ran\n' >> "$FM_HOME/turnend-guard-ran"
SH
chmod +x "$CODE"/bin/*.sh

# A home with work under way. $2 = opted-in or plain.
make_home() {  # <name> <opted-in|plain>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config"
  : > "$home/state/fixture-task.meta"
  [ "$2" = plain ] || : > "$home/config/codex-stop-park"
  printf '{"type":"session_meta","payload":{"id":"%s","originator":"codex-tui"}}\n' "$SESSION_ID" \
    > "$home/transcript.jsonl"
  fm_test_track_watcher_state "$home/state"
  printf '%s\n' "$home"
}

# Run driver text under one fake codex that holds the home's session lock.
# PARK, PAYLOAD, and SESSION_ID are available to the driver.
under_codex() {  # <home> <driver> [VAR=VAL ...]
  local home=$1 driver=$2
  shift 2
  env FM_HOME="$home" PARK="$PARK" PAYLOAD="$PAYLOAD" SESSION_ID="$SESSION_ID" "$@" \
    "$FAKE_CODEX" -c 'printf "%s\n" "$PPID" > "$FM_HOME/state/.lock"
'"$driver"
}

# The driver line that registers SESSION_ID the way a native SessionStart
# does, bound to the lock-holding codex.
REGISTER='printf "%s\n%s\n" "$SESSION_ID" "$PPID" > "$FM_HOME/state/.codex-park-session"
'

arm_count() {  # <home>
  if [ -f "$1/arm-ran" ]; then wc -l < "$1/arm-ran" | tr -d '[:space:]'; else printf '0\n'; fi
}

queue_count() {  # <home>
  if [ -f "$1/queue.log" ]; then grep -c '^queue --thread ' "$1/queue.log"; else printf '0\n'; fi
}

outcome() {  # <home>
  jq -r '.outcome // empty' "$1/state/.codex-park.json" 2>/dev/null
}

test_unconfigured_home_keeps_the_foreground_checkpoint() {
  local home out
  home=$(make_home plain plain)
  out=$(under_codex "$home" '
    printf "%s" "{\"session_id\":\"$SESSION_ID\",\"transcript_path\":\"$FM_HOME/transcript.jsonl\"}" \
      | "$PARK" --session-start; echo "session-start=$?"
    '"$REGISTER"'
    "$PARK" --capable; echo "capable=$?"
    printf "%s" "$PAYLOAD" | "$PARK"; echo "stop=$?"
    printf "%s" "$PAYLOAD" | "$PARK" --guard; echo "guard=$?"
    : > "$FM_HOME/config/codex-stop-park"
    "$PARK" --capable; echo "opted-in-capable=$?"
  ' 2>&1)
  assert_contains "$out" "session-start=0" "the session start must still run without the opt-in: $out"
  assert_contains "$(cat "$home/sessionstart-payload")" "\"session_id\":\"$SESSION_ID\"" \
    "the session start must receive the native payload unchanged"
  assert_equals "" "$(cat "$home/sessionstart-park-session")" \
    "a home without the opt-in must not select the park for its session start"
  assert_contains "$out" "capable=1" "a home without the opt-in must not report a capable park: $out"
  assert_contains "$out" "stop=0" "the asynchronous Stop hook must exit at once without the opt-in: $out"
  assert_equals 0 "$(arm_count "$home")" "a home without the opt-in must not arm a park"
  assert_absent "$home/state/.codex-park.lock" "a home without the opt-in must not take the park claim"
  assert_absent "$home/state/.codex-park.json" "a home without the opt-in must not write a park record"
  assert_contains "$out" "guard=0" "the synchronous guard must defer to the turn-end guard without the opt-in: $out"
  assert_equals ran "$(cat "$home/turnend-guard-ran" 2>/dev/null)" "the turn-end guard must run exactly once"
  assert_absent "$home/state/.codex-park-fallback" "a home without the opt-in must not latch a fallback"
  assert_contains "$out" "opted-in-capable=0" "the same session must be capable once opted in, or the gate is untested: $out"
  pass "an unconfigured home keeps the foreground checkpoint and every park hook is inert"
}

test_version_gate_selects_supported_numeric_releases() {
  local home out version expected case_id=0
  for version in 0.163.0 0.164.0 0.165.0 0.166.0 0.167.0 0.163.1 0.166.1 0.1000.0 1.0.0 2.0.1 \
    999999999999999999999999.0.0 0.999999999999999999999999.0 \
    0.162.999 0.99.0 0.0.0 0.163 0.166.0.1 00.166.0 0.0166.0 0.166.00 \
    0.163.0-alpha 0.166.0-alpha.1 1.0.0-rc.1 0.166.0+build unknown ''; do
    case_id=$((case_id + 1))
    case "$case_id" in 1|2|3|4|5|6|7|8|9|10|11|12) expected=0 ;; *) expected=1 ;; esac
    home=$(make_home "version-$case_id" opted-in)
    out=$(under_codex "$home" '
      printf "%s" "{\"session_id\":\"$SESSION_ID\",\"transcript_path\":\"$FM_HOME/transcript.jsonl\"}" \
        | "$PARK" --session-start; echo "session-start=$?"
      "$PARK" --capable; echo "capable=$?"
      '"$REGISTER"'
      "$PARK" --capable; echo "registered-capable=$?"
    ' FM_FAKE_CODEX_OUTPUT="codex-cli $version" 2>&1)
    assert_contains "$out" "session-start=0" "session start under codex-cli $version: $out"
    if [ "$expected" = 0 ]; then
      assert_equals "$SESSION_ID" "$(sed -n 1p "$home/state/.codex-park-session" 2>/dev/null)" \
        "the supported CLI's native session start must register the session"
      assert_equals "$SESSION_ID" "$(cat "$home/sessionstart-park-session")" \
        "the supported CLI's session start must select the park"
      assert_contains "$out" "capable=0" "a supported session must be capable: $out"
      assert_contains "$out" "registered-capable=0" "a registered supported session must be capable: $out"
    else
      assert_equals "" "$(cat "$home/sessionstart-park-session")" \
        "an unsupported CLI's session start must not select the park"
      assert_contains "$out" "capable=1" "an unsupported CLI must not be capable: $out"
      assert_contains "$out" "registered-capable=1" "an unsupported CLI must not be capable even when registered: $out"
    fi
  done
  for version in 'Codex 0.166.0' 'codex-cli v0.166.0' 'codex-cli 0.166.0 extra' $'codex-cli 0.166.0\nwarning' ''; do
    home=$(make_home "bad-output-$case_id" opted-in)
    case_id=$((case_id + 1))
    out=$(under_codex "$home" "$REGISTER"'"$PARK" --capable; echo "capable=$?"' \
      FM_FAKE_CODEX_OUTPUT="$version" 2>&1)
    assert_contains "$out" "capable=1" "malformed output must fail closed: $out"
  done
  home=$(make_home failed-version opted-in)
  out=$(under_codex "$home" "$REGISTER"'"$PARK" --capable; echo "capable=$?"' \
    FM_FAKE_CODEX_VERSION_RC=1 2>&1)
  assert_contains "$out" "capable=1" "a failed version command must fail closed: $out"
  pass "the park admits numeric releases >=0.163.0 and fails closed on other version output"
}

test_single_flight_claim_admits_one_park() {
  local home out park_pid
  home=$(make_home single-flight opted-in)
  printf 'park\n' > "$home/arm-mode"
  : > "$home/arm-hold"
  # Each hook is waited for within a bound, so a second park that wrongly
  # arms fails the case instead of parking on the held arm forever.
  out=$(under_codex "$home" "$REGISTER"'
    bounded_wait() {  # <pid> <label>
      i=0
      while kill -0 "$1" 2>/dev/null && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
      if kill -0 "$1" 2>/dev/null; then
        echo "$2=still-running"; kill "$1"; wait "$1"
      else
        wait "$1"; echo "$2=$?"
      fi
    }
    printf "%s" "$PAYLOAD" | "$PARK" > "$FM_HOME/first.out" 2>&1 &
    first=$!
    i=0
    until [ "$(jq -r ".outcome // empty" "$FM_HOME/state/.codex-park.json" 2>/dev/null)" = waiting ] \
      && [ -s "$FM_HOME/arm-ran" ]; do
      i=$((i + 1)); [ "$i" -lt 200 ] || { echo "first park never armed"; break; }
      sleep 0.05
    done
    echo "first=$first"
    printf "%s" "$PAYLOAD" | "$PARK" &
    bounded_wait "$!" second
    jq -r .pid "$FM_HOME/state/.codex-park.json" > "$FM_HOME/pid-after-second"
    rm -f "$FM_HOME/arm-hold"
    bounded_wait "$first" first-rc
  ' 2>&1)
  park_pid=$(printf '%s\n' "$out" | sed -n 's/^first=//p')
  [ -n "$park_pid" ] || fail "the first park did not start: $out"
  assert_not_contains "$out" "first park never armed" "fixture: $out"
  assert_contains "$out" "second=0" "a second Stop must yield to the live claim: $out"
  assert_equals "$park_pid" "$(cat "$home/pid-after-second")" "a second Stop must not replace the live park's record"
  assert_equals 1 "$(arm_count "$home")" "only one arm may run while a park holds the claim"
  assert_equals "pid=$(sed -n 's/^pid=\([0-9]*\).*/\1/p' "$home/arm-ran") model_free=1 owner=$park_pid" \
    "$(cat "$home/arm-ran")" "the arm must run model-free and bound to the park that owns it"
  assert_contains "$out" "first-rc=0" "the park must deliver its wake and exit cleanly: $out"
  assert_equals delivered "$(outcome "$home")" "the park must record the delivered wake"
  assert_equals 1 "$(queue_count "$home")" "exactly one native queue delivery must be made"
  assert_contains "$(cat "$home/queue.log")" "queue --thread $SESSION_ID --message Firstmate watcher wake: signal: fixture-task finished" \
    "the wake must reach this session's thread"
  assert_absent "$home/state/.codex-park-fallback" "a delivered wake must not latch fallback"
  assert_absent "$home/state/.codex-park.lock" "the park must release its claim on exit"
  pass "the single-flight claim admits one park, which delivers its wake through the native queue"
}

# A park that has delivered a wake still holds the claim until its EXIT
# cleanup. The holder here is that park's state: a live claim and a delivered
# record naming it, released a second after the woken turn's Stop starts.
# The holder records $1 while it holds the claim for $2 seconds, then records
# delivered and releases it, as a park finishing its queue call does.
test_stop_rearms_after_a_delivering_park_releases_its_claim() {
  local held=$1 hold=$2 home out holder
  home=$(make_home "$held-claim" opted-in)
  printf 'wake\n' > "$home/arm-mode"
  cat > "$home/holder.sh" <<'SH'
. "$1/fm-wake-lib.sh"
STATE=$FM_HOME/state
fm_lock_try_acquire "$STATE/.codex-park.lock" || exit 1
held() {
  jq -n --arg session "$SESSION_ID" --argjson pid "$$" --arg outcome "$1" \
    '{session:$session,pid:$pid,at:0,outcome:$outcome}' > "$STATE/.codex-park.json"
}
held "$2"
echo "$$" > "$FM_HOME/holder.pid"
sleep "$3"
held delivered
fm_lock_release "$STATE/.codex-park.lock"
SH
  out=$(under_codex "$home" "$REGISTER"'
    bash "$FM_HOME/holder.sh" "$(dirname "$PARK")" '"$held $hold"' &
    holder=$!
    i=0
    until [ -s "$FM_HOME/holder.pid" ]; do
      i=$((i + 1)); [ "$i" -lt 100 ] || { echo "holder never claimed"; break; }
      sleep 0.05
    done
    printf "%s" "$PAYLOAD" | "$PARK"; echo "stop=$?"
    wait "$holder"; echo "holder=$?"
  ' 2>&1)
  holder=$(cat "$home/holder.pid" 2>/dev/null)
  assert_not_contains "$out" "holder never claimed" "fixture: $out"
  assert_contains "$out" "holder=0" "fixture: the delivering holder must release its claim: $out"
  assert_contains "$out" "stop=0" "the woken turn's Stop must rearm and deliver cleanly: $out"
  assert_equals 1 "$(arm_count "$home")" "the woken turn's Stop must rearm once the delivering park releases its claim"
  assert_equals 1 "$(queue_count "$home")" "the rearmed park must deliver its own wake and no recovery notice"
  assert_equals delivered "$(outcome "$home")" "the rearmed park must record its delivered wake"
  [ "$(jq -r .pid "$home/state/.codex-park.json")" != "$holder" ] \
    || fail "the delivered record must belong to the rearmed park, not the earlier holder"
  pass "a Stop that meets a $held park's claim held ${hold}s waits for its release and rearms"
}

test_failed_queue_delivery_latches_fallback() {
  local home out
  home=$(make_home queue-failure opted-in)
  printf 'wake\n' > "$home/arm-mode"
  # The guard can latch fallback itself, so the latch is read before it runs.
  out=$(under_codex "$home" "$REGISTER"'
    printf "%s" "$PAYLOAD" | "$PARK"; echo "stop=$?"
    cat "$FM_HOME/state/.codex-park-fallback" > "$FM_HOME/latched-after-stop" 2>/dev/null
    printf "%s" "$PAYLOAD" | "$PARK" --guard; echo "guard=$?"
    "$PARK" --capable; echo "capable=$?"
  ' FM_FAKE_CODEX_QUEUE_RC=1 2>&1)
  assert_contains "$out" "stop=1" "a failed queue delivery must fail the park: $out"
  assert_equals delivery-failed "$(outcome "$home")" "the park must record the failed delivery"
  assert_equals "$SESSION_ID" "$(cat "$home/latched-after-stop")" \
    "a failed delivery must latch this session to foreground fallback"
  assert_contains "$out" "guard=2" "the next synchronous Stop must block on the latched fallback: $out"
  assert_contains "$out" "foreground fallback" "the guard must name the fallback: $out"
  assert_absent "$home/turnend-guard-ran" "the latched guard must answer itself rather than defer"
  assert_contains "$out" "capable=1" "a latched session must no longer report a capable park: $out"
  pass "a failed native queue delivery latches the session to foreground fallback"
}

test_latched_fallback_stays_quiet_without_supervision_need() {
  local home out
  home=$(make_home latched-idle opted-in)
  printf '%s' "$SESSION_ID" > "$home/state/.codex-park-fallback"
  rm -f "$home/state/fixture-task.meta"
  out=$(under_codex "$home" "$REGISTER"'
    printf "%s" "$PAYLOAD" | "$PARK" --guard; echo "guard=$?"
  ' 2>&1)
  assert_contains "$out" "guard=0" "a latched session with nothing to supervise must not block Stop: $out"
  assert_equals ran "$(cat "$home/turnend-guard-ran" 2>/dev/null)" "the latched idle guard must defer to the turn-end guard"
  pass "a latched fallback does not force a Stop turn when nothing needs supervision"
}

# A park holds a live arm while supervision stops being needed, with
# state/.wake-queue left <queued|empty>; echoes the Stop hook's exit code.
settle_idle_case() {  # <name> <queued|empty> [VAR=VAL ...]
  local name=$1 queue=$2 home
  shift 2
  home=$(make_home "$name" opted-in)
  printf 'park\n' > "$home/arm-mode"
  : > "$home/arm-hold"
  [ "$queue" = empty ] || printf 'signal: fixture-task finished\n' > "$home/state/.wake-queue"
  under_codex "$home" "$REGISTER"'
    printf "%s" "$PAYLOAD" | "$PARK" &
    park=$!
    i=0
    until [ "$(jq -r ".outcome // empty" "$FM_HOME/state/.codex-park.json" 2>/dev/null)" = waiting ] \
      && [ -s "$FM_HOME/arm-ran" ]; do
      i=$((i + 1)); [ "$i" -lt 200 ] || { echo "park never armed"; break; }
      sleep 0.05
    done
    rm -f "$FM_HOME/state/fixture-task.meta"
    i=0
    while kill -0 "$park" 2>/dev/null && [ "$i" -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
    kill -0 "$park" 2>/dev/null && { echo "park still running"; kill "$park"; }
    wait "$park"; echo "stop=$?"
    rm -f "$FM_HOME/arm-hold"
  ' "$@" > "$home/settle.out" 2>&1
  printf '%s\n' "$home"
}

test_settle_idle_delivers_a_queued_result_once() {
  local home out
  home=$(settle_idle_case settle-queued queued)
  out=$(cat "$home/settle.out")
  assert_not_contains "$out" "park never armed" "fixture: $out"
  assert_not_contains "$out" "park still running" "the park must settle once supervision is no longer needed: $out"
  assert_contains "$out" "stop=0" "a delivered final result must exit cleanly: $out"
  assert_equals delivered "$(outcome "$home")" "the park must record the delivered queued result"
  assert_equals 1 "$(queue_count "$home")" "exactly one native queue delivery must hand over the queued result"
  assert_contains "$(cat "$home/queue.log")" "queue --thread $SESSION_ID --message Firstmate watcher wake: a final result is queued" \
    "the queued result must reach this session's thread"
  assert_absent "$home/state/.codex-park-fallback" "a delivered final result must not latch fallback"
  assert_absent "$home/state/.codex-park.lock" "the settled park must release its claim"
  pass "a queued result left when supervision ends is delivered once and recorded as delivered"
}

test_settle_idle_failed_delivery_latches_fallback() {
  local home out
  home=$(settle_idle_case settle-failed queued FM_FAKE_CODEX_QUEUE_RC=1)
  out=$(cat "$home/settle.out")
  assert_not_contains "$out" "park still running" "the park must settle once supervision is no longer needed: $out"
  assert_contains "$out" "stop=1" "a failed final delivery must fail the park: $out"
  assert_equals delivery-failed "$(outcome "$home")" "the park must record the failed final delivery"
  assert_equals "$SESSION_ID" "$(cat "$home/state/.codex-park-fallback" 2>/dev/null)" \
    "a failed final delivery must latch this session to foreground fallback"
  pass "a failed final delivery of a queued result latches the session to foreground fallback"
}

test_settle_idle_with_an_empty_queue_records_idle() {
  local home out
  home=$(settle_idle_case settle-empty empty)
  out=$(cat "$home/settle.out")
  assert_not_contains "$out" "park still running" "the park must settle once supervision is no longer needed: $out"
  assert_contains "$out" "stop=0" "an idle settle must exit cleanly: $out"
  assert_equals idle "$(outcome "$home")" "an empty queue must record idle"
  assert_equals 0 "$(queue_count "$home")" "an empty queue must make no native queue delivery"
  assert_absent "$home/state/.codex-park-fallback" "an idle settle must not latch fallback"
  pass "an empty queue when supervision ends records idle with no delivery"
}

test_repeated_arm_failure_latches_fallback() {
  local home out
  home=$(make_home arm-failure opted-in)
  printf 'fail\n' > "$home/arm-mode"
  out=$(under_codex "$home" "$REGISTER"'
    printf "%s" "$PAYLOAD" | "$PARK"; echo "stop=$?"
  ' 2>&1)
  assert_contains "$out" "stop=1" "a repeatedly failing arm must fail the park: $out"
  assert_equals 2 "$(arm_count "$home")" "one failed arm must be retried exactly once"
  assert_equals 2 "$(queue_count "$home")" "each arm failure must be reported through the native queue"
  assert_contains "$(cat "$home/queue.log")" "attempt 1/2" "the first failure must be reported as retryable"
  assert_contains "$(cat "$home/queue.log")" "attempt 2/2" "the second failure must be reported"
  assert_equals failed "$(outcome "$home")" "the park must record the repeated failure"
  assert_equals "$SESSION_ID" "$(cat "$home/state/.codex-park-fallback" 2>/dev/null)" \
    "a repeated arm failure must latch this session to foreground fallback"
  pass "a repeated arm failure latches the session to foreground fallback"
}

# The real watcher bound to a park owner that a native teardown kills.
test_watcher_exits_when_its_park_owner_is_gone() {
  local home owner identity watcher i
  home=$(make_home owner-gone plain)
  rm -f "$home/state/fixture-task.meta"
  sleep 60 &
  owner=$!
  identity=$(fm_test_pid_identity "$owner") || fail "could not read the owner's identity"
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_CODEX_PARK_OWNER_PID="$owner" FM_CODEX_PARK_OWNER_IDENTITY="$identity" \
    "$ROOT/bin/fm-watch.sh" > "$home/watch.out" 2> "$home/watch.err" &
  watcher=$!
  sleep 2.5
  kill -0 "$watcher" 2>/dev/null \
    || fail "the watcher must keep running while its park owner lives: $(cat "$home/watch.out" "$home/watch.err")"
  kill "$owner" 2>/dev/null
  wait "$owner" 2>/dev/null
  i=0
  while kill -0 "$watcher" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$watcher" 2>/dev/null; then
    kill "$watcher" 2>/dev/null
    fail "the watcher outlived its park owner"
  fi
  wait "$watcher"
  expect_code 1 "$?" "the owner-gone watcher exit"
  assert_contains "$(cat "$home/watch.err")" "native Codex park owner is gone" "the watcher must name why it exited"
  pass "the watcher exits when the park owner bound to it is gone"
}

# The real host under the model-free Codex owner keeps one watcher across
# repeated quiet boundaries instead of ending its park, and its warm-compaction
# tick follows the restarted clock. The tick interval equals the park interval,
# so a tick left on the old clock never comes due again; the engine record is
# seeded only after a quiet boundary, so its compaction must run on the new
# clock. The engine stub fails, which still counts as an attempted compaction.
test_host_quiet_boundary_retains_the_watcher() {
  local home host first_watcher i key
  home=$(make_home quiet-boundary plain)
  printf 'claude sonnet\n' > "$home/config/supervision-host"
  printf 'idle-seconds=60\nmin-context-tokens=1000\n' > "$home/config/warm-compact"
  mkdir -p "$home/claude/projects/p"
  printf '{"type":"assistant","message":{"usage":{"input_tokens":1,"cache_read_input_tokens":90000,"cache_creation_input_tokens":0}}}\n' \
    > "$home/claude/projects/p/warm-sess.jsonl"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/engine-calls"\nexit 1\n' "$home" > "$home/engine-stub"
  chmod +x "$home/engine-stub"
  env FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SUPERVISION_HOST_PRIMARY=codex FM_SUPERVISION_HOST_PARK_SECONDS=2 FM_CODEX_MODEL_FREE_PARK=1 \
    FM_WARM_COMPACT_TICK=2 CLAUDE_CONFIG_DIR="$home/claude" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$home/engine-stub" \
    "$FAKE_CODEX" -c 'printf "%s\n" "$PPID" > "$FM_HOME/state/.lock"
      printf "%s\n" "$$" > "$FM_HOME/host.pid"
      exec "$1" park' _ "$ROOT/bin/fm-supervision-host.sh" > "$home/host.out" 2> "$home/host.err" &
  i=0
  until [ -s "$home/host.pid" ] && [ -s "$home/state/.watch.lock/pid" ]; do
    i=$((i + 1)); [ "$i" -lt 200 ] || fail "the host never started its watcher: $(cat "$home/host.out" "$home/host.err")"
    sleep 0.05
  done
  host=$(cat "$home/host.pid")
  first_watcher=$(cat "$home/state/.watch.lock/pid")
  i=0
  until grep -q 'quiet-boundary' "$home/state/.supervision-host.log" 2>/dev/null; do
    i=$((i + 1)); [ "$i" -lt 150 ] || fail "the host never logged a quiet boundary: $(cat "$home/host.out")"
    sleep 0.1
  done
  key=$(FM_HOME="$home" bash -c '. "$1"; . "$2"; fm_supervision_host_main_key "$3"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/state") \
    || fail "fixture: no main-session key"
  printf 'engine=claude\nmodel=sonnet\nsession=warm-sess\nkey=%s\nturns=1\nconversation_cost=0\nended=%s\n' \
    "$key" $(($(date +%s) - 600)) > "$home/state/.supervision-host-engine"
  printf 'prompt\n' > "$home/state/.supervision-host-prompt"
  i=0
  until [ "$(grep -c 'quiet-boundary' "$home/state/.supervision-host.log" 2>/dev/null)" -ge 3 ] \
    && grep -q 'warm-compact	engine' "$home/state/.supervision-host.log" 2>/dev/null; do
    i=$((i + 1)); [ "$i" -lt 150 ] || break
    sleep 0.1
  done
  grep -q 'warm-compact	engine	failed' "$home/state/.supervision-host.log" 2>/dev/null \
    || fail "the warm-compaction tick did not run on the clock a quiet boundary restarted: $(cat "$home/state/.supervision-host.log")"
  assert_contains "$(cat "$home/engine-calls" 2>/dev/null)" "/compact" "the compaction must resume the engine conversation"
  kill -0 "$host" 2>/dev/null || fail "the host ended its park at a quiet boundary: $(cat "$home/host.out")"
  [ "$(grep -c 'quiet-boundary' "$home/state/.supervision-host.log" 2>/dev/null)" -ge 3 ] \
    || fail "the host never logged three quiet boundaries: $(cat "$home/state/.supervision-host.log" 2>/dev/null)"
  assert_equals "$first_watcher" "$(cat "$home/state/.watch.lock/pid" 2>/dev/null)" \
    "the same watcher must survive the quiet boundaries"
  kill -0 "$first_watcher" 2>/dev/null || fail "the retained watcher must still be running"
  assert_not_contains "$(cat "$home/host.out")" "cycle boundary" "a quiet boundary must produce no model output"
  kill "$host" 2>/dev/null
  i=0
  while kill -0 "$host" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  pass "the model-free Codex host keeps one watcher across quiet boundaries with no model output and warm-compacts on the restarted clock"
}

# Away and quiet mode. The daemon publishes each escalation digest to
# state/.subsuper-outbox, one <name>.msg per digest, and a consumer claims,
# delivers, then deletes it (bin/fm-escalation-outbox-lib.sh owns that
# contract). PUBLISH is the driver line that publishes one as the daemon does;
# WAIT_PARKED waits for the park to record that it is waiting.
DIGEST='Supervisor escalate (1 event(s)): fixture-task.status: needs-decision merge PR 7'
PUBLISH='(. "$(dirname "$PARK")/fm-escalation-outbox-lib.sh"
  fm_outbox_publish "$FM_HOME/state" "'"$DIGEST"'") || echo "publish failed"
'
WAIT_PARKED='i=0
until [ "$(jq -r ".outcome // empty" "$FM_HOME/state/.codex-park.json" 2>/dev/null)" = waiting ]; do
  i=$((i + 1)); [ "$i" -lt 200 ] || { echo "park never waited"; break; }
  sleep 0.05
done
'
WAIT_STOP='i=0
while kill -0 "$park" 2>/dev/null && [ "$i" -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
kill -0 "$park" 2>/dev/null && { echo "park still running"; kill "$park"; }
wait "$park"; echo "stop=$?"
'

outbox_count() {  # <home> <glob>: digests in the outbox matching the glob
  find "$1/state/.subsuper-outbox" -type f -name "$2" 2>/dev/null | wc -l | tr -d '[:space:]'
}

# What a session reads from the park's <n>th accepted queue message by the
# documented route: the message must be exactly a record-backed operational
# doorbell (docs/supervision-protocols/codex.md step 6), and
# `bin/fm-operational-input.sh open` on the path it names prints the record.
# Prints "<kind>" then the body; fails when the message is anything else.
queued_record() {  # <home> [n]
  local home=$1 message path
  message=$(sed -n "${2:-1}p" "$home/queue.log" 2>/dev/null)
  message=${message#"queue --thread $SESSION_ID --message "}
  printf '%s' "$message" | FM_HOME="$home" "$CODE/bin/fm-operational-input.sh" doorbell-kind || return 1
  path=${message#*"read '"}
  FM_HOME="$home" "$CODE/bin/fm-operational-input.sh" open "${path%%"'"*}"
}

assert_queued_digest() {  # <home> <message>
  local record
  record=$(queued_record "$1") \
    || fail "$2: the queued message is not a doorbell this home's record backs: $(cat "$1/queue.log" 2>/dev/null)"
  assert_equals away-supervisor "$(printf '%s\n' "$record" | sed -n 1p)" "$2: the record must carry the daemon's kind"
  assert_contains "$record" "$DIGEST" "$2"
  assert_not_contains "$(cat "$1/queue.log")" "Supervisor escalate" \
    "$2: the digest must not travel as bare queue text the session could only trust by its wording"
}

test_away_park_delivers_a_published_digest() {
  local home out
  home=$(make_home away-digest opted-in)
  printf 'away\n' > "$home/state/.afk"
  out=$(under_codex "$home" "$REGISTER$PUBLISH"'
    printf "%s" "$PAYLOAD" | "$PARK" &
    park=$!
    '"$WAIT_STOP" FM_OUTBOX_PARK_POLL=0.1 2>&1)
  assert_not_contains "$out" "publish failed" "fixture: $out"
  assert_not_contains "$out" "park still running" "the park must deliver the waiting digest: $out"
  assert_contains "$out" "stop=0" "a delivered digest must exit cleanly: $out"
  assert_equals 1 "$(queue_count "$home")" "exactly one native queue delivery must carry the digest"
  assert_queued_digest "$home" "the daemon's digest must reach this session's thread"
  assert_equals 0 "$(outbox_count "$home" '*.msg*')" \
    "a delivered digest must leave the outbox, where the daemon's last-resort pane attempt would still find it"
  assert_equals 0 "$(arm_count "$home")" "the park must arm no watcher while the daemon owns it"
  assert_equals delivered "$(outcome "$home")" "the park must record the delivered digest"
  assert_absent "$home/state/.codex-park-fallback" "a delivered digest must not latch fallback"
  assert_absent "$home/state/.codex-park.lock" "the park must release its claim on exit"
  pass "an away park claims the daemon's published digest and delivers it through the native queue"
}

test_park_moves_to_the_outbox_when_away_mode_begins() {
  local home out
  home=$(make_home away-begins opted-in)
  printf 'park\n' > "$home/arm-mode"
  : > "$home/arm-hold"
  out=$(under_codex "$home" "$REGISTER"'
    printf "%s" "$PAYLOAD" | "$PARK" &
    park=$!
    i=0
    until [ -s "$FM_HOME/arm-ran" ]; do
      i=$((i + 1)); [ "$i" -lt 200 ] || { echo "park never armed"; break; }
      sleep 0.05
    done
    arm=$(sed -n "s/^pid=\([0-9]*\).*/\1/p" "$FM_HOME/arm-ran")
    printf "away\n" > "$FM_HOME/state/.afk"
    i=0
    while kill -0 "$arm" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
    kill -0 "$arm" 2>/dev/null && echo "arm still running"
    kill -0 "$park" 2>/dev/null || echo "park exited"
    '"$PUBLISH$WAIT_STOP"'
    rm -f "$FM_HOME/arm-hold"
  ' FM_OUTBOX_PARK_POLL=0.1 2>&1)
  assert_not_contains "$out" "park never armed" "fixture: $out"
  assert_not_contains "$out" "publish failed" "fixture: $out"
  assert_not_contains "$out" "arm still running" "the park must stop its watcher arm once the daemon owns the watcher: $out"
  assert_not_contains "$out" "park exited" "the park must keep its claim and wait on the outbox, not go idle: $out"
  assert_not_contains "$out" "park still running" "the park must deliver the digest published after away mode began: $out"
  assert_contains "$out" "stop=0" "a delivered digest must exit cleanly: $out"
  assert_equals 1 "$(arm_count "$home")" "no second arm may start while away"
  assert_equals 1 "$(queue_count "$home")" "only the digest may be delivered; the stopped arm reports no wake"
  assert_queued_digest "$home" "the daemon's digest must reach this session's thread"
  assert_equals 0 "$(outbox_count "$home" '*.msg*')" "a delivered digest must leave the outbox"
  pass "a park holding an arm when away mode begins stops the arm and delivers from the outbox"
}

test_away_park_rearms_when_away_mode_ends() {
  local home out
  home=$(make_home away-ends opted-in)
  printf 'wake\n' > "$home/arm-mode"
  printf 'away\n' > "$home/state/.afk"
  out=$(under_codex "$home" "$REGISTER"'
    printf "%s" "$PAYLOAD" | "$PARK" &
    park=$!
    '"$WAIT_PARKED"'
    [ -e "$FM_HOME/arm-ran" ] && echo "armed while away"
    rm -f "$FM_HOME/state/.afk"
    '"$WAIT_STOP" FM_OUTBOX_PARK_POLL=0.1 2>&1)
  assert_not_contains "$out" "park never waited" "an away park with nothing to deliver must keep waiting: $out"
  assert_not_contains "$out" "armed while away" "the park must arm no watcher while the daemon owns it: $out"
  assert_not_contains "$out" "park still running" "the park must resume once away mode ends: $out"
  assert_contains "$out" "stop=0" "the resumed park must deliver its wake cleanly: $out"
  assert_equals 1 "$(arm_count "$home")" "the park must arm the watcher once away mode ends"
  assert_contains "$(cat "$home/queue.log")" "queue --thread $SESSION_ID --message Firstmate watcher wake: signal: fixture-task finished" \
    "the resumed arm's wake must reach this session's thread"
  pass "an away park with nothing to deliver resumes the watcher arm when away mode ends"
}

# The operating instructions a session receives while away name the path that
# delivers the daemon's digests to it: the Stop hook for a parked session, the
# foreground checkpoint for every other Codex session.
test_away_instructions_name_the_delivering_path() {
  local home out parked plain
  home=$(make_home away-instructions opted-in)
  out=$(under_codex "$home" "$REGISTER"'
    "$(dirname "$PARK")/fm-supervision-instructions.sh" --harness codex --afk 1 > "$FM_HOME/parked.out"
    echo "parked=$?"
    rm -f "$FM_HOME/config/codex-stop-park"
    "$(dirname "$PARK")/fm-supervision-instructions.sh" --harness codex --afk 1 > "$FM_HOME/plain.out"
    echo "plain=$?"
  ' 2>&1)
  assert_contains "$out" "parked=0" "the parked session's instructions must render: $out"
  assert_contains "$out" "plain=0" "the checkpoint session's instructions must render: $out"
  parked=$(cat "$home/parked.out")
  plain=$(cat "$home/plain.out")
  assert_contains "$parked" "Mode: Codex asynchronous Stop-hook-owned supervision." \
    "fixture: the opted-in session must be given the parked protocol"
  assert_contains "$parked" "the Stop hook (bin/fm-codex-stop-park.sh) delivers them" \
    "a parked session must be told its Stop hook delivers the daemon digests"
  assert_contains "$parked" "bin/fm-operational-input.sh open" \
    "a parked session must be told how to verify a queued digest instead of trusting its wording"
  assert_not_contains "$parked" "keep the foreground checkpoint loop running" \
    "a parked session must not be told to run the checkpoint its protocol forbids"
  assert_contains "$plain" "Mode: Codex foreground checkpoint." \
    "fixture: a session without the opt-in must be given the checkpoint protocol"
  assert_contains "$plain" "keep the foreground checkpoint loop running" \
    "a checkpoint session must keep the loop that delivers the daemon digests"
  pass "away instructions name the Stop hook for a parked session and the checkpoint for every other"
}

# The queue refuses one call, as a busy or timed-out `codex queue` does. The
# digest goes back to the outbox and the same park delivers it on its retry.
test_away_park_retries_a_refused_digest_until_delivered() {
  local home out
  home=$(make_home away-queue-refused-once opted-in)
  printf 'away\n' > "$home/state/.afk"
  printf '1\n' > "$home/queue-refusals"
  out=$(under_codex "$home" "$REGISTER$PUBLISH"'
    printf "%s" "$PAYLOAD" | "$PARK" &
    park=$!
    '"$WAIT_STOP" FM_OUTBOX_PARK_POLL=0.1 2>&1)
  assert_not_contains "$out" "publish failed" "fixture: $out"
  assert_equals 1 "$(wc -l < "$home/queue-refused.log" | tr -d '[:space:]')" \
    "fixture: the queue must have refused exactly one delivery"
  assert_not_contains "$out" "park still running" "the park must deliver the digest once the queue accepts it: $out"
  assert_contains "$out" "stop=0" "a digest delivered on the retry must exit cleanly: $out"
  assert_equals 1 "$(queue_count "$home")" "the retry must deliver the digest exactly once"
  assert_queued_digest "$home" "the refused digest must still reach this session's thread"
  assert_equals 0 "$(outbox_count "$home" '*.msg*')" "the delivered digest must leave the outbox"
  assert_equals delivered "$(outcome "$home")" "the park must record the delivered digest"
  assert_absent "$home/state/.codex-park-fallback" "one refused delivery must not end outbox claiming for the session"
  pass "an away park retries a digest the native queue refused once and delivers it"
}

# The queue refuses every call. The park gives up after its retry, the next
# Stop is blocked toward the foreground checkpoint, and that checkpoint (the
# real bin/fm-watch-checkpoint.sh) hands the same digest to the session.
test_away_guard_sends_a_refused_session_to_the_checkpoint_that_delivers() {
  local home out
  home=$(make_home away-queue-unavailable opted-in)
  printf 'away\n' > "$home/state/.afk"
  out=$(under_codex "$home" "$REGISTER$PUBLISH"'
    printf "%s" "$PAYLOAD" | "$PARK" &
    park=$!
    '"$WAIT_STOP"'
    ls "$FM_HOME/state/.subsuper-outbox" > "$FM_HOME/outbox-after-stop"
    printf "%s" "$PAYLOAD" | "$PARK" --guard; echo "guard=$?"
    "$(dirname "$PARK")/fm-watch-checkpoint.sh" --seconds 5 > "$FM_HOME/checkpoint.out" 2>&1
    echo "checkpoint=$?"
  ' FM_OUTBOX_PARK_POLL=0.1 FM_FAKE_CODEX_QUEUE_RC=1 FM_CODEX_WATCH_CHECKPOINT_AWAY=5 2>&1)
  assert_not_contains "$out" "publish failed" "fixture: $out"
  assert_not_contains "$out" "park still running" "a park the queue keeps refusing must stop retrying: $out"
  assert_contains "$out" "stop=1" "a digest the queue keeps refusing must fail the park: $out"
  assert_equals 2 "$(queue_count "$home")" "the park must retry a refused digest exactly once"
  assert_equals delivery-failed "$(outcome "$home")" "the park must record the failed delivery"
  assert_equals 1 "$(grep -c '\.msg$' "$home/outbox-after-stop")" \
    "the refused digest must be back in the outbox, unclaimed: $(cat "$home/outbox-after-stop")"
  assert_equals "$SESSION_ID" "$(cat "$home/state/.codex-park-fallback" 2>/dev/null)" \
    "a repeatedly refused digest must latch this session to the foreground checkpoint"
  assert_contains "$out" "guard=2" "the next Stop of an away session with no claiming park must be blocked: $out"
  assert_contains "$out" "foreground checkpoint" "the blocked Stop must send the session to the foreground checkpoint: $out"
  assert_absent "$home/turnend-guard-ran" "the latched guard must answer itself rather than defer"
  assert_contains "$out" "checkpoint=0" "the foreground checkpoint must return the digest as a wake: $out"
  assert_contains "$(cat "$home/checkpoint.out")" "$DIGEST" "the checkpoint must hand the refused digest to the session"
  assert_equals 0 "$(outbox_count "$home" '*.msg*')" "the digest the checkpoint delivered must leave the outbox"
  pass "a digest the native queue keeps refusing is delivered by the foreground checkpoint the guard demands"
}

# The synchronous guard while away. A live park proves only that the outbox is
# being claimed, so the turn-end guard still judges the daemon; with no park
# owner nothing claims the outbox, so the Stop is blocked.
test_away_guard_requires_a_claiming_park() {
  local home out
  home=$(make_home away-guard opted-in)
  printf 'away\n' > "$home/state/.afk"
  rm -f "$home/state/fixture-task.meta"
  out=$(under_codex "$home" "$REGISTER"'
    printf "%s" "$PAYLOAD" | "$PARK" &
    park=$!
    '"$WAIT_PARKED"'
    printf "%s" "$PAYLOAD" | "$PARK" --guard; echo "live-guard=$?"
    cp "$FM_HOME/turnend-guard-ran" "$FM_HOME/turnend-after-live" 2>/dev/null
    kill "$park"; wait "$park"
    printf "%s" "$PAYLOAD" | "$PARK" --guard; echo "ownerless-guard=$?"
  ' FM_OUTBOX_PARK_POLL=0.1 2>&1)
  assert_not_contains "$out" "park never waited" "fixture: $out"
  assert_contains "$out" "live-guard=0" "an away session with a live park must not be blocked by the park guard: $out"
  assert_equals ran "$(cat "$home/turnend-after-live" 2>/dev/null)" \
    "a live away park must leave the daemon's health to the turn-end guard"
  assert_contains "$out" "ownerless-guard=2" "an away Stop with no park owner must be blocked: $out"
  assert_contains "$out" "foreground checkpoint" "the blocked Stop must send the session to the foreground checkpoint: $out"
  assert_equals "$SESSION_ID" "$(cat "$home/state/.codex-park-fallback" 2>/dev/null)" \
    "an away session with no park owner must latch the foreground checkpoint"
  assert_equals ran "$(cat "$home/turnend-guard-ran" 2>/dev/null)" "the blocking guard must answer itself rather than defer"
  pass "the away guard defers a live park to the turn-end guard and blocks a Stop that no park claims for"
}

test_unconfigured_home_keeps_the_foreground_checkpoint
test_version_gate_selects_supported_numeric_releases
test_single_flight_claim_admits_one_park
test_stop_rearms_after_a_delivering_park_releases_its_claim delivered 1
test_stop_rearms_after_a_delivering_park_releases_its_claim delivering 4
test_failed_queue_delivery_latches_fallback
test_latched_fallback_stays_quiet_without_supervision_need
test_settle_idle_delivers_a_queued_result_once
test_settle_idle_failed_delivery_latches_fallback
test_settle_idle_with_an_empty_queue_records_idle
test_repeated_arm_failure_latches_fallback
test_away_park_delivers_a_published_digest
test_park_moves_to_the_outbox_when_away_mode_begins
test_away_park_rearms_when_away_mode_ends
test_away_park_retries_a_refused_digest_until_delivered
test_away_guard_sends_a_refused_session_to_the_checkpoint_that_delivers
test_away_guard_requires_a_claiming_park
test_away_instructions_name_the_delivering_path
test_watcher_exits_when_its_park_owner_is_gone
test_host_quiet_boundary_retains_the_watcher
