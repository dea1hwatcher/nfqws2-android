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
echo original > "$SANDBOX/reserve"
( cp() { return 1; }; bench_restore "$SANDBOX/reserve" alpha true )
assert_rc 1 $? "restore errors propagate"
assert_file "$SANDBOX/reserve" "restore failure preserves backup"
assert_eq B "$(cat "$CONFFILE")" "restore failure preserves live data"
echo $$ > "$STATE_DIR/probe.pid"
probe_claim 2>/dev/null
assert_rc 1 $? "second probe cannot claim occupied slot"
probe_release 999999
assert_file "$STATE_DIR/probe.pid" "foreign cleanup cannot release a probe"
probe_release
assert_no_file "$STATE_DIR/probe.pid" "owner can release probe"

section "application aliases and reversible network settings"
. "$MODDIR/lib/ctl/conf.sh"
(
  is_running() { return 0; }
  app_mode_active() { return 1; }
  SERVICE="$SANDBOX/service-fails"
  echo 'exit 1' > "$SERVICE"
  cmd_apply_apps
)
assert_rc 1 $? "disabling the app filter surfaces firewall errors"
for alias_name in apps apps.list; do
  ( cmd_apply_apps() { return 17; }; _finalize_list_save "$alias_name" "$CONFDIR/apps.list" )
  assert_rc 17 $? "$alias_name re-applies the UID filter"
done
for alias_name in home home_wifi.list; do
  ( SERVICE="$SANDBOX/service-fails"; _finalize_list_save "$alias_name" "$HOME_FILE" )
  assert_rc 1 $? "$alias_name reports a failed home check"
done
(
  NFQWS_SYSNET="$SANDBOX/tether"
  iface="$NFQWS_SYSNET/rndis0"
  mkdir -p "$iface"
  echo 5 > "$iface/ifindex"; echo 200 > "$iface/tx_queue_len"
  settings() { :; }
  device_config() { :; }
  bpf_offload_detach() { :; }
  ip() { echo "$6" > "$iface/tx_queue_len"; }
  ENABLE_HOTSPOT=1
  apply_tether_offload
  apply_tether_offload
  restore_tether_offload
)
assert_eq 200 "$(cat "$SANDBOX/tether/rndis0/tx_queue_len")" "stop restores the original tether queue length"

section "bench resource ownership"
(
  bench_slot_stop() { :; }
  bench_chains_down() { :; }
  bench_wakelock_release() { touch "$SANDBOX/released"; }
  bench_purge keep_awake
)
assert_no_file "$SANDBOX/released" "slot cleanup preserves the current benchmark wakelock"
(
  kind=curl; bin=curl; target_domain=example.org
  probe_attempt() { echo 'ok 50'; }
  bench_check_quic 1
  probe_attempt() { echo 'fail timeout'; }
  bench_check_quic 2
)
assert_contains "$(cat "$STATE_DIR/bench_quic.$$.1")" "ok" "later candidate cannot change the winner QUIC verdict"
assert_contains "$(cat "$STATE_DIR/bench_quic.$$.2")" "blocked" "candidate QUIC verdicts stay separate"
