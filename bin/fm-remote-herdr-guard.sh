#!/usr/bin/env bash
# launchd exec target for a Firstmate-owned remote Herdr agent: make the
# Aqua login session own its configured Herdr server session.
# The primary root uses dev.firstmate.herdr.fm-remote and fm-remote; additional
# roots receive root-derived labels and session names.
#
# Usage:
#   fm-remote-herdr-guard.sh <herdr-path> <session>
#
# bin/fm-remote-doctor.sh renders the launch agent as the account's login
# shell running `exec <this script> <herdr> <session>` with
# LimitLoadToSessionType=Aqua, RunAtLoad, KeepAlive={SuccessfulExit=false},
# and ThrottleInterval=10, then bootstraps it into gui/<uid>. That domain, not
# the login shell, is what gives this process and every server it starts the
# Aqua audit session and login-keychain access; the login shell only gives the
# server the account's own environment.
# Without the detached-server opt-in, `herdr server` stays in the foreground
# as the launchd job, as verified in docs/verification/runtime-backends.md
# under "fm-remote server birth and login-keychain access". With the opt-in,
# the guard remains the launchd job and supervises the server child.
#
# Decision, made once per launch (exit codes matter under SuccessfulExit=false:
# 0 tells launchd the job is done until something restarts it, non-zero asks
# for a retry after the throttle interval):
#   no server owns the session socket  -> start the selected server mode
#   the owner was born in the Aqua session (launchd or the Aqua remote-job
#   worker)                            -> exit 0, leave it alone
#   the owner was born anywhere else (an SSH remote attach, a shell over
#   ssh/mosh, or a birth it cannot prove), and the operator's
#   fm-remote-doctor.sh --fix authorized this start
#                                       -> `herdr server stop`, wait until the
#                                          socket is released, then start the
#                                          selected server mode at once so the
#                                          socket is rebound before a
#                                          reconnecting SSH attach can start
#                                          another foreign server
#   the foreign server does not release the socket in time -> exit 1
#   any other start (RunAtLoad at login, a KeepAlive restart, or an automatic
#   readiness repair) over a foreign server -> exit 0, leave it alone
# A takeover closes every pane in that session, so it happens only on the
# operator's explicit request: that --fix writes its pid and process-start identity to
# ~/.firstmate/remote-herdr-takeover-<s>, and this guard consumes that one-shot
# marker and honors it only while the authorizing doctor is still running.
# bin/fm-remote-herdr-owner-lib.sh owns the owner discovery and the birth
# markers; FM_REMOTE_HERDR_GUARD_STOP_WAIT_TENTHS (default 50) bounds the
# release wait in tenths of a second. Decisions print to stdout, which launchd
# routes to the agent's log; a start can print more than one line.
#
# Detached start, off by default: Herdr accepts a session for `herdr machine
# add` only when its server leads its own process session, which a server that
# is the launchd job itself never does. When config/remote-herdr-detached-server
# under this script's own code root says `on`, on darwin only, the final step
# runs the same `herdr server --session <s>` as the leader of a new session in
# a child. This process stays the launchd job: it waits for the server, passes
# TERM, INT, and HUP on, kills a server still alive 4 seconds after TERM
# (launchd kills the job itself after 5, which would leave the server running),
# and ends with the server's own exit status or signal, so KeepAlive decides as
# it does without the setting. A setting that cannot be read or says anything
# else, and a host whose perl cannot provide setsid, log one line and start the
# server the ordinary way. If fork fails, log one line and exit non-zero so
# launchd retries. docs/configuration.md owns the setting.
set -u

SCRIPT_SELF=${BASH_SOURCE[0]}
SCRIPT_DIR=${SCRIPT_SELF%/*}
[ "$SCRIPT_DIR" != "$SCRIPT_SELF" ] || SCRIPT_DIR=.
SCRIPT_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR" && pwd -P)
# shellcheck source=bin/fm-remote-herdr-owner-lib.sh
. "$SCRIPT_DIR/fm-remote-herdr-owner-lib.sh"
# shellcheck source=bin/fm-remote-job-lib.sh
. "$SCRIPT_DIR/fm-remote-job-lib.sh"

usage() { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[ "$#" -eq 2 ] || usage
HERDR_BIN=$1
SESSION=$2
[ -n "$HERDR_BIN" ] && [ -x "$HERDR_BIN" ] || { printf 'fm-remote-herdr-guard: herdr is not executable: %s\n' "$HERDR_BIN" >&2; exit 1; }
[ -n "$SESSION" ] || usage
command -v jq >/dev/null 2>&1 || { printf 'fm-remote-herdr-guard: jq does not resolve on the launch agent PATH\n' >&2; exit 1; }
STOP_WAIT_TENTHS=${FM_REMOTE_HERDR_GUARD_STOP_WAIT_TENTHS:-50}

log() { printf 'fm-remote-herdr-guard: %s\n' "$*"; }

herdr_status() { # prints the session's status JSON, empty when herdr fails
  HERDR_SESSION="$SESSION" "$HERDR_BIN" status --json --session "$SESSION" 2>/dev/null || true
}

status_running() { # <status-json>
  [ "$(printf '%s' "$1" | jq -r '.server.running // false' 2>/dev/null)" = true ]
}

DETACHED_SETTING="${SCRIPT_DIR%/*}/config/remote-herdr-detached-server"

detached_server_enabled() {
  local value='' _
  [ -e "$DETACHED_SETTING" ] || [ -L "$DETACHED_SETTING" ] || return 1
  [ "$(fm_remote_job_platform)" = darwin ] || return 1
  if [ ! -f "$DETACHED_SETTING" ] || [ ! -r "$DETACHED_SETTING" ]; then
    log "$DETACHED_SETTING cannot be read; starting the server the ordinary way"
    return 1
  fi
  read -r value _ < "$DETACHED_SETTING" || true
  case "$value" in
    on) ;;
    off) return 1 ;;
    *) log "$DETACHED_SETTING says neither on nor off; starting the server the ordinary way"; return 1 ;;
  esac
  perl -MPOSIX=setsid -e 1 >/dev/null 2>&1 && return 0
  log "$DETACHED_SETTING is on but no perl with setsid resolves; starting the server the ordinary way"
  return 1
}

# The signals are held across the fork, so a TERM that lands before the
# handlers exist still reaches the server instead of orphaning it. macOS resets
# XPC_SERVICE_NAME to 0 in a forked child, so the child restores the label that
# fm_remote_herdr_owner_birth reads as the server's Aqua birth.
# shellcheck disable=SC2016 # Perl source, not shell expansions.
DETACHED_SUPERVISOR='
  use strict;
  use POSIX qw(setsid sigprocmask sigaction :signal_h);
  my $held = POSIX::SigSet->new(SIGTERM, SIGINT, SIGHUP);
  my $before = POSIX::SigSet->new;
  my $label = $ENV{XPC_SERVICE_NAME};
  sigprocmask(SIG_BLOCK, $held, $before);
  my $server = fork;
  if (!defined $server) {
    print "fm-remote-herdr-guard: fork failed; exiting so launchd retries\n";
    exit 1;
  }
  if (!$server) {
    setsid();
    $ENV{XPC_SERVICE_NAME} = $label if defined $label;
    sigprocmask(SIG_SETMASK, $before);
    exec { $ARGV[0] } @ARGV or POSIX::_exit(127);
  }
  $SIG{TERM} = sub { kill "TERM", $server; alarm 4 };
  $SIG{INT} = sub { kill "INT", $server };
  $SIG{HUP} = sub { kill "HUP", $server };
  $SIG{ALRM} = sub { kill "KILL", $server };
  sigprocmask(SIG_SETMASK, $before);
  waitpid $server, 0;
  my $status = $?;
  if (my $signal = $status & 127) {
    sigaction($signal, POSIX::SigAction->new("DEFAULT"));
    kill $signal, $$;
    exit 128 + $signal;
  }
  exit $status >> 8;
'

start_server() {
  if detached_server_enabled; then
    log "starting the herdr server for session $SESSION as its own session leader under this launch agent (pid $$)"
    exec perl -e "$DETACHED_SUPERVISOR" "$HERDR_BIN" server --session "$SESSION"
  fi
  log "starting the herdr server for session $SESSION inside this launch agent (pid $$)"
  exec "$HERDR_BIN" server --session "$SESSION"
}

STATUS=$(herdr_status)
if ! status_running "$STATUS"; then
  log "no server owns session $SESSION"
  start_server
fi

SOCKET=$(printf '%s' "$STATUS" | jq -r '.server.socket // empty' 2>/dev/null)
OWNER=$(fm_remote_herdr_socket_owner "$SOCKET"); OWNER_RC=$?
if [ "$OWNER_RC" -eq 2 ]; then
  log "session $SESSION is running but lsof does not resolve, so its server's birth cannot be proven"
  BIRTH=unknown
elif [ -z "$OWNER" ]; then
  log "session $SESSION is running but no herdr process could be proven to own ${SOCKET:-its socket}"
  BIRTH=unknown
else
  BIRTH=$(fm_remote_herdr_owner_birth "$OWNER")
fi

if fm_remote_herdr_birth_is_aqua "$BIRTH"; then
  log "session $SESSION is served by pid $OWNER born in the Aqua login session ($BIRTH); nothing to do"
  exit 0
fi

takeover_authorized() {
  local marker="${HOME:-}/.firstmate/remote-herdr-takeover-$SESSION" claimed pid='' start='' actual
  claimed="$marker.claimed.$$"
  mv -- "$marker" "$claimed" 2>/dev/null || return 1
  { IFS= read -r pid; IFS= read -r start; } < "$claimed" || true
  rm -f -- "$claimed"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$start" ] && kill -0 "$pid" 2>/dev/null || return 1
  actual=$(fm_remote_job_process_start "$pid") || return 1
  [ "$actual" = "$start" ]
}

if ! takeover_authorized; then
  log "session $SESSION is served by ${OWNER:+pid }${OWNER:-an unproven process} born outside the Aqua login session ($BIRTH); leaving it alone, because only the operator's fm-remote-doctor.sh --fix authorizes a takeover"
  exit 0
fi

log "session $SESSION is served by ${OWNER:+pid }${OWNER:-an unproven process} born outside the Aqua login session ($BIRTH); its panes cannot reach the login keychain, taking the session over"
HERDR_SESSION="$SESSION" "$HERDR_BIN" server stop --session "$SESSION" >/dev/null 2>&1 \
  || log "herdr server stop for session $SESSION did not succeed; waiting for the socket anyway"
i=0
while [ "$i" -lt "$STOP_WAIT_TENTHS" ]; do
  if ! status_running "$(herdr_status)"; then
    log "session $SESSION released its socket after $i tenths of a second"
    start_server
  fi
  sleep 0.1
  i=$((i + 1))
done
log "the foreign server for session $SESSION did not release its socket within $STOP_WAIT_TENTHS tenths of a second; exiting 1 so launchd retries"
exit 1
