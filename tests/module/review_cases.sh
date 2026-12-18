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
(
  svc_lock_acquire() { rm -f "$DESIRED_FILE"; }
  svc_lock_release() { :; }
  is_running() { return 0; }
  firewall_start() { touch "$SANDBOX/started"; }
  firewall_apply_locked
  is_running() { return 1; }
  start() { touch "$SANDBOX/started"; }
  watchdog_recover
)
assert_no_file "$SANDBOX/started" "stop wins over queued firewall and watchdog recovery"
rm -f "$HOME_PAUSED_FILE" "$HOME_OVERRIDE_FILE"
(
  VPN_PAUSE=1; HOME_WIFI=0; WL_PAUSE=0
  vpn_active() { return 0; }
  is_running() { return 0; }
  stop() { echo attempt >> "$SANDBOX/stops"; return 1; }
  home_check
  home_check
)
assert_no_file "$HOME_PAUSED_FILE" "failed pause never claims success"
assert_eq 2 "$(grep -c attempt "$SANDBOX/stops")" "failed pause can retry"
echo @vpn > "$HOME_PAUSED_FILE"
(
  VPN_PAUSE=0; HOME_WIFI=0; WL_PAUSE=0
  start() { return 1; }
  home_check
)
assert_file "$HOME_PAUSED_FILE" "failed resume retains pending pause"

section "queue identity, backup failures and probe ownership"
cat > "$MOCKBIN/mockfw" <<'EOF'
#!/bin/sh
echo "-A POSTROUTING -j nfqws_post"
echo "-A PREROUTING -j nfqws_pre"
echo "-A nfqws_post -j nfqws_qout"
echo "-A nfqws_pre -j NFQUEUE --queue-num 300 --queue-bypass"
echo "-A nfqws_qout -j NFQUEUE --queue-num $QUEUE_TEST"
EOF
chmod +x "$MOCKBIN/mockfw"
ENABLE_HOTSPOT=0; NFQUEUE_NUM=300
QUEUE_TEST="301 --queue-bypass"; export QUEUE_TEST
_firewall_family_ok mockfw
assert_rc 1 $? "fallback rejects mismatched queue in secondary chain"
QUEUE_TEST=300
_firewall_family_ok mockfw
assert_rc 1 $? "fallback requires queue-bypass"
QUEUE_TEST="300 --queue-bypass"
_firewall_family_ok mockfw
assert_rc 0 $? "fallback accepts complete queue endpoints"
