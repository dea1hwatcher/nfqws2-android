#!/system/bin/sh
# lib/net.sh — net
# Interfaces, VPN pause, Wi-Fi and SSID helpers, network identity and
# per-network strategy cache, smart-mode network state.
#
# Part of the module shell library: sourced from lib/common.sh, nothing
# here runs on its own.

_NET_CACHE_ACTIVE=0
_NC_DEV_SET=0
_NC_DEV=""
_NC_SSID_SET=0
_NC_SSID=""
_NC_SSID_RC=1
_NC_VPN_SET=0
_NC_VPN_RC=1

# Per-tick network query cache for watchdog/netwatch loops (parent + forked subshells).
net_tick_begin() {
  local need_ssid="${1:-0}" need_vpn="${2:-0}"
  _NET_CACHE_ACTIVE=1
  _NC_DEV_SET=0; _NC_DEV=""
  _NC_SSID_SET=0; _NC_SSID=""; _NC_SSID_RC=1
  _NC_VPN_SET=0; _NC_VPN_RC=1
  _NC_DEV=$(_route_interface_raw)
  _NC_DEV_SET=1
  if [ "$need_ssid" = "1" ]; then
    if _NC_SSID=$(_current_ssid_raw); then
      _NC_SSID_RC=0
    else
      _NC_SSID=""
      _NC_SSID_RC=1
    fi
    _NC_SSID_SET=1
  fi
  if [ "$need_vpn" = "1" ]; then
    if _vpn_active_raw; then _NC_VPN_RC=0; else _NC_VPN_RC=1; fi
    _NC_VPN_SET=1
  fi
}

net_tick_end() {
  _NET_CACHE_ACTIVE=0
  _NC_DEV_SET=0; _NC_DEV=""
  _NC_SSID_SET=0; _NC_SSID=""; _NC_SSID_RC=1
  _NC_VPN_SET=0; _NC_VPN_RC=1
}

# ---------------------------------------------------------------- home Wi-Fi
# Current SSID, rc 1 if not on Wi-Fi. cmd wifi needs Android 11; dumpsys is the fallback.
_current_ssid_raw() {
  local out s
  out=$(cmd wifi status </dev/null 2>/dev/null)   # no stdin: cmd can block waiting for input
  case "$out" in
    *"Wifi is "*)
      # If cmd wifi responds, trust it directly to avoid stale dumpsys wifi history.
      s=$(printf '%s\n' "$out" | sed -n 's/^Wifi is connected to "\(.*\)"[[:space:]]*$/\1/p' | head -n1) ;;
    *)
      # Fallback for older Android versions without cmd wifi status
      s=$(dumpsys wifi 2>/dev/null | grep -m1 'mWifiInfo SSID: .*Supplicant state: COMPLETED' \
          | sed -e 's/.*mWifiInfo SSID: //' -e 's/, BSSID:.*//' -e 's/^"\(.*\)"$/\1/') ;;
  esac
  case "$s" in ''|'<unknown ssid>'|'<none>'|0x) return 1 ;; esac
  printf '%s' "$s"
}
current_ssid() {
  if [ "${_NET_CACHE_ACTIVE:-0}" = "1" ] && [ "${_NC_SSID_SET:-0}" = "1" ]; then
    [ "$_NC_SSID_RC" = "0" ] && printf '%s' "$_NC_SSID"
    return "${_NC_SSID_RC:-1}"
  fi
  _current_ssid_raw
}
ssid_is_home() {
  if [ -z "$1" ] || [ ! -f "$HOME_FILE" ]; then return 1; fi
  grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$HOME_FILE" 2>/dev/null | grep -Fxq -- "$1"
}

wifi_is_default() {
  local r
  r=$(dumpsys connectivity 2>/dev/null | awk '
    /^ *Active default network:/ { act = $NF; seen = 1 }
    /NetworkAgentInfo/ && match($0, /network\{[0-9]+\}/) {
      id = substr($0, RSTART + 8, RLENGTH - 9)
      if (!(id in kind)) kind[id] = ($0 ~ /ni\{WIFI/ || $0 ~ /Transports: [A-Z|]*WIFI/ || $0 ~ /InterfaceName: s?wlan/) ? "wifi" : "other"
    }
    END {
      if (!seen) print "unknown"
      else if (act == "none" || act == "null") print "none"
      else if (act in kind) print kind[act]
      else print "unknown"
    }')
  case "$r" in wifi|unknown) return 0 ;; *) return 1 ;; esac
}

active_ssid() {
  local s
  s=$(current_ssid) || return 1
  wifi_is_default || return 1
  printf '%s' "$s"
}

_route_interface_raw() {
  local dev
  dev=$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
  if [ -z "$dev" ]; then
    dev=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
  fi
  printf '%s' "$dev"
}
route_interface() {
  if [ "${_NET_CACHE_ACTIVE:-0}" = "1" ] && [ "${_NC_DEV_SET:-0}" = "1" ]; then
    printf '%s' "$_NC_DEV"
    return 0
  fi
  _route_interface_raw
}

_wlan_up() { # 0 when a Wi-Fi interface is up
  local d n="${NFQWS_SYSNET:-/sys/class/net}"
  for d in "$n"/wlan* "$n"/swlan*; do
    [ -r "$d/operstate" ] || continue
    [ "$(cat "$d/operstate" 2>/dev/null)" = up ] && return 0
  done
  return 1
}

on_wifi() {
  local dev
  _wlan_up || return 1
  # A phone sharing mobile data has wlan* up too; Wi-Fi means the traffic
  # actually leaves through wlan. No route: keep the old interface-based answer.
  dev=$(route_interface)
  case "$dev" in ''|wlan*|swlan*) return 0 ;; esac
  return 1
}

active_sim_slot() {
  local sub slot="" cache c_sub c_slot c_up up now tmp
  cache="$STATE_DIR/sim_slot"
  sub=$(settings get global multi_sim_data_call 2>/dev/null)
  case "$sub" in
    ''|*[!0-9]*) return 1 ;;
  esac
  # Subscription -> slot mapping changes only when the data SIM is switched, and
  # that changes the subscription id. A content query starts a Java VM (~1.2 s),
  # and smart_net_update runs on every start and every network change, so keep
  # the answer for an hour: a wrong-but-fresh slot is worth minutes of delay.
  if [ -s "$cache" ]; then
    read -r c_sub c_slot c_up < "$cache" 2>/dev/null
    read -r up _ < /proc/uptime 2>/dev/null
    now=${up%%.*}
    case "$c_sub:$c_slot:$c_up:$now" in
      *:*:*:*)
        case "$c_sub$c_slot$c_up$now" in
          ''|*[!0-9]*) ;;
          *)
            if [ -n "$c_sub" ] && [ -n "$c_slot" ] && [ -n "$c_up" ] && [ "$c_sub" = "$sub" ] && [ "$now" -ge "$c_up" ] && [ $((now - c_up)) -lt 3600 ]; then
              printf '%s' "$c_slot"
              return 0
            fi
            ;;
        esac
        ;;
    esac
  fi
  slot=$(content query --uri content://telephony/siminfo --projection sim_id --where "_id=$sub" 2>/dev/null | sed -n 's/.*sim_id=\([0-9]*\).*/\1/p' | head -n 1)
  case "$slot" in
    ''|*[!0-9]*) return 1 ;;
  esac
  read -r up _ < /proc/uptime 2>/dev/null
  tmp="$cache.tmp.$$"
  if printf '%s %s %s\n' "$sub" "$slot" "${up%%.*}" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$cache" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else
    rm -f "$tmp" 2>/dev/null
  fi
  printf '%s' "$slot"
  return 0
}

# ── Smart mode ───────────────────────────────────────────────────────────
# Strategy using zapret-smart.lua learns which bypass variant works per site
# and stores history per network.
smart_active() { case "$NFQWS_BASE_ARGS" in *zapret-smart.lua*) return 0 ;; esac; return 1; }

# Network ID & label: Wi-Fi by SSID, mobile by operator code. Offline if no route.
smart_net_id() {
  local dev ssid op name
  dev=$(route_interface)
  if [ -z "$dev" ]; then printf 'offline\t'; return 0; fi
  case "$dev" in
    wlan*|swlan*)
      if ssid=$(active_ssid) && [ -n "$ssid" ]; then
        printf 'wifi-%s\t%s' "$(printf '%s' "$ssid" | cksum | cut -d' ' -f1)" "$ssid"
        return 0
      fi
      printf 'wifi\tWi‑Fi'
      return 0
      ;;
    tun*|tap*|wg*|awg*|vpn*|warp*|ppp*|tailscale*|ipsec*)
      if _wlan_up && ssid=$(current_ssid) && [ -n "$ssid" ]; then
        printf 'wifi-%s\t%s' "$(printf '%s' "$ssid" | cksum | cut -d' ' -f1)" "$ssid"
        return 0
      fi
      ;;
  esac
  op=$(getprop gsm.operator.numeric 2>/dev/null)
  name=$(getprop gsm.operator.alpha 2>/dev/null)
  case "$op" in
    *,*)
      local slot op_sel name_sel
      if slot=$(active_sim_slot); then
        op_sel=$(printf '%s' "$op" | cut -d, -f$((slot + 1)) 2>/dev/null)
        name_sel=$(printf '%s' "$name" | cut -d, -f$((slot + 1)) 2>/dev/null)
        [ -n "$op_sel" ] && op="$op_sel"
        [ -n "$name_sel" ] && name="$name_sel"
      fi
      ;;
  esac
  case "$op" in
    *,*)
      op=$(printf '%s' "$op" | awk -F, '{ for (i = 1; i <= NF; i++) if ($i != "") { print $i; exit } }')
      name=$(printf '%s' "$name" | awk -F, '{ for (i = 1; i <= NF; i++) if ($i != "") { print $i; exit } }')
      ;;
  esac
  op=${op%%,*}
  name=${name%%,*}
  case "$op" in
    ''|*[!0-9]*) printf 'mobile\t%s' "${name:-mobile}" ;;
    *) printf 'mobile-%s\t%s' "$op" "${name:-$op}" ;;
  esac
}

smart_names_sync() {
  local src="$STRATEGIES_DIR/smart.conf"
  local dst="$STATE_DIR/smart_names"
  [ -f "$src" ] || return 0
  if [ ! -f "$dst" ] || [ "$src" -nt "$dst" ]; then
    mkdir -p "$STATE_DIR" 2>/dev/null
    if sed -n 's/^#@\([a-z0-9_]* [0-9][0-9]* .*\)$/\1/p' "$src" 2>/dev/null | tr -d '\r' > "$dst.tmp.$$"; then
      mv -f "$dst.tmp.$$" "$dst"
    else
      rm -f "$dst.tmp.$$"
    fi
  fi
}

smart_net_update() {
  mkdir -p "$SMART_DIR" "$STATE_DIR" 2>/dev/null
  smart_names_sync
  local line id label
  line=$(smart_net_id); id=${line%%	*}; label=${line#*	}
  [ "$id" = "$(cat "$SMART_NET_FILE" 2>/dev/null)" ] || printf '%s\n' "$id" > "$SMART_NET_FILE"
  # Offline has no profile; preserve SMART_NET_LAST for WebUI.
  [ "$id" = offline ] && return 0
  [ "$id" = "$(cat "$SMART_NET_LAST" 2>/dev/null)" ] || printf '%s\n' "$id" > "$SMART_NET_LAST"
  # Cache network label for WebUI once
  grep -q "^$id	" "$SMART_DIR/nets.tsv" 2>/dev/null || printf '%s\t%s\n' "$id" "$label" >> "$SMART_DIR/nets.tsv"
  return 0
}

vpn_ip_rules() {
  if [ -n "$NFQWS_IPRULE" ]; then
    cat "$NFQWS_IPRULE" 2>/dev/null
  else
    ip rule 2>/dev/null
    ip -6 rule 2>/dev/null
  fi
}

# ---------------------------------------------------------------- VPN pause
# Returns 0 if an active VPN interface is up (tun+, wg+, awg+, vpn+, warp+, ppp+, tap+, tailscale+)
_vpn_active_raw() {
  local dev flags i rules="" got=0
  local n="${NFQWS_SYSNET:-/sys/class/net}"
  for dev in "$n"/tun* "$n"/wg* "$n"/awg* "$n"/vpn* "$n"/warp* "$n"/ppp* "$n"/ipsec* "$n"/tap* "$n"/tailscale*; do
    [ -d "$dev" ] || continue
    flags=$(cat "$dev/flags" 2>/dev/null)
    case "$flags" in
      ''|*[!0-9a-fA-FxX]*) continue ;;
      0x*) [ $(( flags & 1 )) -eq 1 ] || continue ;;
      *[!0-9]*) continue ;;
      *)   [ $(( flags & 1 )) -eq 1 ] 2>/dev/null || continue ;;
    esac
    i=${dev##*/}
    # VoWiFi (Wi-Fi Calling) creates ipsecX interface with uidrange 0-0 (system only).
    # Real VPNs route application UIDs (>= 10000). Do not pause on VoWiFi.
    case "$i" in ipsec*)
      [ "$got" = 1 ] || { rules=$(vpn_ip_rules); got=1; }
      printf '%s\n' "$rules" | awk -v i="$i" '
        $NF == i && $(NF - 1) == "lookup" {
          for (k = 1; k < NF; k++) if ($k == "uidrange") { split($(k + 1), r, "-"); if (r[2] + 0 >= 10000) f = 1 }
        }
        END { exit !f }' || continue ;;
    esac
    return 0
  done
  if has_ip; then
    if ip link show 2>/dev/null | grep -Eq ':[[:space:]]*(tun|wg|awg|vpn|warp|ppp|tap|tailscale)[A-Za-z0-9_-]*[ :].*<[A-Z0-9_,]*UP'; then
      return 0
    fi
  fi
  return 1
}
vpn_active() {
  if [ "${_NET_CACHE_ACTIVE:-0}" = "1" ] && [ "${_NC_VPN_SET:-0}" = "1" ]; then
    return "${_NC_VPN_RC:-1}"
  fi
  _vpn_active_raw
}

# ---------------------------------------------------------------- network strategy caching
_raw_network_id() {
  local ssid op
  if ssid=$(current_ssid 2>/dev/null) && [ -n "$ssid" ]; then
    printf 'wifi:%s' "$ssid"
    return 0
  fi
  op=$(getprop gsm.operator.alpha 2>/dev/null | tr -d '\r\n')
  [ -z "$op" ] && op=$(getprop gsm.sim.operator.alpha 2>/dev/null | tr -d '\r\n')
  case "$op" in
    *,*)
      local slot op_sel
      if slot=$(active_sim_slot); then
        op_sel=$(printf '%s' "$op" | cut -d, -f$((slot + 1)) 2>/dev/null)
        [ -n "$op_sel" ] && op="$op_sel"
      fi
      ;;
  esac
  op=${op%%,*}
  if [ -n "$op" ]; then
    printf 'cell:%s' "$op"
  else
    printf 'cellular'
  fi
  return 0
}

current_network_key() {
  local raw kind val safe hex
  raw=$(_raw_network_id)
  case "$raw" in
    wifi:*|cell:*)
      kind="${raw%%:*}"
      val="${raw#*:}"
      safe=$(printf '%s' "$val" | tr -c 'a-zA-Z0-9._-' '_')
      if [ "$safe" != "$val" ]; then
        hex=$(printf '%s' "$val" | od -An -tx1 2>/dev/null | tr -d ' \n')
        printf '%s_%s_%s' "$kind" "$safe" "$hex"
      else
        printf '%s_%s' "$kind" "$safe"
      fi
      ;;
    *) printf 'cellular' ;;
  esac
  return 0
}

current_network_title() {
  local raw
  raw=$(_raw_network_id)
  case "$raw" in
    wifi:*) printf 'Wi-Fi «%s»' "${raw#wifi:}" ;;
    cell:*) printf 'Mobile network (%s)' "${raw#cell:}" ;;
    *)      printf 'Mobile network' ;;
  esac
  return 0
}

save_net_strategy() { # <strategy_name> [net_key]
  local strat="$1" key="${2:-$(current_network_key 2>/dev/null)}" title
  if [ -z "$strat" ] || [ -z "$key" ]; then
    return 1
  fi
  [ -d "$NET_STRATEGIES_DIR" ] || mkdir -p "$NET_STRATEGIES_DIR" 2>/dev/null
  printf '%s\n' "$strat" > "$NET_STRATEGIES_DIR/$key"
  title=$(current_network_title 2>/dev/null)
  [ -n "$title" ] && printf '%s\n' "$title" > "$NET_STRATEGIES_DIR/$key.title"
  return 0
}

load_net_strategy() { # [net_key] -> prints strategy name
  local key="${1:-$(current_network_key 2>/dev/null)}"
  [ -f "$NET_STRATEGIES_DIR/$key" ] || return 1
  local s
  s=$(head -n1 "$NET_STRATEGIES_DIR/$key" 2>/dev/null | tr -d '\r\n')
  [ -n "$s" ] || return 1
  printf '%s' "$s"
}

list_net_strategies() {
  local f key strat title
  for f in "$NET_STRATEGIES_DIR"/*; do
    [ -f "$f" ] || continue
    case "$f" in *.title) continue ;; esac
    key="${f##*/}"
    strat=$(head -n1 "$f" 2>/dev/null | tr -d '\r\n')
    title=""
    [ -f "$f.title" ] && title=$(head -n1 "$f.title" 2>/dev/null | tr -d '\r\n')
    [ -n "$title" ] || title="$key"
    printf '%s\t%s\t%s\n' "$key" "$strat" "$title"
  done
}

clear_net_strategies() {
  rm -rf "$NET_STRATEGIES_DIR"/* 2>/dev/null
}
