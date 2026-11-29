#!/usr/bin/env bash
# Usage: verdict.sh <bin-root> <herdr-target>
# Reads the live Herdr pane through the real backend adapter of the given
# checkout and prints the composer verdict and the extracted composer content.
set -u
BIN=$1 TARGET=$2
# shellcheck source=/dev/null
. "$BIN/fm-backend.sh"
fm_backend_source herdr
state=$(fm_backend_composer_state herdr "$TARGET" 2>/dev/null) || state="rc=$?"
if content=$(fm_backend_herdr_composer_content "$TARGET" 2>/dev/null); then :; else content="<extract rc=$?>"; fi
printf 'state=%s content=[%s]\n' "$state" "$content"
