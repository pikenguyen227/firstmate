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

run_case() { # <code-root> <label> <id> <absent|allowlist>
  local code=$1 label=$2 id=$3 setting=$4 sm out rc pane cap
  sm="$W/mate-$id"; make_mate_home "$sm" "$id"
  rm -f "$PARENT/config/launch-env-allowlist"
  [ "$setting" = absent ] || printf '%s\n' FM_PROBE_UNUSED > "$PARENT/config/launch-env-allowlist"
  echo "===== CASE $label: fm-spawn.sh --secondmate $id (launch-env-allowlist: $setting) ====="
  echo "parent home (pane shell's inherited FM_HOME): $PARENT"
  echo "secondmate home: $sm"
  out=$(PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" HERDR_SESSION="$HERDR_LAB_SESSION" FM_SPAWN_NO_GUARD=1 FM_HOME="$PARENT" \
    "$code/bin/fm-spawn.sh" "$id" "$sm" "sh -c 'echo AGENT_STARTED_WITH_FM_HOME=\$FM_HOME'" --secondmate --backend herdr 2>&1); rc=$?
  echo "fm-spawn exit=$rc"
  [ "$rc" -eq 0 ] || { echo "$out" | tail -20; return 1; }
  pane=$(sed -n 's/^herdr_pane_id=//p' "$PARENT/state/$id.meta" | tail -1)
  echo "meta: $(grep -E '^(kind|backend|home|herdr_pane_id)=' "$PARENT/state/$id.meta" | tr '\n' ' ')"
  sleep 3
  # The same pane shell now restarts an agent, as an in-pane restart/resume would.
  lab pane run "$pane" "echo PANE_SHELL_FM_HOME=\$FM_HOME; sh -c 'echo RESTARTED_AGENT_FM_HOME=\$FM_HOME'" >/dev/null 2>&1
  sleep 2
  cap=$(capture "$pane")
  echo "--- pane $pane capture (FM_HOME lines) ---"
  printf '%s\n' "$cap" | grep -E '^(AGENT_STARTED_WITH_FM_HOME|PANE_SHELL_FM_HOME|RESTARTED_AGENT_FM_HOME)=' 
  local a p r want
  want=$(cd "$sm" && pwd -P)
  a=$(printf '%s\n' "$cap" | sed -n 's/^AGENT_STARTED_WITH_FM_HOME=//p' | tail -1)
  p=$(printf '%s\n' "$cap" | sed -n 's/^PANE_SHELL_FM_HOME=//p' | tail -1)
  r=$(printf '%s\n' "$cap" | sed -n 's/^RESTARTED_AGENT_FM_HOME=//p' | tail -1)
  for kv in "agent:$a" "pane-shell:$p" "restarted-agent:$r"; do
    v=${kv#*:}
    if [ "$v" = "$want" ] || [ "$v" = "$sm" ]; then echo "RESULT $label ${kv%%:*}: secondmate home (OK)"
    elif [ "$v" = "$PARENT" ]; then echo "RESULT $label ${kv%%:*}: PARENT home (LEAK)"
    else echo "RESULT $label ${kv%%:*}: '$v' (unexpected)"; fi
  done
}

run_case "$ROOT" "HEAD/ambient" smh1 absent
run_case "$ROOT" "HEAD/allowlist" smh2 allowlist
run_case "$W/base" "BASE-40c51c9f/ambient" smb1 absent
run_case "$W/base" "BASE-40c51c9f/allowlist" smb2 allowlist
