#!/usr/bin/env bash
# fm-send strict target resolution and key delivery reporting.
#
# A send that cannot be tied to a recorded task/lane or to an explicit
# well-formed backend target must fail loudly. These tests pin the historical
# silent-fallback failures: missing FM_HOME, unresolved selectors, prefixless
# herdr pane ids, dead explicit endpoints, and the healthy exact/fm-id paths.
# They also verify that a key send reports whether delivery actually succeeded.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-send-strict)

make_stubs() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    shift
    literal=0
    target=
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) target=$2; shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    printf 'send-keys target=%s literal=%s arg=%s\n' "$target" "$literal" "${1:-}" >> "$FM_TMUX_LOG"
    # FM_FAKE_TMUX_SEND_KEY_FAIL names one key whose delivery fails, so the
    # --key exit contract can be driven both ways from the same stub.
    if [ "$literal" = 0 ] && [ -n "${FM_FAKE_TMUX_SEND_KEY_FAIL:-}" ] \
      && [ "${1:-}" = "$FM_FAKE_TMUX_SEND_KEY_FAIL" ]; then
      exit 1
    fi
    exit 0 ;;
  display-message)
    target=
    cursor=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) target=$2; shift 2 ;;
        *cursor_y*) cursor=1; shift ;;
        *) shift ;;
      esac
    done
    if [ -n "${FM_FAKE_TMUX_DEAD_TARGET:-}" ] && [ "$target" = "$FM_FAKE_TMUX_DEAD_TARGET" ]; then
      exit 1
    fi
    [ "$cursor" = 1 ] && { printf '1\n'; exit 0; }
    printf '%%1\n'
    exit 0 ;;
  capture-pane)
    [ -z "${FM_FAKE_TMUX_CAPTURE_FAIL:-}" ] || exit 1
    if [ -n "${FM_FAKE_TMUX_CAPTURE:-}" ]; then
      cat "$FM_FAKE_TMUX_CAPTURE"
      exit 0
    fi
    printf '╭────╮\n│    │\n╰────╯\n'
    exit 0 ;;
  list-windows)
    printf 'foreign:%s\nfm-mpf-lane-m8\nfm-lane-key\nfm-lane-ok\n' \
      "${FM_FAKE_TMUX_WINDOW:-fm-lost}"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_HERDR_LOG"
case "${1:-} ${2:-}" in
  "status --json") printf '{"client":{"version":"0.7.5","protocol":16},"server":{"running":true}}\n' ;;
  "pane get") printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "${3:-}" ;;
  "pane send-keys") : ;;
esac
SH
  chmod +x "$fb/herdr"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
  printf '%s\n' "$fb"
}

setup_home() {  # <name> -> echoes home dir
  local home="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$home/state"
  printf '%s\n' "$home"
}

test_exact_lane_id_send_still_works() {
  local dir fb home err log rc got
  dir="$TMP_ROOT/exact"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home exact); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/mpf-lane-m8.meta" "window=sess:fm-mpf-lane-m8" "kind=ship"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" mpf-lane-m8 "lost dispatch" >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "exact task id send should succeed when metadata exists"
  got=$(cat "$log")
  assert_contains "$got" "target=sess:fm-mpf-lane-m8 literal=1 arg=: Firstmate instruction waiting" \
    "exact id should ring the doorbell at the meta target"
  assert_contains "$got" "target=sess:fm-mpf-lane-m8 literal=0 arg=Enter" "exact id should submit the doorbell with Enter"
  grep -qF 'lost dispatch' "$home/state/mpf-lane-m8.inbox/001.msg" \
    || fail "exact id should record the steer in the task inbox"
  pass "fm-send strict: exact task/lane ids resolve through home metadata"
}

test_help_prints_usage() {
  local home="$TMP_ROOT/help" out err rc
  mkdir -p "$home/state"
  out="$TMP_ROOT/help.out"; err="$TMP_ROOT/help.err"
  env -u FM_HOME "$SEND" --help >"$out" 2>"$err"; rc=$?
  expect_code 0 "$rc" "fm-send --help without FM_HOME should print usage and exit 0"
  assert_contains "$(cat "$out")" "Usage: fm-send.sh <target>" "--help should print the header usage line"
  assert_contains "$(cat "$out")" "--resolve-key" "--help should print the header contract"
  [ ! -s "$err" ] || fail "fm-send --help wrote to stderr: $(cat "$err")"
  FM_HOME="$home" "$SEND" --help >"$out" 2>"$err"; rc=$?
  expect_code 0 "$rc" "fm-send --help with FM_HOME should not treat the flag as a target"
  assert_contains "$(cat "$out")" "Usage: fm-send.sh <target>" "--help with FM_HOME should print usage"
  pass "fm-send --help prints the header usage before FM_HOME and target resolution"
}

test_unset_fm_home_fails() {
  local dir fb err log rc
  dir="$TMP_ROOT/nohome"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"

  env -u FM_HOME PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$dir" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" sess:win "hello" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "unset FM_HOME should fail"
  assert_contains "$(cat "$err")" "FM_HOME is not set" "unset FM_HOME diagnostic should be explicit"
  [ ! -s "$log" ] || fail "unset FM_HOME still attempted a send"$'\n'"$(cat "$log")"
  pass "fm-send strict: unset FM_HOME fails before target resolution"
}

test_unresolvable_target_does_not_tmux_fallback() {
  local dir fb home err log rc
  dir="$TMP_ROOT/unresolved"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home unresolved); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_FAKE_TMUX_WINDOW=lost-target FM_SEND_SETTLE=0 \
    "$SEND" lost-target "hello" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "unresolvable target should fail"
  assert_contains "$(cat "$err")" "not resolvable" "unresolvable diagnostic should be loud"
  assert_contains "$(cat "$err")" "metadata window/terminal lookup" "unresolvable diagnostic should name the attempted lookup"
  assert_contains "$(cat "$err")" "backend=none" "unresolvable diagnostic should name that no backend was assumed"
  [ ! -s "$log" ] || fail "unresolvable target fell through to tmux send"$'\n'"$(cat "$log")"
  pass "fm-send strict: unresolvable selectors do not fall back to tmux"
}

test_prefixless_herdr_pane_id_fails() {
  local dir fb home err log rc
  dir="$TMP_ROOT/herdr-pane"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home herdr); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/nudge.meta" \
    "window=default:wB:p2" "backend=herdr" "herdr_session=default" "herdr_pane_id=wB:p2" "kind=ship"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" wB:p2 "nudge" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "prefixless herdr pane id should fail"
  assert_contains "$(cat "$err")" "matches herdr_pane_id" "herdr pane diagnostic should name the meta match"
  assert_contains "$(cat "$err")" "expected <herdr-session>:<pane-id>" "herdr pane diagnostic should show expected shape"
  assert_contains "$(cat "$err")" "default:wB:p2" "herdr pane diagnostic should show the canonical target"
  [ ! -s "$log" ] || fail "prefixless herdr pane id fell through to tmux send"$'\n'"$(cat "$log")"
  pass "fm-send strict: prefixless herdr pane ids are rejected before tmux fallback"
}

test_unmatched_single_colon_target_must_exist() {
  local dir fb home err log rc
  dir="$TMP_ROOT/dead-explicit"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home deadexplicit); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_FAKE_TMUX_DEAD_TARGET=sess:missing FM_SEND_SETTLE=0 \
    "$SEND" sess:missing "hello" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "dead explicit tmux-shaped target should fail"
  assert_contains "$(cat "$err")" "not a live tmux endpoint" "dead explicit target diagnostic should name the assumed backend"
  assert_contains "$(cat "$err")" "backend=tmux" "dead explicit target diagnostic should name the tried backend"
  [ ! -s "$log" ] || fail "dead explicit target still attempted a send"$'\n'"$(cat "$log")"
  pass "fm-send strict: unmatched single-colon explicit targets must verify live before sending"
}

test_fm_prefixed_herdr_session_is_an_explicit_target() {
  local dir fb home err log herdr_log rc
  dir="$TMP_ROOT/fm-remote-explicit"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home fmremote); err="$dir/send.err"; log="$dir/tmux.log"; herdr_log="$dir/herdr.log"
  : > "$log"
  : > "$herdr_log"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_HERDR_LOG="$herdr_log" FM_SEND_SETTLE=0 \
    "$SEND" fm-remote:w1:p2 --key Enter >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "an fm-prefixed Herdr session target should be accepted as explicit"
  assert_grep 'pane get w1:p2 --session fm-remote' "$herdr_log" "fm-prefixed Herdr target was not verified in its session"
  assert_grep 'pane send-keys w1:p2 enter --session fm-remote' "$herdr_log" "fm-prefixed Herdr target was not sent its key in its session"
  assert_no_grep '--session default' "$herdr_log" "fm-prefixed Herdr target fell back to the default session"
  pass "fm-send strict: fm-prefixed Herdr sessions remain explicit backend targets"
}

test_healthy_fm_id_send_still_works() {
  local dir fb home err log rc got
  dir="$TMP_ROOT/healthy"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home healthy); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/lane-ok.meta" "window=sess:fm-lane-ok" "kind=ship" "harness=codex"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" fm-lane-ok "hello captain" >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "healthy fm-id send should succeed"
  got=$(cat "$log")
  assert_contains "$got" "target=sess:fm-lane-ok literal=1 arg=: Firstmate instruction waiting" \
    "healthy send should ring the doorbell at the meta target"
  assert_contains "$got" "target=sess:fm-lane-ok literal=0 arg=Enter" "healthy send should submit the doorbell with Enter"
  grep -qF 'hello captain' "$home/state/lane-ok.inbox/001.msg" \
    || fail "healthy send should record the steer in the task inbox"
  assert_contains "$(cat "$err")" "requested message WILL still be sent" "fm-send guard banner should keep send-specific continuation wording"
  pass "fm-send strict: healthy fm-<id> sends record the steer and ring once"
}

# A --key send is how firstmate interrupts a worker, so its exit status is the
# only signal that the interrupt actually landed.
# Reporting success for a key that was never delivered would leave supervision
# believing a runaway worker had been stopped, so the failing case must exit
# nonzero and name the key.
# Both directions are asserted from one stub so the failing case cannot go
# quietly vacuous if the key ever stops being delivered at all.
test_key_send_exit_status_follows_delivery() {
  local dir fb home err log rc
  dir="$TMP_ROOT/key-exit"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home keyexit); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/lane-key.meta" "window=sess:fm-lane-key" "kind=ship"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" lane-key --key Escape >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "a delivered --key interrupt should report success"
  assert_contains "$(cat "$log")" "target=sess:fm-lane-key literal=0 arg=Escape" "the delivered case should send the named key"

  : > "$log"
  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    FM_FAKE_TMUX_SEND_KEY_FAIL=Escape \
    "$SEND" lane-key --key Escape >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "an undelivered --key interrupt reported success"
  assert_contains "$(cat "$err")" "key 'Escape' not sent" "the undelivered case should name the key that failed"
  assert_contains "$(cat "$log")" "target=sess:fm-lane-key literal=0 arg=Escape" "the undelivered case should still have attempted the send"
  pass "fm-send --key: exit status follows delivery, and an undelivered key never reports success"
}

# Any key answers a harness launch dialog: Escape on Claude Code 2.1.280's
# external-imports dialog records a standing decline in ~/.claude.json that
# blocks every later spawn for the project. A --key send to a pane parked on
# such a dialog must refuse, deliver nothing, and name the keyless recovery.
test_key_send_refuses_launch_dialog() {
  local dir fb home err log rc capture key
  dir="$TMP_ROOT/key-dialog"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home keydialog); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/lane-dlg.meta" "window=sess:fm-lane-dlg" "kind=ship" "harness=claude"
  capture="$dir/imports-dialog.capture"
  cat > "$capture" <<'EOF'
  Allow external CLAUDE.md file imports?
  This project's CLAUDE.md imports files outside the current working directory. Never allow this for third-party repositories.
  ❯ No, disable external imports
    Yes, allow external imports
  Enter to confirm · Esc to cancel
EOF

  for key in Escape Enter; do
    : > "$log"
    PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
      FM_FAKE_TMUX_CAPTURE="$capture" \
      "$SEND" lane-dlg --key "$key" >/dev/null 2>"$err"; rc=$?
    [ "$rc" -ne 0 ] || fail "a --key $key into a parked launch dialog reported success"
    if grep -q 'send-keys' "$log"; then
      fail "a --key $key was delivered to a parked launch dialog:"$'\n'"$(cat "$log")"
    fi
    assert_contains "$(cat "$err")" "launch dialog" "the refusal should name the launch dialog"
    assert_contains "$(cat "$err")" "fm-control.sh lane-dlg exit" "the refusal should name the keyless exit recovery"
    assert_contains "$(cat "$err")" "relaunch" "the refusal should name the relaunch recovery"
  done
  pass "fm-send --key: a pane parked on a launch dialog refuses every key and names exit/relaunch"
}

# fm-control refuses a key when the pane cannot be captured, because a launch
# dialog cannot then be ruled out; --key must fail closed the same way rather
# than send an Escape that could record the imports decline.
test_key_send_refuses_uncapturable_pane() {
  local dir fb home err log rc
  dir="$TMP_ROOT/key-nocapture"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home keynocapture); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/lane-nocap.meta" "window=sess:fm-lane-nocap" "kind=ship" "harness=claude"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    FM_FAKE_TMUX_CAPTURE_FAIL=1 \
    "$SEND" lane-nocap --key Escape >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "a --key into an uncapturable pane reported success"
  if grep -q 'send-keys' "$log"; then
    fail "a --key was delivered to a pane that could not be captured:"$'\n'"$(cat "$log")"
  fi
  assert_contains "$(cat "$err")" "cannot be ruled out" "the refusal should say a dialog cannot be ruled out"
  assert_contains "$(cat "$err")" "fm-control.sh lane-nocap exit" "the refusal should name the keyless exit recovery"
  assert_contains "$(cat "$err")" "fm-control.sh lane-nocap relaunch" "the refusal should name the relaunch recovery"
  pass "fm-send --key: a pane that cannot be captured refuses every key and names exit/relaunch"
}

# Text that skips the inbox (a slash command to a task, or any text to an
# explicit backend target) is typed and submitted with Enter, and Enter on
# Claude's external-imports dialog selects the preselected "No" and records
# the same standing decline as Escape. That path must refuse exactly like
# --key, including on a pane it cannot capture.
test_typed_send_refuses_launch_dialog() {
  local dir fb home err log rc capture
  dir="$TMP_ROOT/typed-dialog"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home typeddialog); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/lane-tdlg.meta" "window=sess:fm-lane-tdlg" "kind=ship" "harness=claude"
  capture="$dir/imports-dialog.capture"
  cat > "$capture" <<'EOF2'
  Allow external CLAUDE.md file imports?
  This project's CLAUDE.md imports files outside the current working directory. Never allow this for third-party repositories.
  ❯ No, disable external imports
    Yes, allow external imports
  Enter to confirm · Esc to cancel
EOF2

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    "$SEND" lane-tdlg /compact >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "a slash command into a parked launch dialog reported success"
  if grep -q 'send-keys' "$log"; then
    fail "a slash command was typed into a parked launch dialog:"$'\n'"$(cat "$log")"
  fi
  assert_contains "$(cat "$err")" "launch dialog" "the slash-command refusal should name the launch dialog"
  assert_contains "$(cat "$err")" "fm-control.sh lane-tdlg exit" "the slash-command refusal should name the keyless exit recovery"
  assert_contains "$(cat "$err")" "fm-control.sh lane-tdlg relaunch" "the slash-command refusal should name the relaunch recovery"

  : > "$log"
  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    "$SEND" sess:win "hello" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "explicit-target text into a parked launch dialog reported success"
  if grep -q 'send-keys' "$log"; then
    fail "explicit-target text was typed into a parked launch dialog:"$'\n'"$(cat "$log")"
  fi
  assert_contains "$(cat "$err")" "launch dialog" "the explicit-target refusal should name the launch dialog"
  assert_contains "$(cat "$err")" "not a recorded task" "the explicit-target refusal should say the pane is not a recorded task"
  if grep -q 'fm-control.sh' "$err"; then
    fail "the explicit-target refusal named an fm-control recovery that cannot address an unrecorded pane:"$'\n'"$(cat "$err")"
  fi

  : > "$log"
  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    FM_FAKE_TMUX_CAPTURE_FAIL=1 \
    "$SEND" lane-tdlg /compact >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "a slash command into an uncapturable pane reported success"
  if grep -q 'send-keys' "$log"; then
    fail "a slash command was typed into a pane that could not be captured:"$'\n'"$(cat "$log")"
  fi
  assert_contains "$(cat "$err")" "cannot be ruled out" "the uncapturable refusal should say a dialog cannot be ruled out"

  : > "$log"
  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" lane-tdlg /compact >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "a slash command to a pane with no launch dialog should still be delivered"
  assert_contains "$(cat "$log")" "target=sess:fm-lane-tdlg literal=1 arg=/compact" "the slash command should be typed when no dialog shows"
  pass "fm-send typed text: a pane parked on a launch dialog, or uncapturable, refuses and names exit/relaunch"
}

# The harness-agnostic dialog check runs against every harness's pane, so a
# Claude worker whose ordinary output quotes Gemini's unpaired API-key marker
# (for example a grep over this repo) must not be mistaken for a parked
# Gemini dialog and lose its interrupt.
test_key_send_ignores_unpaired_gemini_marker_on_other_pane() {
  local dir fb home err log rc capture
  dir="$TMP_ROOT/key-gemini-marker"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home keygemini); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/lane-gm.meta" "window=sess:fm-lane-gm" "kind=ship" "harness=claude"
  capture="$dir/grep-output.capture"
  cat > "$capture" <<'EOF2'
⏺ Bash(grep -rn "Enter Gemini API Key" bin docs)
  ⎿  bin/fm-busy-lib.sh:  printf '%s' "$buf" | grep -qiE "${FM_BUSY_GEMINI_APIKEY_PROMPT_REGEX:-Enter Gemini API Key}"
     docs/verification/runtime-backends.md: the credential entry ("Enter Gemini API Key")
EOF2

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    "$SEND" lane-gm --key Escape >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "an interrupt to a pane merely quoting the Gemini API-key marker should be delivered"
  assert_contains "$(cat "$log")" "target=sess:fm-lane-gm literal=0 arg=Escape" "the interrupt should reach the pane"
  pass "fm-send --key: an unpaired Gemini marker in another harness's ordinary output does not refuse"
}

test_exact_lane_id_send_still_works
test_help_prints_usage
test_key_send_exit_status_follows_delivery
test_key_send_refuses_launch_dialog
test_key_send_refuses_uncapturable_pane
test_typed_send_refuses_launch_dialog
test_key_send_ignores_unpaired_gemini_marker_on_other_pane
test_unset_fm_home_fails
test_unresolvable_target_does_not_tmux_fallback
test_prefixless_herdr_pane_id_fails
test_unmatched_single_colon_target_must_exist
test_fm_prefixed_herdr_session_is_an_explicit_target
test_healthy_fm_id_send_still_works
