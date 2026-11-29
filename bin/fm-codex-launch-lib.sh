# shellcheck shell=bash
# Firstmate-owned Codex launch profile: the one owner of the values every
# canonical Codex launch carries beyond its resolved profile.
# Sourced by bin/fm-spawn.sh (crewmate, scout, and secondmate launches) and by
# bin/fm-strategy.sh (which prints the matching flags for a Codex primary, whose
# launcher lives outside this repository).
#
# Fallback profile: a canonical Codex launch always names its model and effort.
# When nothing resolved them - no dispatch profile, no config/secondmate-harness
# token, no --model/--effort, or the literal "default" - fm-spawn uses these
# values instead of letting Codex fall back to the operator's ~/.codex/config.toml
# default, which may be a top-cost model at maximum reasoning effort. An explicit
# model or effort always wins; the fallback only fills an empty axis.
# shellcheck disable=SC2034 # Read by the sourcing caller.
FM_CODEX_FALLBACK_MODEL=gpt-6-sol
# shellcheck disable=SC2034 # Read by the sourcing caller.
FM_CODEX_FALLBACK_EFFORT=high
#
# Project-doc budget: AGENTS.md fits under Codex's default 32 KiB limit, but a
# repository's inherited instruction chain may be larger. Canonical launches
# raise the per-launch budget without changing the operator's Codex config.
# shellcheck disable=SC2034 # Read by the sourcing caller.
FM_CODEX_PROJECT_DOC_MAX_BYTES=131072
