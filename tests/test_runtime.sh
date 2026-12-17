#!/bin/sh
# Run all groups or a named group under BusyBox ash. Each invocation owns its files.
set -eu
cd "$(dirname "$0")/.."
if [ "$#" = 0 ]; then
	for group in policy handoff players hal boot; do
		busybox ash tests/test_runtime.sh "$group"
	done
	exit 0
fi
case "$1" in policy|handoff|players|hal|boot) ;; *) echo "Unknown test group: $1" >&2; exit 2 ;; esac
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
. tests/runtime/fixture.sh
case "$1" in handoff|players) . tests/runtime/audio.sh ;; esac
# shellcheck disable=SC1090
. "tests/runtime/$1.sh"
