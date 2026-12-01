#!/usr/bin/env bash
# Live Herdr lab drive: secondmate spawn home export (HEAD vs base).
set -u
ROOT={run-worktree}
EV=~/.no-mistakes/evidence/01M8SKN5ERQ35BKMFSR87VQ15A
unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH HERDR_SESSION
unset FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE
W=$(mktemp -d "$(cd "${TMPDIR:-/tmp}" && pwd -P)/fm-lab.XXXXXX")
echo "world=$W"
HERDR_ORIGINAL_PATH=$PATH
HERDR_LAB_HELPER=$ROOT/bin/fm-herdr-lab.sh
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name fmhome) || exit 1
export HERDR_ORIGINAL_PATH HERDR_LAB_HELPER HERDR_LAB_SESSION
echo "session=$HERDR_LAB_SESSION"
PARENT="$W/parent"
"$ROOT/bin/fm-lab-home.sh" create "$PARENT" >/dev/null || exit 1
printf 'off\n' > "$PARENT/config/herdr-presentation-spaces"
mkdir -p "$W/base" && git -C "$ROOT" archive 40c51c9fa0fa367c7df102ec4fb435be53d1acdc | tar -x -C "$W/base"
FAKEBIN="$W/fakebin"; mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -u
args=("$@")
last=$((${#args[@]} - 1))
flag=$((last - 1))
if [ "${#args[@]}" -ge 2 ] && [ "${args[$flag]}" = --session ] && [ "${args[$last]}" = "$HERDR_LAB_SESSION" ]; then
  unset "args[$last]" "args[$flag]"
fi
set -- "${args[@]}"
for arg in "$@"; do case "$arg" in --session|--session=*) exit 9 ;; esac; done
exec env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"
SH
chmod +x "$FAKEBIN/herdr"

cleanup() {
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" && echo "teardown: ok" || echo "teardown: FAILED"
  find "$W" -type d -exec chmod u+rwx {} + 2>/dev/null
  rm -rf "$W"
  [ ! -e "$W" ] && echo "lab home removed: $W"
}
trap cleanup EXIT

# The Herdr lab server, and so every pane shell it creates, starts with the
# PARENT home exported - the shell the reported faulty launch came from.
FM_HOME="$PARENT" "$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION" || exit 1
lab() { env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"; }

make_mate_home() { # <dir> <id>
  local sm=$1 id=$2
  mkdir -p "$sm/state" "$sm/data" "$sm/config" "$sm/projects" "$sm/bin"
  printf 'off\n' > "$sm/config/herdr-presentation-spaces"
  printf '# scratch secondmate home\n' > "$sm/AGENTS.md"
  printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
  printf 'trivial live secondmate charter: nothing to do.\n' > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
}

capture() { # <pane>
  PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_source herdr; fm_backend_herdr_capture "$2:$3" 40' _ "$ROOT" "$HERDR_LAB_SESSION" "$1"
}

skey() { lab pane send-keys "$1" "$2" >/dev/null 2>&1; }

relaunch_case() { # <relaunch-code-root> <label> <id>
  local code=$1 label=$2 id=$3 sm out rc pane cap want
  sm="$W/mate-$id"; make_mate_home "$sm" "$id"
  want=$(cd "$sm" && pwd -P)
  rm -f "$PARENT/config/launch-env-allowlist" "$PARENT/config/secondmate-harness"
  echo "===== CASE $label: secondmate $id, pane left in the incident state, then fm-control.sh relaunch ====="
  echo "parent home: $PARENT"; echo "secondmate home: $sm"
  # Step 1: the earlier faulty path - a base-commit launch leaves the pane shell on the parent home.
  out=$(PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" HERDR_SESSION="$HERDR_LAB_SESSION" FM_SPAWN_NO_GUARD=1 FM_HOME="$PARENT" \
    "$W/base/bin/fm-spawn.sh" "$id" "$sm" codex --secondmate --backend herdr 2>&1); rc=$?
  echo "initial (base) fm-spawn exit=$rc"; [ "$rc" -eq 0 ] || { echo "$out" | tail -20; return 1; }
  pane=$(sed -n 's/^herdr_pane_id=//p' "$PARENT/state/$id.meta" | tail -1)
  sleep 8
  echo "--- pane capture with the base-launched codex secondmate (last 6 non-empty lines) ---"
  capture "$pane" | grep -v '^[[:space:]]*$' | tail -6
  skey "$pane" ctrl+c; sleep 1; skey "$pane" ctrl+c; sleep 1; skey "$pane" ctrl+c; sleep 3
  lab pane run "$pane" "echo BEFORE_RELAUNCH_PANE_SHELL_FM_HOME=\$FM_HOME" >/dev/null 2>&1; sleep 1
  # Step 2: relaunch through fm-control.sh onto the durable real-codex pin.
  printf 'codex\n' > "$PARENT/config/secondmate-harness"
  out=$(PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" HERDR_SESSION="$HERDR_LAB_SESSION" FM_HOME="$PARENT" \
    "$code/bin/fm-control.sh" "$id" relaunch 2>&1); rc=$?
  echo "fm-control.sh $id relaunch exit=$rc"; printf '%s\n' "$out" | tail -6
  echo "meta after relaunch: $(grep -E '^(kind|harness|backend|home)=' "$PARENT/state/$id.meta" | tr '\n' ' ')"
  sleep 8
  echo "--- pane process-info while the relaunched agent runs ---"
  lab pane process-info "$pane" 2>/dev/null | jq -c '[.. | objects | select(has("name") or has("command")) | {name: (.name // null), command: ((.command // .argv // null) | tostring | .[0:80])}] | .[0:4]' 2>/dev/null
  cap=$(capture "$pane")
  echo "--- pane capture while relaunched agent runs (last 12 non-empty lines) ---"
  printf '%s\n' "$cap" | grep -v '^[[:space:]]*$' | tail -12
  # Step 3: stop the relaunched agent, then read the pane shell and restart an agent in it.
  skey "$pane" ctrl+c; sleep 1; skey "$pane" ctrl+c; sleep 1; skey "$pane" ctrl+c; sleep 3
  lab pane run "$pane" "echo AFTER_RELAUNCH_PANE_SHELL_FM_HOME=\$FM_HOME; sh -c 'echo RESTARTED_AGENT_FM_HOME=\$FM_HOME'" >/dev/null 2>&1
  sleep 2
  cap=$(capture "$pane")
  echo "--- pane FM_HOME lines ---"
  printf '%s\n' "$cap" | grep -E '^(FIRST_AGENT_FM_HOME|BEFORE_RELAUNCH_PANE_SHELL_FM_HOME|AFTER_RELAUNCH_PANE_SHELL_FM_HOME|RESTARTED_AGENT_FM_HOME)='
  for key in BEFORE_RELAUNCH_PANE_SHELL_FM_HOME AFTER_RELAUNCH_PANE_SHELL_FM_HOME RESTARTED_AGENT_FM_HOME; do
    v=$(printf '%s\n' "$cap" | sed -n "s/^$key=//p" | tail -1)
    if [ "$v" = "$want" ] || [ "$v" = "$sm" ]; then echo "RESULT $label $key: secondmate home"
    elif [ "$v" = "$PARENT" ]; then echo "RESULT $label $key: PARENT home"
    else echo "RESULT $label $key: '$v' (unexpected)"; fi
  done
  pgrep -fl "mate-$id" >/dev/null 2>&1 && echo "note: processes referencing mate-$id still running" || true
}

relaunch_case "$ROOT" "HEAD-relaunch" smr1
