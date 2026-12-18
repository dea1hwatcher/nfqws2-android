#!/system/bin/sh

case "$0" in */*) MODDIR="${0%/*}" ;; *) MODDIR=. ;; esac
case "$MODDIR" in /*) ;; *) MODDIR="$(cd "$MODDIR" 2>/dev/null && pwd)" ;; esac
umask 077
. "$MODDIR/lib/common.sh"
load_conf

STARTED_FILE="$STATE_DIR/started_at"
STARTED_CS_FILE="$STATE_DIR/started_cs"

wait_for_process() { # <pid> <expected state: up|down> <timeout in 50 ms ticks>
  local pid="$1"
  local want="$2"
  local ticks="${3:-24}"
  local i=0
  local alive
  while [ "$i" -lt "$ticks" ]; do
    kill -0 "$pid" 2>/dev/null
    alive=$?
    if [ "$want" = "up" ] && [ "$alive" -eq 0 ]; then return 0; fi
    if [ "$want" = "down" ] && [ "$alive" -ne 0 ]; then return 0; fi
    sleep 0.05
    i=$((i + 1))
  done
  case "$want" in
    up) kill -0 "$pid" 2>/dev/null ;;
    down) ! kill -0 "$pid" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

# Stop the process recorded in a pidfile: TERM, wait, KILL. The pidfile is
# removed even when it holds a dead or foreign pid: a stale file claims a run.
kill_pidfile() { # <pidfile> [only_ours=0|1] -> 0 when a live process was stopped
  local pf="$1" only_ours="${2:-0}" pid
  [ -f "$pf" ] || return 1
  pid=$(cat "$pf" 2>/dev/null)
  rm -f "$pf"
  # pid 0 would address our own process group, never signal it
  case "$pid" in ''|0|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  if [ "$only_ours" = "1" ]; then
    pid_is_ours "$pid" || return 1
  fi
  kill -TERM "$pid" 2>/dev/null
  wait_for_process "$pid" down 20 || kill -KILL "$pid" 2>/dev/null
  return 0
}

# a leftover copy of our daemon still holds the queue: kill ours, not anyone
# else's nfqws2 process
kill_leftovers() {
  local p leftover
  leftover=$(our_pids)
  [ -n "$leftover" ] || return 0
  for p in $leftover; do kill -9 "$p" 2>/dev/null; done
  sleep 0.1
}

# both start() failures end with the log tail; keep it in one place
start_failed() {
  log_msg "$1"
  log_msg "Last log lines:"
  tail -n 8 "$NFQWS_LOG" 2>/dev/null | while IFS= read -r l; do log_msg "  $l"; done
  update_description failed "$1"
  firewall_stop
  sysctl_restore
}

# watchdog/netwatch: auto-restart, home Wi-Fi pause, VPN pause, whitelist pause, per-network strategies
wl_wanted() { [ "$WL_PAUSE" = "1" ] && { [ -f "$DESIRED_FILE" ] || [ -f "$HOME_PAUSED_FILE" ]; }; }
watchers_wanted() {
  if [ -f "$DESIRED_FILE" ]; then
    if [ "$WATCHDOG" = "1" ] || smart_active; then
      return 0
    fi
  fi
  [ "$HOME_WIFI" = "1" ] || [ "$NET_STRATEGY" = "1" ] || [ "$VPN_PAUSE" = "1" ] || [ "$WL_PAUSE" = "1" ]
}

# One start/replace at a time. A lock older than two minutes was left by a
# crashed run; home_check() uses the same rule for its own lock. A waiter stays
# for up to 15 s: a watchdog auto-restart holds the lock for seconds on a slow
# device, and failing the user's command meanwhile would be wrong.
svc_lock_dir() { printf '%s/service.lock' "$STATE_DIR"; }
dir_lock_acquire() { # <lock_dir> [max ticks of 0.2s]
  local lock="$1" i=0 max="${2:-75}" reap
  if [ -n "$(find "$lock" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
    reap="${lock}.reap"
    if mkdir "$reap" 2>/dev/null; then
      [ -n "$(find "$lock" -maxdepth 0 -mmin +2 2>/dev/null)" ] && rmdir "$lock" 2>/dev/null
      rmdir "$reap" 2>/dev/null || true
    fi
  fi
  while :; do
    mkdir "$lock" 2>/dev/null && return 0
    i=$((i + 1))
    [ "$i" -ge "$max" ] && return 1
    sleep 0.2 2>/dev/null || sleep 1
  done
}
dir_lock_release() { rmdir "$1" 2>/dev/null; }
svc_lock_acquire() { dir_lock_acquire "$(svc_lock_dir)" "${1:-75}"; }
svc_lock_release() { dir_lock_release "$(svc_lock_dir)"; }

start() {
  if is_running; then
    echo "Служба nfqws2 уже запущена (PID $(cat "$PIDFILE"))"
    return 0
  fi

  # replace_daemon() holds the same lock and calls start() to bring the new
  # process up; SVC_LOCK_HELD keeps start() from taking it a second time.
  local own_lock=1
  if [ "${SVC_LOCK_HELD:-0}" = "1" ]; then
    own_lock=0
  elif ! svc_lock_acquire; then
    log_msg "start: another start/replace holds $(svc_lock_dir) — nothing started"
    echo "Другой запуск уже выполняется" >&2
    return 1
  elif is_running; then
    # while we waited for the lock another operation brought the daemon up
    svc_lock_release
    echo "Служба nfqws2 уже запущена (PID $(cat "$PIDFILE" 2>/dev/null))"
    return 0
  fi
  if [ "$own_lock" = "1" ]; then
    trap 'svc_lock_release; exit 130' INT TERM
  fi

  _start_internal() {
    if [ ! -x "$NFQWS_BIN" ]; then
      chmod 0755 "$NFQWS_BIN" 2>/dev/null
      [ -x "$NFQWS_BIN" ] || { log_msg "Error: executable $NFQWS_BIN not found"; return 1; }
    fi
    local identity
    identity=$(snapshot_identity) || return 1
    local args="" dry_err err
    if [ "${SVC_PREVALIDATED:-0}" = "1" ] && [ -s "$ARGS_FILE" ]; then
      args=$(cat "$ARGS_FILE" 2>/dev/null)
    fi
    if [ -z "$args" ]; then
      err=$(validate_args_conf) || { log_msg "${err:-Error: arguments validation failed}"; return 1; }
      err=$(validate_strategy_blob_references "$CONFFILE") || { log_msg "${err:-Error: strategy blob or script file validation failed}"; return 1; }

      log_msg "Starting nfqws2..."
      kernel_modules
      rotate_logs start
      ensure_eol "$LISTS_DIR/auto.list"

      args=$(_startup_args)
      print_safe "$args" > "$ARGS_FILE"
      smart_net_update

      if ! dry_err=$(dry_run_check "$args"); then
        log_msg "Error: nfqws2 --dry-run check failed"
        printf '%s\n' "$dry_err" >> "$NFQWS_LOG"
        start_failed "Error: nfqws2 startup parameters invalid (--dry-run check rejected)."
        return 1
      fi
    else
      log_msg "Starting nfqws2..."
      ensure_eol "$LISTS_DIR/auto.list"
    fi
    if [ -f "$SK_PIDFILE" ]; then
      kill_pidfile "$SK_PIDFILE"
      smartkill_chain del
    fi

    # Orphaned nfqws2 holds NFQUEUE, causing EPERM on next bind.
    # Match by our module's --pidfile in cmdline; leave other modules intact.
    local op
    for op in $(pidof nfqws2 2>/dev/null); do
      tr '\0' ' ' < "/proc/$op/cmdline" 2>/dev/null | grep -qF -- "--pidfile=$PIDFILE" || continue
      log_msg "Найден потерянный nfqws2 (PID $op) — держит очередь $NFQUEUE_NUM, останавливаю"
      kill -KILL "$op" 2>/dev/null
      wait_for_process "$op" down 8
    done
    cd "$MODDIR/bin" || return 1
    set -f

    # built-in --daemon: nfqws2 reparents to init and writes its PID to $PIDFILE
    rm -f "$PIDFILE"
    "$NFQWS_BIN" --daemon --pidfile="$PIDFILE" $args >> "$NFQWS_LOG" 2>&1
    local res=$?
    set +f

    if [ "$res" -ne 0 ]; then
      start_failed "Error: nfqws2 exited with code $res."
      return 1
    fi

    local pid="" _pw=0
    while [ "$_pw" -lt 10 ]; do
      if [ -s "$PIDFILE" ]; then
        pid=$(cat "$PIDFILE" 2>/dev/null)
        [ -n "$pid" ] && break
      fi
      sleep 0.05
      _pw=$((_pw + 1))
    done

    if [ -z "$pid" ] || ! wait_for_process "$pid" up 24; then
      start_failed "Error: nfqws2 failed to start."
      return 1
    fi

    echo "$pid" > "$PIDFILE"
    protect_process "$pid"
    date +%s > "$STARTED_FILE"
    awk '{ printf "%d\n", $1 * 100 }' /proc/uptime > "$STARTED_CS_FILE" 2>/dev/null

    if [ "${SVC_KEEP_FW:-0}" = "1" ] && firewall_ok; then
      log_msg "Fast replace: preserving active firewall rules"
      if [ ! -f "$SYSCTL_STATE" ]; then
        system_config
      fi
    else
      # A successful command status alone does not prove both traffic hooks exist.
      if ! firewall_start || ! firewall_ok; then
        log_msg "Error: iptables rules failed to apply — traffic is not intercepted"
        # a daemon without rules is useless and a stale pidfile would claim it runs
        kill_pidfile "$PIDFILE"
        start_failed "Error: iptables rules failed to apply."
        return 1
      fi
      system_config
    fi
    if [ "$WAKELOCK" = "1" ]; then
      acquire_wakelock
    elif [ "${SVC_KEEP_FW:-0}" = "1" ]; then
      release_wakelock
    fi
    echo 1 > "$DESIRED_FILE"
    log_msg "nfqws2 started (PID $pid, Native Daemon)"
    update_description running
    # During a replace the traffic verdict for this configuration is not known
    # yet: replace_daemon saves the snapshot only after the gate agrees, so a
    # configuration that starts but passes no traffic never becomes the "working"
    # one that a rollback restores.
    if [ "${SVC_DEFER_SNAPSHOT:-0}" != "1" ] && health_probe && is_running; then
      save_working_snapshot "$CONFFILE" "$identity" || log_msg "Failed to persist verified snapshot"
    fi
    ensure_watchdog
    return 0
  }

  local ret=0
  _start_internal || ret=$?
  if [ "$own_lock" = "1" ]; then
    trap - INT TERM
    svc_lock_release
  fi
  return $ret
}

# Shared snapshot restore & restart helper used by both replace_restore_snapshot()
# (under an existing svc_lock) and rollback() (standalone or 5s Watchdog Gate).
_snapshot_restore_apply() { # [lock_held=0|1]
  local lock_held="${1:-0}" own_lock=0 res=0 prev_preval="${SVC_PREVALIDATED:-0}"
  local prev_lock_held="${SVC_LOCK_HELD:-0}" prev_keep_fw="${SVC_KEEP_FW:-0}" prev_defer="${SVC_DEFER_SNAPSHOT:-0}"
  if [ "$lock_held" != "1" ]; then
    if svc_lock_acquire; then
      own_lock=1
    else
      log_msg "Rollback: another start/replace holds $(svc_lock_dir)"
      return 1
    fi
  fi
  if ! rollback_to_snapshot || ! load_conf >/dev/null 2>&1; then
    log_msg "Rollback: failed to load working snapshot"
    if [ "$own_lock" = "1" ]; then
      svc_lock_release
    fi
    return 1
  fi
  SVC_LOCK_HELD=1
  SVC_KEEP_FW=0
  if is_running; then
    SVC_REPLACING=1
    stop >/dev/null 2>&1 || true
    SVC_REPLACING=0
  fi
  SVC_DEFER_SNAPSHOT=1
  SVC_PREVALIDATED=0
  start || res=$?
  SVC_PREVALIDATED="$prev_preval"
  SVC_DEFER_SNAPSHOT="$prev_defer"
  SVC_KEEP_FW="$prev_keep_fw"
  SVC_LOCK_HELD="$prev_lock_held"
  if [ "$own_lock" = "1" ]; then
    svc_lock_release
  fi
  if [ "$res" -eq 0 ]; then
    log_msg "Rollback: service successfully restored from working snapshot"
    printf '{"time":%d,"strategy":"%s","status":"restored"}\n' \
      "$(date +%s 2>/dev/null || echo 0)" "$(get_current_strategy)" > "$STATE_DIR/last_rollback.json"
  else
    log_msg "replace: the snapshot did not start either"
  fi
  return "$res"
}

# Restore the last working snapshot and bring the service up on it: used when a
# restart fails, or when the new configuration comes up but passes no traffic.
replace_restore_snapshot() {
  _snapshot_restore_apply 1
}

_wait_nfqws_queue_bound() {
  local qf="${PROC_NET_ROOT:-/proc/net}/netfilter/nfnetlink_queue"
  [ -r "$qf" ] || return 0
  local _qw=0
  while [ "$_qw" -lt 10 ]; do
    if awk -v q="$NFQUEUE_NUM" '$1 == q { f = 1 } END { exit !f }' "$qf" 2>/dev/null; then
      return 0
    fi
    sleep 0.05
    _qw=$((_qw + 1))
  done
  return 0
}

# Network I/O runs outside the lock. Commit the verdict only for the same
# generation, while holding the same lock as stop and replace.
verify_replacement() {
  local token="$1" baseline="$2" identity="$3" pid="$4" verdict=2
  [ "$(cat "$STATE_DIR/rollback_armed" 2>/dev/null)" = "$token" ] || return 0
  if is_running; then
    verdict=0
    health_probe || verdict=$?
    if [ "$verdict" = 1 ] && [ "$baseline" = 1 ]; then
      sleep 1.5 2>/dev/null || sleep 2
      verdict=0
      health_probe || verdict=$?
      if [ "$verdict" = 1 ] && [ -z "$(route_interface 2>/dev/null)" ]; then verdict=2; fi
    fi
  fi
  svc_lock_acquire || return 1
  trap 'svc_lock_release; exit 130' INT TERM
  if [ -f "$DESIRED_FILE" ] && [ "$(cat "$STATE_DIR/rollback_armed" 2>/dev/null)" = "$token" ]; then
    rm -f "$STATE_DIR/rollback_armed"
    if [ "$(snapshot_identity)" = "$identity" ]; then
      if ! is_running; then
        _snapshot_restore_apply 1
      elif [ "$(cat "$PIDFILE" 2>/dev/null)" = "$pid" ]; then
        if [ "$verdict" = 0 ]; then
          save_working_snapshot "$CONFFILE" "$identity" || log_msg "Failed to persist verified snapshot"
        elif [ "$verdict" = 1 ] && [ "$baseline" = 1 ]; then
          _snapshot_restore_apply 1
        fi
      fi
    fi
  fi
  trap - INT TERM
  svc_lock_release
}

replace_daemon() {
  if ! is_running; then
    start
    return $?
  fi

  if ! svc_lock_acquire; then
    log_msg "replace: another start/replace holds $(svc_lock_dir) — nothing done"
    echo "Другой запуск уже выполняется" >&2
    return 1
  fi
  trap 'svc_lock_release; exit 130' INT TERM

  _replace_internal() {
    local identity
    identity=$(snapshot_identity) || return 1
    local old_pid err args dry_err start_rc
    local caller_defer="${SVC_DEFER_SNAPSHOT:-0}"
    local caller_preval="${SVC_PREVALIDATED:-0}"
    local caller_lock="${SVC_LOCK_HELD:-0}"
    local caller_keep="${SVC_KEEP_FW:-0}"
    old_pid=$(cat "$PIDFILE" 2>/dev/null)
    if [ -z "$old_pid" ]; then
      log_msg "replace: no pidfile — restart skipped"
      return 1
    fi

    err=$(validate_args_conf) || { log_msg "${err:-Error: arguments validation failed}"; return 1; }
    if [ "$caller_preval" != "1" ]; then
      err=$(validate_strategy_blob_references "$CONFFILE") || { log_msg "${err:-Error: strategy blob or script file validation failed}"; return 1; }
    fi

    if [ "${SVC_ARGS_READY:-0}" = "1" ] && [ "$caller_preval" = "1" ] && [ -s "$ARGS_FILE" ]; then
      args=$(cat "$ARGS_FILE" 2>/dev/null)
    else
      args=$(_startup_args)
      print_safe "$args" > "$ARGS_FILE"
    fi
    smart_net_update

    if [ "$caller_preval" != "1" ]; then
      if ! dry_err=$(dry_run_check "$args"); then
        log_msg "Error: nfqws2 --dry-run check failed"
        printf '%s\n' "$dry_err" >> "$NFQWS_LOG"
        log_msg "New strategy parameters are invalid — existing process PID $old_pid preserved"
        return 1
      fi
    fi

    # Remember whether the *old* configuration passed traffic: only with a working
    # baseline can a failing probe after the restart be blamed on the new one.
    local base_ok=0
    if [ "${SVC_NO_ROLLBACK:-0}" != "1" ] && health_probe; then base_ok=1; fi

    # The kernel allows one listener per NFQUEUE number: a second BIND answers
    # -EBUSY, so a new daemon cannot run next to the old one. Stop first: a short
    # gap is what actually happens, instead of a "zero downtime" attempt that
    # always failed and logged a startup error on every restart.
    local want_fw_sig="" keep_fw=0
    if [ ! -f "$SK_PIDFILE" ] && [ -f "$FW_SIG_FILE" ]; then
      want_fw_sig=$(firewall_signature)
      if [ "$want_fw_sig" = "$(cat "$FW_SIG_FILE" 2>/dev/null)" ] && firewall_ok; then
        keep_fw=1
      fi
    fi

    log_msg "Restarting nfqws2 (NFQUEUE $NFQUEUE_NUM is exclusive, stopping first)"
    rotate_logs start
    SVC_LOCK_HELD=1
    SVC_REPLACING=1
    SVC_KEEP_FW="$keep_fw"
    stop >/dev/null 2>&1 || log_msg "replace: stop reported leftover rules — start will rebuild them"
    SVC_REPLACING=0

    SVC_DEFER_SNAPSHOT=1
    SVC_PREVALIDATED=1
    start
    start_rc=$?
    SVC_KEEP_FW="$caller_keep"
    SVC_PREVALIDATED="$caller_preval"
    SVC_DEFER_SNAPSHOT="$caller_defer"
    SVC_LOCK_HELD="$caller_lock"
    if [ "$start_rc" -ne 0 ]; then
      if [ "${SVC_NO_ROLLBACK:-0}" != "1" ]; then
        # the new configuration cannot come up: put the last working one back so
        # the phone is not left without a bypass until someone notices
        log_msg "replace: restart failed — restoring the last working snapshot"
        replace_restore_snapshot
      fi
      return 1
    fi

    # A daemon that is alive is not yet a working bypass. Traffic was fine before
    # the restart; if it is not fine now, twice in a row, the new configuration is
    # at fault and the old one comes back.
    if [ "$base_ok" = "1" ]; then
      _wait_nfqws_queue_bound
      local probe_rc=0
      health_probe || probe_rc=$?
      if [ "$probe_rc" = 1 ]; then
        sleep 1.5
        probe_rc=0
        health_probe || probe_rc=$?
        if [ "$probe_rc" = 1 ]; then
          log_msg "replace: the new configuration passes no traffic — restoring the last working snapshot"
          replace_restore_snapshot
          return 1
        fi
      fi
    fi

    # When benchmarking temporary candidates (SVC_DEFER_SNAPSHOT=1), never seed/overwrite
    # the user's working snapshot or arm the asynchronous 5s gate.
    if [ "$caller_defer" != "1" ] && [ "${SVC_NO_ROLLBACK:-0}" != 1 ]; then
      local gate_tok="$$.$(date +%s).$(cat "$STARTED_CS_FILE" 2>/dev/null)"
      printf '%s\n' "$gate_tok" > "$STATE_DIR/rollback_armed" || return 1
      local gate_pid
      gate_pid=$(cat "$PIDFILE" 2>/dev/null)
      ( sleep 5; verify_replacement "$gate_tok" "$base_ok" "$identity" "$gate_pid" ) >/dev/null 2>&1 &
    fi

    return 0
  }

  local ret=0
  _replace_internal || ret=$?
  trap - INT TERM
  svc_lock_release
  return $ret
}

rollback() {
  log_msg "Rollback requested"
  _snapshot_restore_apply 0
}

stop() {
  local own_lock=1
  if [ "${SVC_LOCK_HELD:-0}" = "1" ]; then
    own_lock=0
  elif ! svc_lock_acquire 25; then
    log_msg "stop: another start/replace holds $(svc_lock_dir) — aborting"
    return 1
  fi
  if [ "$own_lock" = "1" ]; then
    trap 'svc_lock_release; exit 130' INT TERM
  fi

  _stop_internal() {
    if [ "${SVC_MANUAL_STOP:-0}" = 1 ]; then
      rm -f "$HOME_PAUSED_FILE" "$HOME_OVERRIDE_FILE"
    fi
    if [ "${SVC_REPLACING:-0}" = "1" ]; then
      rm -f "$STARTED_FILE" "$STARTED_CS_FILE" "$STATE_DIR/rollback_armed"
    else
      rm -f "$DESIRED_FILE" "$STARTED_FILE" "$STARTED_CS_FILE" "$STATE_DIR/rollback_armed"
    fi
    if [ "${SVC_REPLACING:-0}" = "1" ] && [ "${SVC_KEEP_FW:-0}" = "1" ]; then
      kill_pidfile "$PIDFILE" 1
      kill_leftovers
      return 0
    fi
    release_wakelock
    kill_pidfile "$SK_PIDFILE"
    smartkill_chain del
    firewall_stop
    # Clean up benchmark chains: interrupted bench may leave rules behind,
    # but "stopped" must guarantee clean iptables.
    if [ "${_FW_BATCH_STOP_V4:-0}" = "1" ] && { [ "${_FW_BATCH_STOP_V6:-0}" = "1" ] || ! command -v ip6tables >/dev/null 2>&1; } && [ "${_FW_SAW_BENCH:-0}" = "0" ]; then
      local _bi=0 _bsaw_pid=0
      while [ "$_bi" -lt "$BENCH_SLOTS_MAX" ]; do
        [ -f "$STATE_DIR/bench_slot.$_bi.pid" ] && { _bsaw_pid=1; break; }
        _bi=$((_bi + 1))
      done
      if [ "$_bsaw_pid" = "1" ] && bench_leftovers; then bench_purge; fi
    else
      if bench_leftovers; then bench_purge; fi
    fi
    # kernel settings we tuned for the bypass go back to what they were
    sysctl_restore || log_msg "Some sysctl values could not be restored; journal retained"
    kill_pidfile "$PIDFILE" 1
    kill_leftovers

    # Any leftover chain/jump (IPv4 or IPv6, mangle/nat/filter) still routes traffic
    # without a listener: stopped must guarantee zero active module rules.
    if firewall_any_active; then
      log_msg "Error: iptables rules remained active — traffic queued to NFQUEUE without listener"
      return 1
    fi

    log_msg "nfqws2 stopped"
    update_description stopped
    return 0
  }

  local ret=0
  _stop_internal || ret=$?
  if [ "$own_lock" = "1" ]; then
    trap - INT TERM
    svc_lock_release
  fi
  return "$ret"
}


reload_lists() {
  is_running || { echo "Служба не запущена"; return 1; }
  kill -HUP "$(cat "$PIDFILE")" 2>/dev/null
  log_msg "Lists reloaded (SIGHUP)"
}

# Start a helper unless it already runs. Returns 0 when it was just started,
# 1 when it is running or the precondition failed.
ensure_helper() {
  local pf="$1"
  local sub="$2"
  local hp=""
  local hl="$STATE_DIR/helper_${2}.lock"
  shift 2
  # bare "$@" is a no-op with no args in dash, but be explicit about it
  [ $# -eq 0 ] || { "$@" || return 1; }
  dir_lock_acquire "$hl" 10 || return 1
  if [ -f "$pf" ]; then
    hp=$(cat "$pf" 2>/dev/null)
    case "$hp" in
      ''|0|*[!0-9]*) ;;
      *)
        if kill -0 "$hp" 2>/dev/null && { [ ! -r "/proc/$hp/cmdline" ] || tr '\0' ' ' < "/proc/$hp/cmdline" 2>/dev/null | grep -qF "service.sh"; }; then
          dir_lock_release "$hl"
          return 1
        fi
        ;;
    esac
  fi
  (
    exec 0</dev/null
    exec >/dev/null 2>&1
    if command -v setsid >/dev/null 2>&1; then
      exec setsid sh "$MODDIR/service.sh" "$sub"
    else
      exec sh "$MODDIR/service.sh" "$sub"
    fi
  ) &
  # Wait briefly for helper to write its PID before releasing lock so concurrent callers don't double-spawn
  local _hw=0 _hsleep=0.1
  if ! sleep 0.1 2>/dev/null; then _hsleep=1; fi
  while [ "$_hw" -lt 20 ]; do
    if [ -s "$pf" ] && [ "$(cat "$pf" 2>/dev/null)" != "$hp" ]; then break; fi
    sleep "$_hsleep"
    _hw=$((_hw + 1))
    [ "$_hsleep" = "1" ] && [ "$_hw" -ge 2 ] && break
  done
  dir_lock_release "$hl"
  return 0
}

ensure_watchdog() {
  # Terminate stuck connections while smart mode is active
  if is_running; then
    ensure_helper "$SK_PIDFILE" smartkill smart_active
  fi
  ensure_helper "$WL_PIDFILE" wlwatch wl_wanted
  if ! watchers_wanted; then
    return 0
  fi
  ensure_helper "$WD_PIDFILE" watchdog
  ensure_netwatch
}

# ── Smart mode: stuck connection reset ───────────────────────────────────
SK_CHAIN=nfqws_smartkill
smartkill_chain() { # <add|del>
  local c
  for c in iptables ip6tables; do
    command -v "$c" >/dev/null 2>&1 || continue
    if [ "$1" = add ]; then
      $c -w -t filter -N $SK_CHAIN 2>/dev/null
      $c -w -t filter -C OUTPUT -j $SK_CHAIN 2>/dev/null || $c -w -t filter -I OUTPUT 1 -j $SK_CHAIN 2>/dev/null
    else
      while $c -w -t filter -D OUTPUT -j $SK_CHAIN 2>/dev/null; do :; done
      $c -w -t filter -F $SK_CHAIN 2>/dev/null
      $c -w -t filter -X $SK_CHAIN 2>/dev/null
    fi
  done
}
smartkill() {
  echo $$ > "$SK_PIDFILE"
  protect_process
  trap 'smartkill_exit; exit 0' TERM INT HUP
  local w="$SMART_KILL_FILE.work" ver ip lp c up flush=0 n learn_at=0 lp_pid= every
  local stb
  local now_s
  # Discard requests from previous run before chain starts (ports may be reused)
  rm -f "$SMART_KILL_FILE"
  smartkill_chain add
  while :; do
    if dev_idle && [ ! -f "$NIGHT_FILE" ]; then
      sleep 10
    else
      sleep 3
    fi
    conf_refresh
    if ! is_running || ! smart_active; then break; fi
    read -r up _ < /proc/uptime; up=${up%.*}
    # Background training: once every SMART_LEARN_EVERY seconds per active network
    [ "$learn_at" = 0 ] && learn_at=$((up + 60))
    every=$SMART_LEARN_EVERY
    if [ -f "$SMART_TURBO_FILE" ]; then
      stb=$(cat "$SMART_TURBO_FILE" 2>/dev/null)
      now_s=$(date +%s 2>/dev/null)
      : "${now_s:=0}"
      if [ -n "$stb" ] && [ "$stb" -gt "$now_s" ] 2>/dev/null; then
        every=$SMART_TURBO_EVERY
        [ "$learn_at" -gt $((up + every)) ] && learn_at=$((up + every))
      fi
    fi
    # ночью во сне на зарядке — учится и во сне (night_learn_ok)
    if dev_idle && [ "${SMART_LEARN:-1}" = 1 ] && night_learn_ok; then
      if [ ! -f "$NIGHT_FILE" ]; then
        : > "$NIGHT_FILE"
        log_msg "ночное обучение: телефон спит на зарядке — умный режим учится, чтобы утром всё работало"
      fi
    elif [ -f "$NIGHT_FILE" ]; then
      rm -f "$NIGHT_FILE"
    fi
    if [ "${SMART_LEARN:-1}" = 1 ] && [ "$up" -ge "$learn_at" ]; then
      if ! dev_idle || [ -f "$NIGHT_FILE" ]; then
        learn_at=$((up + every))
        if [ -z "$lp_pid" ] || ! kill -0 "$lp_pid" 2>/dev/null; then
          sh "$MODDIR/bin/nfqws2-ctl" smart-learn-once </dev/null >/dev/null 2>&1 &
          lp_pid=$!
        fi
      fi
    fi
    if [ -s "$SMART_KILL_FILE" ]; then
      mv -f "$SMART_KILL_FILE" "$w" 2>/dev/null
      n=0
      while read -r ver ip lp; do
        case "$ver" in 4) c=iptables ;; 6) c=ip6tables ;; *) continue ;; esac
        case "$ip" in ''|*[!0-9a-fA-F.:]*) continue ;; esac
        case "$lp" in ''|*[!0-9]*) continue ;; esac
        $c -w -t filter -A $SK_CHAIN -p tcp -d "$ip" --sport "$lp" -j REJECT --reject-with tcp-reset 2>/dev/null && n=$((n + 1))
      done < "$w"
      rm -f "$w"
      [ "$n" -gt 0 ] && flush=$((up + 15))
    fi
    if [ "$flush" -gt 0 ] && [ "$up" -ge "$flush" ]; then
      iptables -w -t filter -F $SK_CHAIN 2>/dev/null; ip6tables -w -t filter -F $SK_CHAIN 2>/dev/null
      flush=0
    fi
  done
  smartkill_exit
}
smartkill_exit() {
  [ -n "$lp_pid" ] && kill "$lp_pid" 2>/dev/null
  smartkill_chain del 2>/dev/null
  [ "$(cat "$SK_PIDFILE" 2>/dev/null)" = "$$" ] && rm -f "$SK_PIDFILE"
  rm -f "$STATE_DIR/conf_seen.$$"
}
# A network switch may reach home_check before the next watcher tick.
wl_pause_active() {
  local stamp owner net
  [ "$WL_PAUSE" = 1 ] || return 1
  [ -s "$WL_FILE" ] || return 1
  read -r stamp owner < "$WL_FILE"
  case "$stamp" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$owner" ] || return 0  # Legacy timestamp-only marker
  net=$(cat "$SMART_NET_FILE" 2>/dev/null)
  [ -z "$net" ] || [ "$owner" = "$net" ]
}

# Mobile operator whitelist detection loop: pauses bypass while active
wlwatch() {
  echo $$ > "$WL_PIDFILE"
  protect_process
  trap 'wlwatch_exit; exit 0' TERM INT HUP
  local up next=0 pend=0 net last="" res slept=0 stamp owner
  while :; do
    sleep 5
    conf_refresh
    wl_wanted || break
    # спячка: проверять белые списки незачем — по пробуждении сразу
    if dev_idle; then slept=1; sleep 25; continue; fi
    if [ "$slept" = 1 ]; then slept=0; next=0; fi
    read -r up _ < /proc/uptime; up=${up%.*}
    net=$(cat "$SMART_NET_FILE" 2>/dev/null)
    [ -n "$net" ] || { pend=0; next=0; continue; }
    if [ "$net" != "$last" ]; then
      if [ -f "$WL_FILE" ]; then
        # Older markers contain only a timestamp. Bind them to the last
        # observed network until the next successful measurement.
        owner=""
        read -r stamp owner < "$WL_FILE"
        owner=${owner:-$last}
        if [ -n "$owner" ] && [ "$owner" != "$net" ]; then
          rm -f "$WL_FILE"
          sh "$MODDIR/service.sh" home_check >/dev/null 2>&1
        fi
      fi
      last="$net"; next=0; pend=0
    fi
    [ "$up" -ge "$next" ] || continue
    # VPN tunnels the traffic elsewhere; Wi-Fi still needs the check (a phone
    # sharing mobile data brings the carrier whitelist onto the Wi-Fi network).
    if vpn_active; then
      [ -f "$WL_FILE" ] && { rm -f "$WL_FILE"; sh "$MODDIR/service.sh" home_check >/dev/null 2>&1; }
      pend=0; next=$((up + 60)); continue
    fi
    res=$(wl_probe)
    if [ "$net" != "$(cat "$SMART_NET_FILE" 2>/dev/null)" ]; then
      pend=0; next=0; continue
    fi
    case "$res" in
      whitelist)
        if [ -f "$WL_FILE" ]; then
          next=$((up + 120))
        elif [ "$pend" -gt 0 ] && [ $((up - pend)) -ge 20 ]; then
          printf '%s %s\n' "$(date +%s)" "$net" > "$WL_FILE"
          pend=0; next=$((up + 120))
          sh "$MODDIR/service.sh" home_check >/dev/null 2>&1
        else
          [ "$pend" -gt 0 ] || pend=$up
          next=$((up + 20))
        fi ;;
      normal)
        pend=0; next=$((up + 300))
        [ -f "$WL_FILE" ] && { rm -f "$WL_FILE"; sh "$MODDIR/service.sh" home_check >/dev/null 2>&1; } ;;
      *) pend=0; next=$((up + 60)) ;;
    esac
  done
  if [ "$WL_PAUSE" != "1" ] && [ -f "$WL_FILE" ]; then rm -f "$WL_FILE"; sh "$MODDIR/service.sh" home_check >/dev/null 2>&1; fi
  wlwatch_exit
}
wlwatch_exit() {
  [ "$(cat "$WL_PIDFILE" 2>/dev/null)" = "$$" ] && rm -f "$WL_PIDFILE"
  rm -rf "$STATE_DIR/conf_seen.$$" "$STATE_DIR/wlprobe.$$" 2>/dev/null
}
conf_refresh() {
  local st="$STATE_DIR/conf_seen.$$"
  if [ ! -f "$st" ] || [ "$CONFFILE" -nt "$st" ]; then
    : > "$st"
    load_conf >/dev/null 2>&1
  fi
}

# Rebuild rules on events, not on a timer. Routers use a netfilter.d firmware
# hook for this; ip monitor is the Android equivalent. Watchdog is the
# fallback where ip monitor is unsupported
ensure_netwatch() {
  watchers_wanted || return 0
  ensure_helper "$WN_PIDFILE" netwatch has_ip || return 0
}

# Watchdog and netwatch revive each other: a killed helper otherwise stayed
# dead until a manual restart, so leaving home no longer lifted the pause.
watcher_revive() { # <netwatch|watchdog>
  case "$1" in
    netwatch) ensure_helper "$WN_PIDFILE" netwatch has_ip && log_msg "watchdog: netwatch was down, restarted" ;;
    watchdog) ensure_helper "$WD_PIDFILE" watchdog && log_msg "netwatch: watchdog was down, restarted" ;;
  esac
  return 0
}

# Network signature: outgoing interface dev and VPN/Wi-Fi flags.
# Changes immediately signal netwatch to update smart mode and firewall rules.
net_signature() {
  local dev
  dev=$(route_interface)
  printf '%s|%s|%s' "$dev" "$(vpn_active && echo vpn)" "$(on_wifi && echo wifi)"
}

# Network change handling: DNS, smart mode, firewall rules, home/carrier check.
netwatch_apply() { # <reason for log>
  local _n_ssid=0 _n_vpn=0
  if [ "$HOME_WIFI" = "1" ] || [ "$NET_STRATEGY" = "1" ] || smart_active; then _n_ssid=1; fi
  [ "$VPN_PAUSE" = "1" ] && _n_vpn=1
  net_tick_begin "$_n_ssid" "$_n_vpn"
  local sig
  sig=$(net_signature)
  # connection returned (no route before -> route present): phone is not idle
  case "$netsig" in '|'*) case "$sig" in '|'*) ;; *)
    rm -f "$IDLE_FILE" 2>/dev/null
    log_msg "netwatch: connection returned ($1)" ;; esac ;; esac
  netsig="$sig"
  smart_net_update
  # No default route: there is nothing for the rules to act on, and rebuilding
  # them inline would block the event loop for a full iptables pass (~9 s under
  # slow process spawns). A connection returning during that window would only
  # be noticed after the rebuild, leaving smart mode reporting "offline" long
  # after the route was back. Keep the rules; the return event rebuilds them.
  case "$sig" in
    '|'*) ;;
    *)
      if [ -f "$DESIRED_FILE" ] && is_running; then
        if [ -n "$ISP_INTERFACE" ] || [ "$ENABLE_HOTSPOT" = "1" ] || ! firewall_ok; then
          log_msg "netwatch: network changed ($1) — rebuilding rules"
          ( firewall_apply_locked )
        else
          log_msg "netwatch: network changed ($1) — rules intact"
        fi
      fi
      ;;
  esac
  ( home_check )
  ( network_strategy_check )
  net_tick_end
}

netwatch() {
  has_ip || return 0
  echo $$ > "$WN_PIDFILE"
  protect_process

  local wake=0
  local mon=""
  local reader=""
  local sp=""
  local netsig
  local rq=""
  local base=0
  local d
  local backoff=2
  local started
  local up
  local me=$$
  local fifo="$STATE_DIR/netwatch.fifo"
  netsig=$(net_signature)
  trap 'wake=1' USR1
  trap 'kill -TERM "$mon" "$reader" "$sp" 2>/dev/null; wait "$mon" "$reader" "$sp" 2>/dev/null; rm -f "$WN_PIDFILE" "$fifo" "$STATE_DIR/conf_seen.$$"; exit 0' TERM INT HUP
  read -r up _ < /proc/uptime; base=${up%.*}; rq="${NW_RECHECK:-3 10 30}"
  while :; do
    if [ -z "$mon" ] || ! kill -0 "$mon" 2>/dev/null; then
      if [ -n "$mon" ]; then
        kill -TERM "$reader" 2>/dev/null
        wait "$reader" 2>/dev/null
        read -r up _ < /proc/uptime
        up="${up%.*}"
        if [ -n "$up" ] && [ -n "${started:-}" ] && [ $(( up - started )) -lt 10 ]; then
          sleep "$backoff"; if [ "$backoff" -lt 60 ]; then backoff=$((backoff * 2)); fi
        else backoff=2; fi
      fi
      rm -f "$fifo"; mkfifo "$fifo" 2>/dev/null || { sleep 60; continue; }
      while IFS= read -r _; do kill -USR1 "$me" 2>/dev/null || exit 0; done < "$fifo" &
      reader=$!
      ip monitor route link > "$fifo" 2>/dev/null &
      mon=$!
      read -r up _ < /proc/uptime; started=${up%.*}
    fi
    if [ "$wake" = 0 ]; then
      d=60
      if [ -n "$rq" ]; then
        read -r up _ < /proc/uptime; set -- $rq
        d=$(( base + $1 - ${up%.*} )); [ "$d" -lt 1 ] && d=1
      fi
      sleep "$d" & sp=$!
      [ "$wake" = 1 ] || wait "$sp"
      kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null; sp=""
    fi
    conf_refresh
    watchers_wanted || break
    watcher_revive watchdog
    if [ "$wake" = 1 ]; then
      while [ "$wake" = 1 ]; do wake=0; sleep 1; done
      netwatch_apply "ip monitor"
      read -r up _ < /proc/uptime; base=${up%.*}; rq="${NW_RECHECK:-3 10 30}"
      continue
    fi
    if [ -n "$rq" ]; then
      read -r up _ < /proc/uptime
      set -- $rq
      if [ $(( ${up%.*} - base )) -ge "$1" ]; then
        shift; rq="$*"
        if [ "$(net_signature)" != "$netsig" ]; then netwatch_apply "recheck"
        else
          smart_net_update
          [ -z "$rq" ] && { ( home_check ); ( network_strategy_check ); }
        fi
      fi
    fi
  done
  kill -TERM "$mon" "$reader" "$sp" 2>/dev/null
  rm -f "$WN_PIDFILE" "$fifo" "$STATE_DIR/conf_seen.$$"
}

# Auto-restart streak, kept in a file: a watchdog that dies (or a reboot) must
# not reset a failing loop into fast retries. A streak older than an hour counts
# as a fresh problem.
watchdog_fail_count() {
  local f="$STATE_DIR/watchdog_fails"
  local n=0
  local t=0
  local now
  now=$(date +%s 2>/dev/null || echo 0)
  if [ -f "$f" ]; then
    read -r n t < "$f" 2>/dev/null
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    case "$t" in ''|*[!0-9]*) t=0 ;; esac
    if [ "$now" -gt 0 ] && [ $((now - t)) -gt 3600 ]; then n=0; fi
  fi
  printf '%s' "$n"
}
watchdog_fail_set() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  printf '%s %s\n' "$1" "$(date +%s 2>/dev/null || echo 0)" > "$STATE_DIR/watchdog_fails"
}

watchdog_recover() {
  svc_lock_acquire 10 || return 1
  trap 'svc_lock_release; exit 130' INT TERM
  if [ -f "$DESIRED_FILE" ] && ! is_running; then
    if [ -f "$STATE_DIR/rollback_armed" ] && [ -f "$SNAPSHOT_DIR/nfqws2.conf" ]; then
      log_msg "watchdog: crash detected while rollback_armed — triggering auto-rollback"
      _snapshot_restore_apply 1
    else
      rm -f "$STATE_DIR/rollback_armed"
      firewall_stop
      SVC_LOCK_HELD=1 start
    fi
  fi
  trap - INT TERM
  svc_lock_release
}

watchdog() {
  echo $$ > "$WD_PIDFILE"
  trap 'rm -f "$WD_PIDFILE" "$IDLE_FILE" "$STATE_DIR/conf_seen.$$"; exit 0' INT TERM EXIT
  protect_process
  local fails=0
  local tick=0
  local dpid
  local last_dpid=""
  local per=20
  local kb
  local lkb=""
  local act=0
  local up
  local slept=0
  local sm=0
  local _run=0 _wn_alive=0
  rm -f "$IDLE_FILE" "$NIGHT_FILE"
  while :; do
    sleep "$per"
    conf_refresh
    watchers_wanted || break
    tick=$((tick + 1))
    # roughly once a minute (every 3 minutes while idle): is netwatch alive?
    [ $((tick % 3)) -eq 0 ] && watcher_revive netwatch

    # спячка: если трафик за тик меньше IDLE_KBPS КБ/с — телефон в простое
    read -r up _ < /proc/uptime; up=${up%.*}
    kb=$(net_kbytes)
    if [ "$act" = 0 ]; then act=$up; fi
    if [ -f "$NIGHT_FILE" ]; then
      if screen_on; then act=$up; fi
    elif [ -n "$lkb" ] && [ -n "$kb" ]; then
      if [ $((kb - lkb)) -gt $((IDLE_KBPS * per)) ]; then
        act=$up
      fi
    fi
    lkb=$kb
    if [ "$per" = 20 ] && [ $((up - act)) -ge "$IDLE_AFTER" ]; then
      per=60
      : > "$IDLE_FILE"
      slept=$act
      sm=$(( ($(mod_now) - ((up - act) / 60) % 1440 + 1440) % 1440 ))
      log_msg "спячка: $((IDLE_AFTER / 60)) мин почти без трафика — фоновые проверки реже, обучение — по пробуждении"
    elif [ "$per" = 60 ]; then
      if [ "$act" = "$up" ] || [ ! -f "$IDLE_FILE" ]; then
        act=$up
        per=20
        rm -f "$IDLE_FILE" "$NIGHT_FILE"
        tick=0
        if [ $((up - slept)) -ge "$USAGE_LONG" ]; then
          usage_add sleep "$sm"
          usage_add wake "$(mod_now)"
        fi
        log_msg "пробуждение: снова трафик — фоновые проверки как обычно"
      fi
    fi

    if [ $((tick % 3)) -eq 0 ]; then
      local _w_ssid=0 _w_vpn=0
      if [ "$HOME_WIFI" = "1" ] || [ "$NET_STRATEGY" = "1" ] || smart_active; then _w_ssid=1; fi
      [ "$VPN_PAUSE" = "1" ] && _w_vpn=1
      if [ "$_w_ssid" = "1" ] || [ "$_w_vpn" = "1" ]; then
        net_tick_begin "$_w_ssid" "$_w_vpn"
      fi
      if [ "$HOME_WIFI" = "1" ] || [ "$VPN_PAUSE" = "1" ] || [ "$WL_PAUSE" = "1" ] || [ -f "$HOME_PAUSED_FILE" ]; then
        ( home_check )
      fi
      if [ "$NET_STRATEGY" = "1" ]; then
        ( network_strategy_check )
      fi
      _run=0
      is_running && _run=1
      if [ "$_run" -eq 1 ] && smart_active; then
        smart_net_update
      fi
      net_tick_end
    else
      _run=0
      is_running && _run=1
    fi
    [ "$WATCHDOG" = "1" ] || continue
    [ -f "$DESIRED_FILE" ] || continue

    if [ "$_run" -eq 0 ]; then
      # Another start/replace actively holds service.lock: never tear down its
      # firewall rules mid-setup or race with it; retry next tick only if stale.
      if [ -d "$(svc_lock_dir)" ] && [ -z "$(find "$(svc_lock_dir)" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
        continue
      fi
      if [ -f "$STATE_DIR/rollback_armed" ]; then
        ( watchdog_recover )
        continue
      fi
      # the streak lives on disk: a reboot or a restarted watchdog must not turn
      # a failing loop back into an endless fast retry
      fails=$(watchdog_fail_count)
      fails=$((fails + 1))
      watchdog_fail_set "$fails"
      log_msg "watchdog: nfqws2 is inactive, auto-restarting (#$fails)..."
      ( watchdog_recover )
      # first attempts are quick (crashes are usually transient), later ones back
      # off so a broken configuration cannot spin forever (interruptible by stop/disable)
      local _wait_sec=0 _sw=0
      case "$fails" in
        1|2|3) sleep 2 ;;
        4) log_msg "watchdog: $fails restarts in a row — waiting a minute"; _wait_sec=60 ;;
        5) log_msg "watchdog: $fails restarts in a row — waiting five minutes"; _wait_sec=300 ;;
        *) log_msg "watchdog: $fails restarts in a row — waiting fifteen minutes"; _wait_sec=900 ;;
      esac
      while [ "$_sw" -lt "$_wait_sec" ]; do
        conf_refresh
        watchers_wanted || break
        [ -f "$DESIRED_FILE" ] || break
        is_running && break
        sleep 5
        _sw=$((_sw + 5))
      done
      continue
    fi

    # survived a full cycle: the streak is over
    if [ "$fails" -ne 0 ]; then
      fails=0
      rm -f "$STATE_DIR/watchdog_fails" 2>/dev/null
    fi

    # keep the daemon and watchdog protected from lmk (re-pin on PID change or every 5 min)
    dpid=$(cat "$PIDFILE" 2>/dev/null)
    if [ -n "$dpid" ] && { [ "$dpid" != "$last_dpid" ] || [ $((tick % 15)) -eq 0 ]; }; then
      protect_process "$dpid"
      last_dpid="$dpid"
    fi
    [ $((tick % 15)) -eq 0 ] && protect_process

    # fast iptables recovery after a network switch; check less frequently while netwatch monitors live events
    _wn_alive=0
    [ -f "$WN_PIDFILE" ] && kill -0 "$(cat "$WN_PIDFILE" 2>/dev/null)" 2>/dev/null && _wn_alive=1
    if { [ "$_wn_alive" = "0" ] || [ $((tick % 3)) -eq 0 ]; } && [ -f "$DESIRED_FILE" ] && [ ! -d "$(svc_lock_dir)" ] && ! firewall_ok; then
      log_msg "watchdog: iptables rules flushed by system — restoring"
      ( firewall_apply_locked )
    fi
    [ $((tick % 25)) -eq 0 ] && rotate_logs

    # periodic background updates for smart mode (every ~5 min when active)
    if [ "$per" = 20 ] && [ $((tick % 15)) -eq 0 ] && smart_active; then
      if dpi_ttl_due; then
        ( sh "$MODDIR/bin/nfqws2-ctl" dpi-distance </dev/null >/dev/null 2>&1 & )
      fi
      local tgws_t=0
      [ -f "$STATE_DIR/tgws_updated" ] && tgws_t=$(cat "$STATE_DIR/tgws_updated" 2>/dev/null)
      case "$tgws_t" in ''|*[!0-9]*) tgws_t=0 ;; esac
      if [ ! -f "$STATE_DIR/tgws_updated" ] || [ $(( $(date +%s 2>/dev/null || echo 0) - tgws_t )) -ge 86400 ]; then
        ( sh "$MODDIR/bin/nfqws2-ctl" tgws-update </dev/null >/dev/null 2>&1 & )
      fi
    fi
  done
  rm -f "$WD_PIDFILE" "$IDLE_FILE" "$STATE_DIR/conf_seen.$$"
}

# home Wi-Fi, VPN, and whitelist pause: home Wi-Fi, active VPN, or carrier whitelisting pause the service.
# A manual start there is remembered in home_override while that condition stays (@vpn, @wl or SSID).
home_check() {
  dir_lock_acquire "$STATE_DIR/home.lock" 25 || return 0
  trap 'dir_lock_release "$STATE_DIR/home.lock"; exit 130' INT TERM

  local ssid=""
  local vpn=0
  local wl=0
  local ovr=""
  local want=""
  [ "$HOME_WIFI" = "1" ] && ssid=$(current_ssid)
  [ "$VPN_PAUSE" = "1" ] && vpn_active && vpn=1
  wl_pause_active && wl=1
  [ -f "$HOME_OVERRIDE_FILE" ] && ovr=$(cat "$HOME_OVERRIDE_FILE" 2>/dev/null)
  case "$ovr" in
    '') ;;
    @vpn) [ "$vpn" = 1 ] || { rm -f "$HOME_OVERRIDE_FILE"; ovr=""; } ;;
    @wl)  [ "$wl" = 1 ] || { rm -f "$HOME_OVERRIDE_FILE"; ovr=""; } ;;
    *)    [ "$ovr" = "$ssid" ] || { rm -f "$HOME_OVERRIDE_FILE"; ovr=""; } ;;
  esac

  if [ "$vpn" = 1 ] && [ "$ovr" != "@vpn" ]; then
    want="@vpn"
  elif [ "$wl" = 1 ] && [ "$ovr" != "@wl" ]; then
    want="@wl"
  elif [ "$HOME_WIFI" = "1" ] && ssid_is_home "$ssid" && [ "$ovr" != "$ssid" ]; then
    want="$ssid"
  fi

  local rc=0
  if [ -z "$want" ] && [ ! -f "$HOME_PAUSED_FILE" ]; then
    trap - INT TERM
    dir_lock_release "$STATE_DIR/home.lock"
    return 0
  fi
  if ! svc_lock_acquire 25; then
    rc=1
  else
    trap 'svc_lock_release; dir_lock_release "$STATE_DIR/home.lock"; exit 130' INT TERM
    if [ -n "$want" ]; then
      if is_running || [ -f "$DESIRED_FILE" ]; then
        # A failed stop may already have removed desired. Keep a retry marker.
        if SVC_LOCK_HELD=1 stop >/dev/null 2>&1; then
          case "$want" in
            @vpn) log_msg "VPN active — bypass paused" ;;
            @wl)  log_msg "Carrier whitelist active — bypass paused" ;;
            *)    log_msg "Home Wi-Fi «$want» — bypass paused" ;;
          esac
          printf '%s' "$want" > "$HOME_PAUSED_FILE" || rc=1
        else
          echo 1 > "$DESIRED_FILE"
          rc=1
        fi
      elif [ -f "$HOME_PAUSED_FILE" ]; then
        printf '%s' "$want" > "$HOME_PAUSED_FILE" || rc=1
      fi
      if [ "$rc" = 0 ] && [ -f "$HOME_PAUSED_FILE" ]; then
        update_description paused "$want"
      fi
    elif [ -f "$HOME_PAUSED_FILE" ]; then
      if ( SVC_LOCK_HELD=1 start >/dev/null 2>&1 ); then
        case "$(cat "$HOME_PAUSED_FILE" 2>/dev/null)" in
          @vpn) log_msg "VPN disconnected — bypass resumed" ;;
          @wl)  log_msg "Carrier whitelist ended — bypass resumed" ;;
          *)    log_msg "Home Wi-Fi no longer active — bypass resumed" ;;
        esac
        rm -f "$HOME_PAUSED_FILE"
      else
        log_msg "Failed to resume bypass after pause"
        rc=1
      fi
    fi
    svc_lock_release
  fi
  trap - INT TERM
  dir_lock_release "$STATE_DIR/home.lock"
  return "$rc"
}

# On a network change apply the strategy saved for that network
network_strategy_check() {
  [ "$NET_STRATEGY" = "1" ] || return 0
  is_running || return 0
  [ -f "$HOME_PAUSED_FILE" ] && return 0 # keep the strategy during a home, VPN, or whitelist pause

  dir_lock_acquire "$STATE_DIR/netcheck.lock" 25 || return 0
  trap 'dir_lock_release "$STATE_DIR/netcheck.lock"; exit 130' INT TERM

  local cur_net last_net saved cur_strat
  cur_net=$(current_network_key 2>/dev/null)
  if [ -z "$cur_net" ]; then
    trap - INT TERM
    dir_lock_release "$STATE_DIR/netcheck.lock"
    return 0
  fi
  last_net=$(cat "$STATE_DIR/last_network" 2>/dev/null)

  if [ "$cur_net" != "$last_net" ]; then
    printf '%s' "$cur_net" > "$STATE_DIR/last_network"
    saved=$(load_net_strategy "$cur_net" 2>/dev/null)
    cur_strat=$(get_current_strategy 2>/dev/null)
    if [ -n "$saved" ] && [ "$saved" != "$cur_strat" ]; then
      log_msg "Network changed to $(current_network_title 2>/dev/null || echo "$cur_net") — switching to saved strategy «$saved»"
      if sh "$MODDIR/bin/nfqws2-ctl" set-strategy "$saved" >/dev/null 2>&1; then
        load_conf >/dev/null 2>&1 || true
        if ! ( SVC_PREVALIDATED=1 replace_daemon >/dev/null 2>&1 ); then
          # If replace_daemon rolled back to working snapshot, keep the healthy daemon alive
          if ! is_running; then
            ( stop >/dev/null 2>&1; start >/dev/null 2>&1 )
          fi
        fi
      fi
    fi
  fi
  trap - INT TERM
  dir_lock_release "$STATE_DIR/netcheck.lock"
  return 0
}

# Manual start clears the pause; on a home network or active VPN it records the condition as
# an override (@vpn or SSID) so the bypass keeps running there
manual_start() {
  local ssid
  rm -f "$HOME_PAUSED_FILE"
  if [ "$VPN_PAUSE" = "1" ] && vpn_active; then
    printf '@vpn' > "$HOME_OVERRIDE_FILE"
  elif wl_pause_active; then
    printf '@wl' > "$HOME_OVERRIDE_FILE"
  elif [ "$HOME_WIFI" = "1" ] && ssid=$(current_ssid) && ssid_is_home "$ssid"; then
    printf '%s' "$ssid" > "$HOME_OVERRIDE_FILE"
  fi
  start
}

# Boot/autostart respects disable, VPN pause, carrier whitelist pause, and Home Wi-Fi pause without
# setting user override files.
autostart_service() {
  [ -f "$CONFDIR/disable" ] && { log_msg "Found $CONFDIR/disable — autostart skipped"; update_description disabled; return 0; }
  local ssid
  if [ "$AUTOSTART" = "1" ] || [ -f "$DESIRED_FILE" ]; then
    if [ "$VPN_PAUSE" = "1" ] && vpn_active; then
      log_msg "VPN active — autostart deferred until disconnected"
      printf '@vpn' > "$HOME_PAUSED_FILE"
      update_description paused "@vpn"
    elif wl_pause_active; then
      log_msg "Carrier whitelist active — autostart deferred until ended"
      printf '@wl' > "$HOME_PAUSED_FILE"
      update_description paused "@wl"
    elif [ "$HOME_WIFI" = "1" ] && ssid=$(current_ssid) && ssid_is_home "$ssid"; then
      log_msg "Home Wi-Fi «$ssid» — autostart deferred until disconnected"
      printf '%s' "$ssid" > "$HOME_PAUSED_FILE"
      update_description paused "$ssid"
    else
      is_running || start || log_msg "Autostart failed"
    fi
  else
    is_running || update_description stopped
  fi
  ensure_watchdog
}

status_service() {
  if is_running; then
    echo "Служба NFQWS2 запущена (PID $(cat "$PIDFILE"))"
  else
    echo "Служба NFQWS2 остановлена"
  fi
}

firewall_apply_locked() {
  local own=0 rc=0
  if [ "${SVC_LOCK_HELD:-0}" != "1" ]; then
    svc_lock_acquire 25 || { log_msg "firewall_apply: service lock busy"; return 1; }
    own=1
    trap 'svc_lock_release; exit 130' INT TERM
  fi
  if [ "${1:-}" = explicit ] || { [ -f "$DESIRED_FILE" ] && is_running; }; then
    load_conf >/dev/null 2>&1 && firewall_start
    rc=$?
  fi
  if [ "$own" = 1 ]; then trap - INT TERM; svc_lock_release; fi
  return "$rc"
}

case "$1" in
  start)              manual_start ;;
  autostart)          autostart_service ;;
  stop)
    if [ "${SVC_KEEP_PAUSE:-0}" = "1" ]; then
      stop || exit 1
      if [ -f "$HOME_PAUSED_FILE" ]; then
        update_description paused "$(cat "$HOME_PAUSED_FILE" 2>/dev/null)"
      fi
    else
      SVC_MANUAL_STOP=1 stop
    fi ;;
  vpn_check|home_check|net_recheck) home_check || exit 1; smart_net_update; ensure_watchdog ;;
  net_check)          network_strategy_check ;;
  restart)
    if is_running; then
      ret=0
      replace_daemon || ret=$?
      # Preserve healthy daemon if replace_daemon rolled back to working snapshot
      if [ "$ret" -ne 0 ] && [ "${SVC_NO_ROLLBACK:-0}" != "1" ] && ! is_running; then
        stop; start || ret=$?
      fi
      (exit "$ret")
    else
      start
    fi
    ;;
  replace)            replace_daemon ;;
  rollback)           rollback ;;
  reload)             reload_lists ;;
  status)             status_service ;;
  ensure_watchdog)    ensure_watchdog ;;
  watchdog)           watchdog ;;
  netwatch)           netwatch ;;
  smartkill)          smartkill ;;
  wlwatch)            wlwatch ;;
  firewall_apply)     firewall_apply_locked explicit ;;
  firewall_apply_running) firewall_apply_locked ;;
  firewall_stop)      firewall_stop ;;
  *)
    # Soft reboot (system_server crash, LSPosed soft restart): kernel is same,
    # boot_id unchanged, but previous processes still hold NFQUEUE. Stop them first.
    bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    if [ -n "$bid" ] && [ "$bid" = "$(cat "$STATE_DIR/boot_id" 2>/dev/null)" ]; then
      log_msg "Повторная загрузка Android без перезагрузки ядра — останавливаю прежние процессы модуля"
      for pf in "$WD_PIDFILE" "$WN_PIDFILE" "$WL_PIDFILE" "$SK_PIDFILE"; do
        kill_pidfile "$pf"
      done
      stop >/dev/null 2>&1
    fi
    [ -n "$bid" ] && echo "$bid" > "$STATE_DIR/boot_id"
    rm -f "$HOME_PAUSED_FILE" "$HOME_OVERRIDE_FILE" "$SK_PIDFILE" "$STATE_DIR"/conf_seen.*
    rmdir "$STATE_DIR/home.lock" 2>/dev/null
    update_description ready
    apply_stealth_hiding >/dev/null 2>&1 || true
    until [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; do sleep 3; done
    sleep 4
    load_conf >/dev/null 2>&1
    autostart_service
    ;;
esac
# Exit with the command status, not always 0: nfqws2-ctl passes it through,
# so a failed start is not read as success
exit $?
