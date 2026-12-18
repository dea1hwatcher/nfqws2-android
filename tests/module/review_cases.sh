#!/bin/sh
# Sourced at the end of test_common under both shells, in its private sandbox.
section "verified snapshots and background operations"
sed '/^case "\$1" in$/,$d' "$MODDIR/service.sh" | sed '1,/^load_conf$/d' > "$SANDBOX/service-functions"
. "$SANDBOX/service-functions"
. "$MODDIR/lib/ctl/probe.sh"
. "$MODDIR/lib/ctl/bench.sh"
printf 'example.org' > "$LISTS_DIR/probe_hosts.list"
assert_eq example.org "$(health_hosts)" "one host without final LF is still tested"
( curl() { return 28; }; _health_uid0_rule() { :; }; health_probe )
assert_rc 1 $? "single-host curl timeout is a failure, not an unavailable test"
: > "$LISTS_DIR/probe_hosts.list"
health_probe
assert_rc 2 $? "an empty host list cannot certify a snapshot"
echo A > "$CONFFILE"
echo alpha > "$ACTIVE_FILE"
save_working_snapshot
old_id=$(snapshot_identity)
echo B > "$CONFFILE"
rm -f "$ACTIVE_FILE"
save_working_snapshot "$CONFFILE" "$old_id"
assert_rc 1 $? "a later edit cannot be published by an older probe"
assert_eq A "$(cat "$SNAPSHOT_DIR/nfqws2.conf")" "rejected snapshot preserves prior data"
save_working_snapshot
echo stale > "$ACTIVE_FILE"
rollback_to_snapshot
assert_no_file "$ACTIVE_FILE" "a snapshot without a name clears stale active state"
echo old > "$STATE_DIR/rollback_armed"
touch "$DESIRED_FILE"
(
  is_running() { return 0; }
  health_probe() { echo newer > "$STATE_DIR/rollback_armed"; return 0; }
  save_working_snapshot() { touch "$SANDBOX/stale"; }
  verify_replacement old 1 "$(snapshot_identity)" 321
)
assert_eq newer "$(cat "$STATE_DIR/rollback_armed")" "old verifier cannot disarm next restart"
assert_no_file "$SANDBOX/stale" "old verifier cannot save"
