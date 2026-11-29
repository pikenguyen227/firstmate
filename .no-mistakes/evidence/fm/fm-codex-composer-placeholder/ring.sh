#!/usr/bin/env bash
# Usage: ring.sh <bin-root> <state-dir> <herdr-target> <record-path>
# Calls the real fm_task_inbox_ring (the doorbell fm-send.sh rings) and prints its return code.
# rc 0 = rang, 1 = skipped (composer provenly holds pending text), 2 = send failed, 3 = endpoint dead.
set -u
export FM_STATE_OVERRIDE=$2
# shellcheck source=/dev/null
. "$1/fm-task-inbox-lib.sh"
rc=0; fm_task_inbox_ring herdr "$3" "$4" || rc=$?
echo "fm_task_inbox_ring rc=$rc"
