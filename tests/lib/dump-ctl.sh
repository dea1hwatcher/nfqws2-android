#!/bin/sh
# Prints the output of one nfqws2-ctl command, run against a fresh sandbox.
#
# Exists so tests written in another language (the WebUI contract test is Node)
# can check themselves against the real ctl instead of a hand-written fixture.
#
#   dump-ctl.sh json-status
#   dump-ctl.sh list-strategies
#   dump-ctl.sh both <out-dir>    # writes json-status.txt & list-strategies.txt in one sandbox
#
# The sandbox is removed afterwards, so the caller sees nothing but the output.

HERE=$(cd "$(dirname "$0")" && pwd)
TESTS_DIR=$(cd "$HERE/.." && pwd)
REPO_DIR=$(cd "$TESTS_DIR/.." && pwd)
. "$TESTS_DIR/lib/harness.sh"

sandbox_init
conf_reset
printf 'WATCHDOG=0\n' >> "$CONFDIR/nfqws2.conf"

if [ "$1" = "both" ] && [ -n "$2" ]; then
  ctl json-status
  if [ "$ctl_rc" -eq 0 ] && [ -n "$ctl_out" ]; then
    printf '%s\n' "$ctl_out" > "$2/json-status.txt"
  fi
  ctl list-strategies
  if [ "$ctl_rc" -eq 0 ]; then
    printf '%s\n' "$ctl_out" > "$2/list-strategies.txt"
  fi
else
  ctl "$@"
  printf '%s\n' "$ctl_out"
fi

sandbox_cleanup
