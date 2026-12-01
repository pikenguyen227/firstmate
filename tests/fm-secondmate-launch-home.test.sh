#!/usr/bin/env bash
# tests/fm-secondmate-launch-home.test.sh - a secondmate's agent, and every
# agent later restarted in its pane, runs in the secondmate's own home.
#
# A pane is usually created by its parent home or initialized by a shell profile
# that exports the parent's FM_HOME, so these cases execute the launch the pane
# actually received inside a shell that already carries the parent's home, with
# the harness replaced by a probe that records the FM_HOME it started with. The
# same shell then starts the harness again, as an in-pane restart or resume
# would; both must see the secondmate's home, never the parent's.
#
# Each case runs once with ambient inheritance and once with
# config/launch-env-allowlist present, whose `env -i` wrapper clears what the
# wrapped launch exports, so the pane shell must still receive the home itself.
# The allowlist names the probe's log so the probe can still record under the
# cleared environment.
#
# Launch paths covered here: the fresh `fm-spawn.sh --secondmate` spawn and the
# crewmate a secondmate spawns from its own home. The relaunch paths carry the
# same assertion in their own suites: fm-control.sh relaunch in
# tests/fm-control-relaunch.test.sh, the session-start liveness relaunch in
# tests/fm-secondmate-liveness.test.sh, and fm-secondmate-restart.sh (plus its
# --fresh-start mode, which bin/fm-fresh-start.sh runs) in
# tests/fm-secondmate-restart.test.sh.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-secondmate-launch-home)

# make_mate_home <dir> <id>: a seeded-looking secondmate home.
make_mate_home() {
  local sm=$1 id=$2
  mkdir -p "$sm/bin" "$sm/data"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
  printf 'charter for %s\n' "$id" > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
}

# set_launch_env <config-dir> <absent|allowlist>
set_launch_env() {
  [ "$2" = absent ] || printf '%s\n' FM_TEST_PROBE_LOG > "$1/launch-env-allowlist"
}

test_fresh_secondmate_spawn_runs_in_its_own_home() {
  local setting=$1 dir home sm fakebin out status
  dir="$TMP_ROOT/fresh-$setting"
  home="$dir/home"
  sm="$dir/mate-home"
  fm_test_spawn_home "$home" codex
  set_launch_env "$home/config" "$setting"
  fakebin=$(fm_test_make_spawn_fakebin "$dir/fake")
  make_mate_home "$sm" mate-a1
  : > "$dir/launch.log"
  out=$(FM_FAKE_LAUNCH_LOG="$dir/launch.log" FM_FAKE_PANE_LOG="$dir/pane.log" \
    fm_test_run_spawn "$home" "$sm" "$fakebin" mate-a1 "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "the secondmate spawn should succeed ($setting): $out"
  assert_pane_launch_home "$(cat "$dir/launch.log")" "$home" codex "$dir/probe" "$sm" \
    "fresh secondmate spawn ($setting)"
  pass "a fresh secondmate spawn runs its agent, and any in-pane restart, in the secondmate's own home ($setting)"
}

# A secondmate's own workers work for the secondmate's home, even in a pane
# whose shell still names the main home.
test_secondmate_crewmate_runs_in_the_secondmate_home() {
  local setting=$1 dir parent sm proj wt fakebin out status
  dir="$TMP_ROOT/crewmate-$setting"
  parent="$dir/main-home"
  sm="$dir/mate-home"
  proj="$dir/project"
  wt="$dir/wt"
  mkdir -p "$parent"
  make_mate_home "$sm" mate-b1
  fm_test_spawn_home "$sm" codex
  set_launch_env "$sm/config" "$setting"
  fakebin=$(fm_test_make_spawn_fakebin "$dir/fake")
  fm_git_worktree "$proj" "$wt" wt-crewmate
  fm_test_spawn_brief "$sm" mate-b1-ship
  : > "$dir/launch.log"
  # fm_test_run_spawn's throwaway user HOME sits inside the spawning home, where
  # a secondmate home refuses its own worktree pool, so pin it beside the home.
  mkdir -p "$dir/user-home"
  out=$(FM_FAKE_LAUNCH_LOG="$dir/launch.log" FM_FAKE_PANE_LOG="$dir/pane.log" \
    FM_ROOT_OVERRIDE='' FM_HOME="$sm" HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$sm/state" FM_DATA_OVERRIDE="$sm/data" \
    FM_PROJECTS_OVERRIDE="$sm/projects" FM_CONFIG_OVERRIDE="$sm/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="${TMUX:-fake,1,0}" PATH="$fakebin:$PATH" \
    "$ROOT/bin/fm-spawn.sh" mate-b1-ship "$proj" --mode no-mistakes --yolo off 2>&1)
  status=$?
  expect_code 0 "$status" "the secondmate's ship spawn should succeed ($setting): $out"
  assert_pane_launch_home "$(cat "$dir/launch.log")" "$parent" codex "$dir/probe" "$sm" \
    "a secondmate's crewmate ($setting)"
  pass "a secondmate's crewmate runs in the secondmate's home, not the main home its pane names ($setting)"
}

for setting in absent allowlist; do
  test_fresh_secondmate_spawn_runs_in_its_own_home "$setting"
  test_secondmate_crewmate_runs_in_the_secondmate_home "$setting"
done
