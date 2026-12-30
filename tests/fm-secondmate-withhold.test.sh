#!/usr/bin/env bash
# config/secondmate-withhold/<id>: private inherited items withheld from future
# transfers to one remote secondmate. Every path that pushes inherited material
# runs for real against a fake SSH boundary that records each call's decoded argv, its stdin, and
# whatever the sender has staged at that moment; the assertions then look for
# marker text and item names in that record.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v perl >/dev/null 2>&1 || { echo "skip: perl not found"; exit 0; }

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-secondmate-withhold)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
export FM_BACKEND_CMUX_BUNDLE_BIN="$TMP_ROOT/no-bundled-cmux"
unset TMUX TMUX_PANE TYPESAFE_API_KEY FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE 2>/dev/null || true
fm_git_identity fmtest fmtest@example.invalid

SHARED_MARKER='marker-shared-preference'
KEY_MARKER='marker-fake-key'
SHARED=data/captain-shared.md
KEY=TYPESAFE_API_KEY

# One primary checkout serves every fixture home; only the homes differ.
PRIMARY="$TMP_ROOT/primary"
git init -q -b main "$PRIMARY"
cp -R "$ROOT/bin" "$PRIMARY/bin"
printf 'test primary\n' > "$PRIMARY/AGENTS.md"
git -C "$PRIMARY" add AGENTS.md bin
git -C "$PRIMARY" commit -qm 'seed primary default branch'
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fake")
fm_fake_exit0 "$FAKEBIN" gh treehouse tmux node
cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
[ "$2" = fm-remote-entrypoint.sh ] || exit 92
call=$(mktemp "$CAPTURE/call.XXXXXX")
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done \
  < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$6")
{
  printf 'argv: %s\n' "${args[*]}"
  cat
} > "$call"
grep -rlE "$STAGED_PATTERN" "$TMPDIR" >> "$CAPTURE/staged" 2>/dev/null || true
case "${args[0]}:${args[1]:-}" in
  fm-remote-inherit.sh:generation) echo 0 ;;
  fm-remote-inherit.sh:put)
    [ "${args[2]}" != "${FAIL_ITEM:-none}" ] || { echo 'error: synthetic refusal' >&2; exit 1; }
    echo "pushed: ${args[2]}"
    ;;
  fm-remote-inherit.sh:absent) echo "unchanged: ${args[2]}" ;;
  fm-remote-secondmate-control.sh:sync) echo 'current: test' ;;
  fm-remote-secondmate-control.sh:state) echo alive ;;
  fm-remote-secondmate-control.sh:launch|fm-remote-secondmate-control.sh:relaunch)
    printf '%s\n' schema=fm-remote-secondmate-control.v1 backend=herdr target=fm-remote:w1:p1 \
      herdr_session=fm-remote harness=claude model= effort=
    ;;
  fm-remote-secondmate-control.sh:route) echo backend=herdr ;;
esac
SH
chmod +x "$FAKEBIN/fake-ssh"

# new_home <name>: a primary home with both private items and one remote mate.
new_home() {
  HOME_DIR="$TMP_ROOT/$1/home"
  CAPTURE="$TMP_ROOT/$1/capture"
  STAGE="$TMP_ROOT/$1/tmp"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/projects" "$CAPTURE" "$STAGE"
  printf -- '- mate - test delivery (host: host-m; root: /srv/code; home: /srv/home; scope: test work; projects: ; added 2026-08-02)\n' \
    > "$HOME_DIR/data/secondmates.md"
  fm_write_secondmate_meta "$HOME_DIR/state/mate.meta" /srv/home remote:mate '' claude
  printf '%s\n' remote_host=host-m remote_root=/srv/code remote_backend=herdr >> "$HOME_DIR/state/mate.meta"
  printf 'claude\n' > "$HOME_DIR/config/secondmate-harness"
  printf 'codex\n' > "$HOME_DIR/config/crew-harness"
  cat > "$HOME_DIR/$SHARED" <<MD
# Shared captain preferences

This file is main-authoritative in the main firstmate home.
It is read-only in secondmate homes.
It must not be edited there.
Route new captain-preference discoveries to the main firstmate through marked status or a document pointer.
$SHARED_MARKER
MD
  printf 'OTHER=unrelated\nTYPESAFE_API_KEY=%s\n' "$KEY_MARKER" > "$HOME_DIR/.env"
}

withhold() {  # <line>...
  mkdir -p "$HOME_DIR/config/secondmate-withhold"
  printf '%s\n' "$@" > "$HOME_DIR/config/secondmate-withhold/mate"
}

in_home() {
  env PATH="$FAKEBIN:$BASE_PATH" TMPDIR="$STAGE" HOME="$HOME_DIR" \
    FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$PRIMARY" \
    FM_SSH_BIN="$FAKEBIN/fake-ssh" CAPTURE="$CAPTURE" FAIL_ITEM="${FAIL_ITEM:-none}" \
    STAGED_PATTERN="$SHARED_MARKER|$KEY_MARKER" \
    FM_INHERITABLE_CONFIG='crew-harness backlog-backend' \
    FM_BOOTSTRAP_NETWORK=only FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_SEND_SETTLE=0 \
    FM_SECONDMATE_CHARTER='withhold fixture' \
    "$PRIMARY/bin/$1" "${@:2}" 2>&1
}

run_path() {  # <path-name>: one real caller of the inheritance push
  case "$1" in
    seed) in_home fm-remote-home-seed.sh mate host-m /srv/code /srv/home --no-projects ;;
    launch) rm -f "$HOME_DIR/state/mate.meta"; in_home fm-spawn.sh mate --secondmate ;;
    recover) in_home fm-spawn.sh mate --secondmate ;;
    relaunch) in_home fm-remote-secondmate-relaunch.sh mate claude - - ;;
    session-start) in_home fm-bootstrap.sh ;;
    config-push) in_home fm-config-push.sh ;;
    key-only) in_home fm-remote-inherit-push.sh mate 1 --jev-key-only ;;
    push) in_home fm-remote-inherit-push.sh mate 1 ;;
  esac
}

sha256() { if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi; }
record() { cat "$CAPTURE"/call.* 2>/dev/null; }
reset_record() { rm -f "$CAPTURE"/*; }
inherit_calls() { record | grep -c '^argv: fm-remote-inherit.sh' || true; }

# What the full push puts on the wire, call by call in a stable order, with the
# generation left in: this is the exact record the sender produced before
# withholding existed.
test_no_file_sends_the_same_items_and_bytes() {
  local expected actual out bytes hash empty
  new_home unchanged
  empty=$(printf '' | sha256 | cut -d' ' -f1)
  bytes=$(wc -c < "$HOME_DIR/$SHARED" | tr -d ' ')
  hash=$(sha256 < "$HOME_DIR/$SHARED" | cut -d' ' -f1)
  expected=$(
    printf 'argv: fm-remote-inherit.sh absent config/backlog-backend 0 %s 1\n' "$empty"
    printf 'argv: fm-remote-inherit.sh generation\n'
    printf 'argv: fm-remote-inherit.sh put .env/TYPESAFE_API_KEY %s %s 1\n' \
      "$(printf 'TYPESAFE_API_KEY=%s\n' "$KEY_MARKER" | wc -c | tr -d ' ')" \
      "$(printf 'TYPESAFE_API_KEY=%s\n' "$KEY_MARKER" | sha256 | cut -d' ' -f1)"
    printf 'TYPESAFE_API_KEY=%s\n' "$KEY_MARKER"
    printf 'argv: fm-remote-inherit.sh put config/crew-harness 6 %s 1\ncodex\n' \
      "$(printf 'codex\n' | sha256 | cut -d' ' -f1)"
    printf 'argv: fm-remote-inherit.sh put data/captain-shared.md %s %s 1\n' "$bytes" "$hash"
    cat "$HOME_DIR/$SHARED"
  )
  out=$(run_path push) || fail "a push without a withhold file failed: $out"
  actual=$(for call in "$CAPTURE"/call.*; do
    printf '%s\t%s\n' "$(head -1 "$call")" "$call"
  done | LC_ALL=C sort | cut -f2 | while IFS= read -r call; do cat "$call"; done)
  assert_equals "$expected" "$actual" "the transport record changed for a mate without a withhold file"
  assert_equals "$(printf 'pushed: config/crew-harness\nunchanged: config/backlog-backend\npushed: %s\npushed: .env/%s' "$SHARED" "$KEY")" \
    "$out" "the push output changed for a mate without a withhold file"

  # An existing directory that names another mate changes nothing either.
  reset_record
  mkdir -p "$HOME_DIR/config/secondmate-withhold"
  printf '%s\n%s\n' "$SHARED" "$KEY" > "$HOME_DIR/config/secondmate-withhold/other"
  out=$(run_path push) || fail "another mate's withhold file failed this push: $out"
  assert_contains "$(record)" "$SHARED_MARKER" "another mate's file withheld the shared preferences here"
  assert_contains "$(record)" "$KEY_MARKER" "another mate's file withheld the key here"
  pass "without its own file a mate gets the same items and bytes as before"
}

test_no_path_sends_a_withheld_item() {
  local path out
  for path in seed launch recover relaunch session-start config-push key-only push; do
    new_home "sent-$path"
    out=$(run_path "$path") || fail "$path failed without a withhold file: $out"
    assert_contains "$(record)" "$KEY_MARKER" "$path never carried the key, so it cannot prove withholding"
    case "$path" in
      seed|relaunch|key-only) ;;
      *) assert_contains "$(record)" "$SHARED_MARKER" "$path never carried the preferences, so it cannot prove withholding" ;;
    esac
    [ -s "$CAPTURE/staged" ] || fail "$path staged no item, so it cannot prove withholding"

    new_home "withheld-$path"
    withhold '# private to this machine' '' "  $SHARED" "$KEY"
    out=$(run_path "$path") || fail "$path failed with both items withheld: $out"
    assert_not_contains "$(record)" "$SHARED_MARKER" "$path sent the withheld preferences"
    assert_not_contains "$(record)" "$KEY_MARKER" "$path sent the withheld key"
    assert_not_contains "$(record)" "$SHARED" "$path named the withheld preferences to the other side"
    assert_not_contains "$(record)" "$KEY" "$path named the withheld key to the other side"
    [ ! -s "$CAPTURE/staged" ] || fail "$path staged a withheld item"
    assert_not_contains "$out" "$KEY_MARKER" "$path printed the key"
    assert_not_contains "$out" SECONDMATE_SYNC "$path warned about an item withheld on purpose"
    case "$path" in
      seed|key-only)
        assert_contains "$out" "withheld: $KEY (config/secondmate-withhold/mate)" "$path did not name the withheld key"
        assert_equals 0 "$(inherit_calls)" "$path contacted the receiver with nothing to send" ;;
      relaunch)
        assert_equals 0 "$(inherit_calls)" "$path contacted the receiver with nothing to send" ;;
      config-push|push)
        assert_contains "$out" "withheld: $SHARED, $KEY (config/secondmate-withhold/mate)" "$path did not name the withheld items" ;;
    esac
    case "$path" in
      seed|relaunch|key-only) ;;
      *) assert_contains "$(record)" 'put config/crew-harness' "$path stopped sending the other items" ;;
    esac
  done
  pass "seed, launch, recovery, relaunch, session start, config push, and key-only push send no withheld item"
}

test_one_item_withheld_leaves_the_other() {
  local out
  new_home one-item
  withhold "$KEY"
  out=$(run_path push) || fail "withholding only the key failed: $out"
  assert_contains "$(record)" "$SHARED_MARKER" "withholding the key also withheld the preferences"
  assert_not_contains "$(record)" "$KEY" "the withheld key was sent"
  reset_record
  withhold "$SHARED"
  out=$(run_path push) || fail "withholding only the preferences failed: $out"
  assert_contains "$(record)" "$KEY_MARKER" "withholding the preferences also withheld the key"
  assert_not_contains "$(record)" "$SHARED" "the withheld preferences were sent"
  pass "each item is withheld on its own"
}

test_retry_after_a_failure_still_withholds() {
  local out
  new_home retry
  withhold "$SHARED" "$KEY"
  if out=$(FAIL_ITEM=config/crew-harness run_path config-push); then fail "the refused item did not fail the push: $out"; fi
  assert_contains "$out" 'synthetic refusal' "the first push failed for another reason"
  out=$(run_path config-push) || fail "the retry failed: $out"
  assert_contains "$out" 'pushed: config/crew-harness' "the retry did not send the refused item"
  assert_not_contains "$(record)" "$SHARED" "a failed push or its retry named the preferences"
  assert_not_contains "$(record)" "$KEY" "a failed push or its retry named the key"
  pass "a retry after a failed push still withholds both items"
}

# Sources that a push must refuse prove a withheld item is never looked at.
test_withheld_sources_are_not_read() {
  local out
  new_home unread
  mv "$HOME_DIR/$SHARED" "$HOME_DIR/elsewhere"
  ln -s ../elsewhere "$HOME_DIR/$SHARED"
  mv "$HOME_DIR/.env" "$HOME_DIR/env-elsewhere"
  ln -s env-elsewhere "$HOME_DIR/.env"
  if out=$(run_path push); then fail "an unsafe source no longer stops an ordinary push: $out"; fi
  reset_record
  withhold "$SHARED" "$KEY"
  out=$(run_path push) || fail "a withheld source was still inspected: $out"
  assert_not_contains "$out" SECONDMATE_SYNC "a withheld key source was still inspected"
  pass "a withheld item's source is not opened"
}

# Each rejected file stops the full and the key-only push before any call.
assert_rejected() {  # <what> <expected message part>
  local mode out
  for mode in push key-only; do
    reset_record
    if out=$(run_path "$mode"); then fail "$1 did not stop the $mode push: $out"; fi
    assert_contains "$out" "$2" "$1 was not named by the $mode push"
    assert_contains "$out" 'stopped before sending' "$1 was not reported as a stopped $mode push"
    assert_not_contains "$out" "$KEY_MARKER" "$1 leaked file content through the $mode push"
    assert_equals '' "$(record)" "$1 let the $mode push reach the other side"
  done
}

test_unreadable_withhold_file_stops_before_sending() {
  local file out rc
  [ "$(id -u)" -ne 0 ] || return 0
  new_home unreadable-withhold
  withhold "$KEY"
  file="$HOME_DIR/config/secondmate-withhold/mate"
  chmod 000 "$file"
  rc=0
  out=$(run_path push) || rc=$?
  chmod 600 "$file"
  assert_equals 1 "$rc" "an unreadable withhold setting did not stop the push: $out"
  assert_contains "$out" "cannot read $file" "the refusal did not identify the unreadable setting"
  assert_equals '' "$(record)" "an unreadable withhold setting allowed a remote call"
  pass "an unreadable withhold setting stops before any remote call"
}

test_a_wrong_file_stops_the_push_before_the_first_send() {
  local dir file out
  new_home wrong
  dir="$HOME_DIR/config/secondmate-withhold"; file="$dir/mate"
  withhold "$KEY" '' 'data/captain.md'
  assert_rejected 'an unknown item' "$file line 3: unknown item"
  withhold "$SHARED" "TYPESAFE_API_KEY=$KEY_MARKER"
  assert_rejected 'a pasted key' "$file line 2: unknown item"
  printf '%s\r\n' "$KEY" > "$file"
  assert_rejected 'a CRLF line' "$file line 1: unknown item"
  printf '%s\0\n' "$KEY" > "$file"
  assert_rejected 'a NUL byte' "$file line 1: unknown item"
  withhold '# nothing yet' ''
  assert_rejected 'a file without items' "$file names no item"
  rm "$file"; printf '%s\n' "$KEY" > "$dir/target"; ln -s target "$file"
  assert_rejected 'a symlink' "$file is not an ordinary file"
  rm "$file"; ln -s missing "$file"
  assert_rejected 'a dangling symlink' "$file is not an ordinary file"
  rm "$file"; mkdir "$file"
  assert_rejected 'a directory in place of the file' "$file is not an ordinary file"
  rmdir "$file"; mkfifo "$file"
  assert_rejected 'a named pipe' "$file is not an ordinary file"
  rm "$file"
  if [ "$(id -u)" -ne 0 ]; then
    withhold "$KEY"; chmod 000 "$file"
    assert_rejected 'an unreadable file' "cannot read $file"
    chmod 600 "$file"; chmod 000 "$dir"
    assert_rejected 'an unreadable directory' "cannot inspect $file"
    chmod 700 "$dir"
  fi
  mv "$dir" "$HOME_DIR/moved"; ln -s missing "$dir"
  assert_rejected 'a dangling directory link' "$dir is not an ordinary directory"
  rm "$dir"; printf '%s\n' "$KEY" > "$dir"
  assert_rejected 'a file in place of the directory' "$dir is not an ordinary directory"
  rm "$dir"

  withhold 'data/captain.md'
  reset_record
  if out=$(run_path launch); then fail "a wrong withhold file did not refuse the launch: $out"; fi
  assert_contains "$out" "$file line 1: unknown item" "the refused launch did not name the file and line"
  assert_equals 0 "$(inherit_calls)" "a refused launch still transferred material"
  fm_write_secondmate_meta "$HOME_DIR/state/mate.meta" /srv/home remote:mate '' claude
  printf '%s\n' remote_host=host-m remote_root=/srv/code remote_backend=herdr >> "$HOME_DIR/state/mate.meta"
  reset_record
  out=$(run_path session-start)
  assert_contains "$out" "SECONDMATE_SYNC: secondmate mate: skipped: remote inheritance failed on host-m: error: $file line 1: unknown item" \
    "session start did not report the wrong file"
  assert_equals 0 "$(inherit_calls)" "session start still transferred material"
  pass "a file that cannot be read exactly stops the push before the first send"
}

test_a_local_mate_is_told_the_file_is_not_in_force() (
  local second out
  new_home local
  # shellcheck source=bin/fm-config-inherit-lib.sh
  . "$ROOT/bin/fm-config-inherit-lib.sh"
  second="$TMP_ROOT/local/second"
  mkdir -p "$second/data" "$second/config"
  git init -q "$second"
  printf '.env\nconfig/\ndata/\n' > "$second/.gitignore"
  printf 'mate\n' > "$second/.fm-secondmate-home"
  out=$(propagate_secondmate_inheritance "$HOME_DIR" "$second" 2>&1) || fail "local propagation failed: $out"
  assert_not_contains "$out" secondmate-withhold "a local mate without a file was given the notice"
  withhold "$SHARED" "$KEY"
  out=$(propagate_secondmate_inheritance "$HOME_DIR" "$second" 2>&1) || fail "local propagation failed with the file: $out"
  assert_contains "$out" 'config/secondmate-withhold/mate is not in force: it covers remote secondmates only' \
    "a local mate's file was not reported as out of force"
  assert_grep "$SHARED_MARKER" "$second/$SHARED" "the local mate stopped inheriting"
  pass "a local mate's file is reported as not in force"
)

test_no_file_sends_the_same_items_and_bytes
test_no_path_sends_a_withheld_item
test_one_item_withheld_leaves_the_other
test_retry_after_a_failure_still_withholds
test_withheld_sources_are_not_read
test_unreadable_withhold_file_stops_before_sending
test_a_wrong_file_stops_the_push_before_the_first_send
test_a_local_mate_is_told_the_file_is_not_in_force || exit 1
echo "# all fm-secondmate-withhold tests passed"
