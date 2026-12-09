#!/system/bin/sh
# lib/ctl/status.sh — status
# Human-readable status output and machine-readable JSON status snapshots.
#
# Part of nfqws2-ctl: sourced from bin/nfqws2-ctl, nothing here runs on its own.

cmd_json_status() {
  local run=false
  local pid=""
  local uptime=0
  local upms=0
  local cs
  local st
  if is_running; then
    run=true
    pid=$(cat "$PIDFILE" 2>/dev/null)
    # Monotonic boot clock (/proc/uptime): immune to clock steps/timezone changes.
    # Fallback to date on older service runs.
    st=$(cat "$STATE_DIR/started_cs" 2>/dev/null); cs=$(uptime_cs)
    case "$st" in
      ''|*[!0-9]*) ;;
      *)
        case "$cs" in
          ''|*[!0-9]*) ;;
          *)
            set -- $(awk -v cs="$cs" -v st="$st" 'BEGIN { d = cs - st; if (d < 0) d = 0; printf "%.0f %.0f", d * 10, int(d / 100) }')
            upms="${1:-0}"; uptime="${2:-0}"
            ;;
        esac
        ;;
    esac
    if [ "$upms" = 0 ] && [ -f "$STATE_DIR/started_at" ]; then
      local now
      local st
      now=$(date +%s)
      st=$(cat "$STATE_DIR/started_at" 2>/dev/null)
      case "$st" in
        ''|*[!0-9]*) uptime=0; upms=0 ;;
        *)
          case "$now" in
            ''|*[!0-9]*) uptime=0; upms=0 ;;
            *)
              set -- $(awk -v n="$now" -v s="$st" 'BEGIN { d = n - s; if (d < 0) d = 0; printf "%.0f %.0f", d * 1000, d }')
              upms="${1:-0}"; uptime="${2:-0}"
              ;;
          esac
          ;;
      esac
    fi
  fi
  # Return only fields read by WebUI; strategy diagnostics handled via separate endpoints.
  local ver
  local cur_strat
  local paused
  local pending
  local f
  local override=""
  local _ml
  ver=""
  while IFS= read -r _ml; do
    case "$_ml" in version=*) ver="${_ml#version=}"; break ;; esac
  done < "$MODDIR/module.prop" 2>/dev/null
  if [ -f "$HOME_PAUSED_FILE" ]; then
    paused=$(cat "$HOME_PAUSED_FILE" 2>/dev/null)
  fi
  [ -f "$HOME_OVERRIDE_FILE" ] && IFS= read -r override < "$HOME_OVERRIDE_FILE"
  pending=""
  for f in "$LISTS_PENDING_DIR"/*.list; do
    [ -e "$f" ] || continue
    f="${f##*/}"; pending="$pending${pending:+,}${f%.list}"
  done
  cur_strat=$(get_current_strategy)
  local qdrop
  qdrop=$(awk -v q="$NFQUEUE_NUM" '$1 == q { print $6 + $7; f = 1 } END { if (!f) print 0 }' "${PROC_NET_ROOT:-/proc/net}/netfilter/nfnetlink_queue" 2>/dev/null)
  local appn
  local cnt_user
  local cnt_auto
  local cnt_excl
  local cnt_ipset
  local cnt_ipset_excl
  local cnt_apps
  local cnt_probe
  local v
  appn=$(app_uid_count 2>/dev/null)
  set -- $(list_counts "$LISTS_DIR/user.list" "$LISTS_DIR/auto.list" "$LISTS_DIR/exclude.list" \
                      "$LISTS_DIR/ipset.list" "$LISTS_DIR/ipset_exclude.list" "$CONFDIR/apps.list" \
                      "$LISTS_DIR/probe_hosts.list")
  cnt_user="$1" cnt_auto="$2" cnt_excl="$3" cnt_ipset="$4" cnt_ipset_excl="$5" cnt_apps="$6" cnt_probe="$7"
  local has_rb
  if [ -f "$SNAPSHOT_DIR/nfqws2.conf" ]; then has_rb=1; else has_rb=0; fi
  local strat_ok=0
  local strat_err=0
  if [ -f "$STATE_DIR/strat_stat" ]; then
    local skey
    case "$cur_strat" in
      *[!A-Za-z0-9._-]*) skey=$(printf '%s' "$cur_strat" | sed 's/[^A-Za-z0-9._-]/_/g') ;;
      *) skey="$cur_strat" ;;
    esac
    set -- $(awk -F'\t' -v k="$skey" '$1 == k { print $2, $3; exit }' "$STATE_DIR/strat_stat" 2>/dev/null)
    strat_ok=${1:-0}
    strat_err=${2:-0}
  fi
  local stealth_cap=""
  local stealth_mode="none"
  local stealth_detail=""
  local _sc_cache="$STATE_DIR/stealth_cap.cache"
  local _sc_key="${SUSFS_BIN:-}:${KSUD_BIN:-}"
  local _sc_now
  _sc_now=$(date +%s 2>/dev/null || echo 0)
  case "$_sc_now" in ''|*[!0-9]*) _sc_now=0 ;; esac
  if [ -f "$_sc_cache" ]; then
    local _sc_line _sc_ts _sc_k _sc_val
    IFS='|' read -r _sc_ts _sc_k _sc_val < "$_sc_cache" 2>/dev/null
    case "$_sc_ts" in ''|*[!0-9]*) _sc_ts=0 ;; esac
    if [ "$_sc_k" = "$_sc_key" ] && [ $(( _sc_now - _sc_ts )) -lt 60 ] && [ "$(( _sc_now - _sc_ts ))" -ge 0 ]; then
      stealth_cap="$_sc_val"
    fi
  fi
  if [ -z "$stealth_cap" ]; then
    stealth_cap=$(detect_stealth_capabilities 2>/dev/null)
    printf '%s|%s|%s\n' "$_sc_now" "$_sc_key" "$stealth_cap" > "$_sc_cache.tmp.$$" 2>/dev/null &&
      mv -f "$_sc_cache.tmp.$$" "$_sc_cache" 2>/dev/null || rm -f "$_sc_cache.tmp.$$"
  fi
  case "$stealth_cap" in
    susfs:*)
      stealth_mode="susfs"
      stealth_detail="${stealth_cap#susfs:}"
      ;;
    ksud_umount)
      stealth_mode="ksud"
      stealth_detail="/data/adb/ksud"
      ;;
    denylist:*)
      stealth_mode="denylist"
      stealth_detail="${stealth_cap#denylist:}"
      ;;
    *)
      stealth_mode="none"
      stealth_detail=""
      ;;
  esac
# Verify every field is numeric to prevent invalid JSON from breaking WebUI
  for v in appn cnt_user cnt_auto cnt_excl cnt_ipset cnt_ipset_excl cnt_apps cnt_probe uptime upms qdrop strat_ok strat_err \
           PKT_LIMIT_OUT PKT_LIMIT_IN BLOCK_QUIC AUTOSTART WATCHDOG IPV6_ENABLED LOG_LEVEL NFQUEUE_NUM WAKELOCK HOME_WIFI ENABLE_HOTSPOT NET_STRATEGY VPN_PAUSE META_QUIC_REJECT CALLS_BYPASS TCP_MSS_CLAMP WL_PAUSE has_rb; do
    eval "case \"\${$v}\" in ''|*[!0-9]*) $v=0 ;; esac"
  done

  cat <<JSON
{"running":$run,"pid":"$pid","uptime":$uptime,"uptime_ms":$upms,"strategy":"$(json_str "$cur_strat")","version":"$(json_str "$ver")","mode":"$(json_str "$(current_mode)")",
"limiter":"$(json_str "$(cat "$STATE_DIR/limiter" 2>/dev/null)")","pkt_limit_out":$PKT_LIMIT_OUT,"pkt_limit_in":$PKT_LIMIT_IN,"block_quic":$BLOCK_QUIC,"app_mode":"$(json_str "$APP_MODE")","autostart":$AUTOSTART,"watchdog":$WATCHDOG,"wakelock_on":$WAKELOCK,
"ipv6":$IPV6_ENABLED,"log_level":$LOG_LEVEL,"qdrop":$qdrop,"queue":$NFQUEUE_NUM,"app_uids":$appn,
"home_wifi":$HOME_WIFI,"enable_hotspot":$ENABLE_HOTSPOT,"net_strategy":$NET_STRATEGY,"vpn_pause":$VPN_PAUSE,"wl_pause":$WL_PAUSE,"meta_quic":$META_QUIC_REJECT,"calls_bypass":$CALLS_BYPASS,"tcp_mss_clamp":$TCP_MSS_CLAMP,"smart":$(smart_active && echo 1 || echo 0),"paused":"$(json_str "$paused")","home_override":"$(json_str "$override")","pending":"$(json_str "$pending")",
"has_rollback":$has_rb,"stealth":{"mode":"$(json_str "$stealth_mode")","detail":"$(json_str "$stealth_detail")"},
"counts":{"user":$cnt_user,"auto":$cnt_auto,"exclude":$cnt_excl,"ipset":$cnt_ipset,"ipset_exclude":$cnt_ipset_excl,"apps":$cnt_apps,"probe_hosts":$cnt_probe},
"conn":{"ok":$strat_ok,"err":$strat_err}}
JSON
}

cmd_status() {
  status_line=$(sh "$SERVICE" status)
  echo "$status_line"
  echo "Режим: $(current_mode) | Пресет: $(get_current_strategy) | QUIC-блок: $BLOCK_QUIC | Приложения: $APP_MODE"
  echo "user=$(list_count "$LISTS_DIR/user.list") auto=$(list_count "$LISTS_DIR/auto.list") exclude=$(list_count "$LISTS_DIR/exclude.list") ipset=$(list_count "$LISTS_DIR/ipset.list")"
  if is_running; then
    if firewall_ok; then echo "Правила iptables: активны"; else echo "Правила iptables: ОТСУТСТВУЮТ"; fi
  fi
}
