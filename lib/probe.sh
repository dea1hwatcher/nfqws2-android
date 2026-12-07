#!/system/bin/sh
# lib/probe.sh — probe
# Connectivity gates and diagnostics: restart health probe, carrier
# whitelist probing, GoogleVideo CDN classification, tcp16 detection.
#
# Part of the module shell library: sourced from lib/common.sh, nothing
# here runs on its own.

record_tcp16_detection() { # <provider> <ip> <detected_size>
  local provider="$1" ip="$2" sz="$3"
  [ -n "$ip" ] || return 0
  mkdir -p "$STATE_DIR" 2>/dev/null

  local o1 o2 prefix
  o1=$(printf '%s' "$ip" | cut -d. -f1)
  o2=$(printf '%s' "$ip" | cut -d. -f2)
  if [ -z "$o1" ] || [ -z "$o2" ]; then return 0; fi
  prefix="${o1}.${o2}.0.0/16"

  local asn=0 sni="300.ya.ru"
  case "$provider" in
    *Hetzner*) asn=24940; sni="300.ya.ru" ;;
    *Cloudflare*) asn=13335; sni="hcaptcha.com" ;;
    *CDN77*) asn=60068; sni="ad.adriver.ru" ;;
    *Akamai*) asn=20940; sni="300.ya.ru" ;;
    *AWS*) asn=16509; sni="hcaptcha.com" ;;
    *OVH*) asn=16276; sni="300.ya.ru" ;;
    *Fastly*) asn=54113; sni="release-assets.githubusercontent.com" ;;
    *Oracle*) asn=31898; sni="300.ya.ru" ;;
    *Google*) asn=15169; sni="ya.ru" ;;
    *) asn=99999; sni="ya.ru" ;;
  esac

  if [ -f "$LISTS_DIR/whitelist_sni.list" ]; then
    local custom_sni
    custom_sni=$(grep -v -E '^[[:space:]]*(#|$)' "$LISTS_DIR/whitelist_sni.list" 2>/dev/null | head -n1 | tr -d '\r')
    if [ -n "$custom_sni" ]; then
      sni="$custom_sni"
    fi
  fi

  # 1. ASN list: $STATE_DIR/tcp16_asn.txt
  if [ -f "$STATE_DIR/tcp16_asn.txt" ]; then
    grep -Fxq "$asn" "$STATE_DIR/tcp16_asn.txt" 2>/dev/null || echo "$asn" >> "$STATE_DIR/tcp16_asn.txt"
  else
    echo "$asn" > "$STATE_DIR/tcp16_asn.txt"
  fi

  # 2. Nets list: $STATE_DIR/tcp16_nets.txt
  local netline="$asn	$prefix"
  if [ -f "$STATE_DIR/tcp16_nets.txt" ]; then
    grep -Fxq "$netline" "$STATE_DIR/tcp16_nets.txt" 2>/dev/null || printf '%s\n' "$netline" >> "$STATE_DIR/tcp16_nets.txt"
  else
    printf '%s\n' "$netline" > "$STATE_DIR/tcp16_nets.txt"
  fi

  # 3. SNI list: $STATE_DIR/tcp16_sni.txt
  local sniline="$asn	$sni"
  if [ -f "$STATE_DIR/tcp16_sni.txt" ]; then
    grep -Fxq "$sniline" "$STATE_DIR/tcp16_sni.txt" 2>/dev/null || printf '%s\n' "$sniline" >> "$STATE_DIR/tcp16_sni.txt"
  else
    printf '%s\n' "$sniline" > "$STATE_DIR/tcp16_sni.txt"
  fi
}

probe_tool() {
  local b
  if command -v curl >/dev/null 2>&1; then echo "curl $(command -v curl)"; return 0; fi
  for b in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox "$(command -v busybox 2>/dev/null)"; do
    if [ -z "$b" ] || [ ! -x "$b" ]; then continue; fi
    "$b" wget --help 2>&1 | grep -q 'no-check-certificate' && { echo "wget $b"; return 0; }
  done
  echo "none"
  return 1
}

resolve_googlevideo_cdn() { # [force]
  local force="${1:-}"
  mkdir -p "$STATE_DIR" 2>/dev/null
  if [ "$force" != "force" ]; then
    if [ -s "$GOOGLEVIDEO_CACHE_FILE" ]; then
      local cached
      cached=$(head -n1 "$GOOGLEVIDEO_CACHE_FILE" 2>/dev/null | tr -d '\r\n')
      if [ -n "$cached" ]; then
        printf '%s' "$cached"
        return 0
      fi
    fi
  fi

  local tool kind bin to="" resp="" cluster=""
  tool=$(probe_tool 2>/dev/null)
  kind="${tool%% *}"
  bin="${tool#* }"
  if command -v timeout >/dev/null 2>&1; then
    to="timeout 5"
  fi

  if [ "$kind" = "curl" ]; then
    resp=$($to "$bin" -s -m 4 "http://redirector.googlevideo.com/report_mapping?di=no" 2>/dev/null)
    if [ -z "$resp" ]; then
      resp=$($to "$bin" -s -m 4 "http://redirector.gvt1.com/report_mapping?di=no" 2>/dev/null)
    fi
  elif [ "$kind" = "wget" ]; then
    resp=$($to "$bin" -q -T 4 -O - "http://redirector.googlevideo.com/report_mapping?di=no" 2>/dev/null)
    if [ -z "$resp" ]; then
      resp=$($to "$bin" -q -T 4 -O - "http://redirector.gvt1.com/report_mapping?di=no" 2>/dev/null)
    fi
  fi

  if [ -n "$resp" ]; then
    cluster=$(printf '%s\n' "$resp" | awk -F'=>' '/=>/{gsub(/[ \r\t\n]/, "", $2); print $2; exit}')
    if [ -z "$cluster" ]; then
      cluster=$(printf '%s\n' "$resp" | awk -F':' '/:/{gsub(/[ \r\t\n]/, "", $1); print $1; exit}')
    fi
  fi

  if [ -z "$cluster" ]; then
    if [ "$kind" = "curl" ]; then
      local loc
      loc=$($to "$bin" -s -I -m 4 "http://redirector.googlevideo.com/videoplayback?id=0000000000000000" 2>/dev/null | grep -i '^location:' | tr -d '\r')
      if [ -n "$loc" ]; then
        cluster=$(printf '%s\n' "$loc" | sed -n 's#.*//\([^/]*\)\.googlevideo\.com/.*#\1#p')
      fi
    fi
  fi

  local domain=""
  if [ -n "$cluster" ]; then
    cluster=$(printf '%s' "$cluster" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9-')
    case "$cluster" in
      rr*---sn-*) domain="${cluster}.googlevideo.com" ;;
      rr*) domain="${cluster}.googlevideo.com" ;;
      sn-*) domain="rr1---${cluster}.googlevideo.com" ;;
      *)
        cluster=$(printf '%s' "$cluster" | tr 'uzpkfa50vqlgb61wrmhc72xsnid83ytoje94-' '0123456789abcdefghijklmnopqrstuvwxyz-')
        domain="rr1---sn-${cluster}.googlevideo.com"
        ;;
    esac
  fi

  if [ -z "$domain" ]; then
    if [ -f "$LISTS_DIR/googlevideo.list" ]; then
      domain=$(grep -E '^rr[0-9]+---sn-[a-z0-9-]+\.googlevideo\.com' "$LISTS_DIR/googlevideo.list" 2>/dev/null | head -n1 | tr -d '\r\n')
    fi
  fi
  if [ -z "$domain" ]; then
    printf 'rr1---sn-xguxaxjvh-n8me.googlevideo.com'
    return 0
  fi

  printf '%s\n' "$domain" > "$GOOGLEVIDEO_CACHE_FILE" 2>/dev/null
  printf '%s' "$domain"
  return 0
}

classify_googlevideo_ip() { # <ip> -> google | isp_cache | unknown
  local ip="$1"
  case "$ip" in
    ''|*[!0-9a-fA-F.:]*)
      printf 'unknown'
      return 0
      ;;
    74.125.*|173.194.*|209.85.*|142.250.*|142.251.*|172.217.*|172.253.*|216.58.*|216.239.*|108.177.*|64.233.*|66.102.*|66.249.*|72.14.*|192.178.*)
      printf 'google'
      return 0
      ;;
    2a00:1450:*|2607:f8b0:*|2404:6800:*|2800:3f0:*)
      printf 'google'
      return 0
      ;;
    10.*|127.*|0.*|169.254.*|192.168.*|198.18.*|198.19.*|100.64.*)
      printf 'unknown'
      return 0
      ;;
    172.1[6-9].*|172.2[0-9].*|172.3[0-1].*)
      printf 'unknown'
      return 0
      ;;
    *)
      printf 'isp_cache'
      return 0
      ;;
  esac
}

# ---------------------------------------------------------------- health probe
# Two reference sites through the module, used by the restart gate. The list is
# the user's own probe_hosts.list (a host/path pair contributes its host), so a
# network where those sites are blocked by the provider fails the probe with the
# old configuration too and no restart is blamed on it.
health_hosts() {
  local f="$LISTS_DIR/probe_hosts.list" h n=0
  [ -s "$f" ] || return 0
  while IFS= read -r h; do
    h=$(printf '%s' "$h" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's#/.*$##' -e 's/[[:space:]]*$//')
    case "$h" in ''|'#'*|*'*'*|*:*|*[!a-z0-9.-]*) continue ;; esac
    printf '%s\n' "$h"
    n=$((n + 1))
    [ "$n" -ge 2 ] && break
  done < "$f"
}

# 0 when at least one reference site opens. No list or no curl means no verdict:
# the gate must never block a restart it cannot judge.
# Probe up to 2 hosts concurrently with short timeouts so one stalled host does
# not add sequential 6s waits on top of the restart path.
_health_uid0_rule() { # <action: add|del>
  local rule="-m owner --uid-owner 0 -j CONNMARK --set-xmark $MARK_INCLUDE"
  if [ "$1" = "add" ]; then
    HEALTH_UID0_V4=0
    HEALTH_UID0_V6=0
    if is_running && [ "$APP_MODE" = "include" ] && iptables -w -t mangle -S "$IPT_GROUP_APP" >/dev/null 2>&1; then
      if ! iptables -w -t mangle -C "$IPT_GROUP_APP" $rule 2>/dev/null; then
        iptables -w -t mangle -I "$IPT_GROUP_APP" 1 $rule 2>/dev/null && HEALTH_UID0_V4=1
      fi
      if [ "$IPV6_ENABLED" != "0" ] && command -v ip6tables >/dev/null 2>&1 && ip6tables -w -t mangle -S "$IPT_GROUP_APP" >/dev/null 2>&1; then
        if ! ip6tables -w -t mangle -C "$IPT_GROUP_APP" $rule 2>/dev/null; then
          ip6tables -w -t mangle -I "$IPT_GROUP_APP" 1 $rule 2>/dev/null && HEALTH_UID0_V6=1
        fi
      fi
    fi
  else
    if [ "${HEALTH_UID0_V4:-0}" = "1" ]; then
      iptables -w -t mangle -D "$IPT_GROUP_APP" $rule 2>/dev/null || true
    fi
    if [ "${HEALTH_UID0_V6:-0}" = "1" ]; then
      ip6tables -w -t mangle -D "$IPT_GROUP_APP" $rule 2>/dev/null || true
    fi
    HEALTH_UID0_V4=0
    HEALTH_UID0_V6=0
  fi
}

health_probe() {
  command -v curl >/dev/null 2>&1 || return 0
  local hosts h1 h2 d ticks=0 rc=1 p1="" p2=""
  local HEALTH_UID0_V4=0 HEALTH_UID0_V6=0
  hosts=$(health_hosts)
  [ -n "$hosts" ] || return 0
  set -- $hosts
  h1="$1"
  h2="${2:-}"
  _health_uid0_rule add
  if [ -z "$h2" ]; then
    curl -s -k -o /dev/null -m 3 --connect-timeout 2 "https://$h1/" >/dev/null 2>&1
    rc=$?
    _health_uid0_rule del
    return "$rc"
  fi
  d=$(mktemp -d "${STATE_DIR:-/tmp}/hp.XXXXXX" 2>/dev/null)
  if [ -z "$d" ]; then
    d="${STATE_DIR:-/tmp}/hp.$$"
    rm -rf "$d" 2>/dev/null
    if ! mkdir -p "$d" 2>/dev/null; then
      if curl -s -k -o /dev/null -m 3 --connect-timeout 2 "https://$h1/" >/dev/null 2>&1; then
        _health_uid0_rule del
        return 0
      fi
      if curl -s -k -o /dev/null -m 3 --connect-timeout 2 "https://$h2/" >/dev/null 2>&1; then
        _health_uid0_rule del
        return 0
      fi
      _health_uid0_rule del
      return 1
    fi
  fi
  (
    curl_pid=""
    trap '[ -n "$curl_pid" ] && kill -TERM "$curl_pid" 2>/dev/null; exit 1' TERM INT
    curl -s -k -o /dev/null -m 3 --connect-timeout 2 "https://$h1/" >/dev/null 2>&1 &
    curl_pid=$!
    if wait "$curl_pid" 2>/dev/null; then
      : > "$d/ok"
    fi
    : > "$d/d1"
  ) &
  p1=$!
  (
    curl_pid=""
    trap '[ -n "$curl_pid" ] && kill -TERM "$curl_pid" 2>/dev/null; exit 1' TERM INT
    curl -s -k -o /dev/null -m 3 --connect-timeout 2 "https://$h2/" >/dev/null 2>&1 &
    curl_pid=$!
    if wait "$curl_pid" 2>/dev/null; then
      : > "$d/ok"
    fi
    : > "$d/d2"
  ) &
  p2=$!
  while [ "$ticks" -lt 35 ]; do
    if [ -f "$d/ok" ]; then
      rc=0
      break
    fi
    if [ -f "$d/d1" ] && [ -f "$d/d2" ]; then
      break
    fi
    sleep 0.1
    ticks=$((ticks + 1))
  done
  if [ -n "$p1" ]; then kill -TERM "$p1" 2>/dev/null; fi
  if [ -n "$p2" ]; then kill -TERM "$p2" 2>/dev/null; fi
  wait "$p1" "$p2" 2>/dev/null
  if [ -f "$d/ok" ]; then rc=0; fi
  rm -rf "$d" 2>/dev/null
  _health_uid0_rule del
  return "$rc"
}

_wl_fetch_url() { # <fetcher> <fetch_bin> <host> <outfile>
  local fetcher="$1" fetch_bin="$2" host="$3" outfile="$4"
  case "$fetcher" in
    # TLS handshake, not TCP connect: some carriers let TCP through to any
    # host and cut only TLS, so time_connect called a whitelist "normal".
    curl) "${fetch_bin:-curl}" -s -k -o /dev/null -m 8 --connect-timeout 5 -w '%{time_appconnect}' "https://$host/" > "$outfile" 2>/dev/null ;;
    "busybox wget") "${fetch_bin:-busybox}" wget -q -T 5 -t 1 --no-check-certificate -O /dev/null "https://$host/" && echo "0.1" > "$outfile" ;;
    wget) wget -q -T 5 -t 1 --no-check-certificate -O /dev/null "https://$host/" && echo "0.1" > "$outfile" ;;
    openssl) (printf 'QUIT\n' | timeout 5 openssl s_client -connect "$host:443" -quiet 2>/dev/null >/dev/null) && echo "0.1" > "$outfile" ;;
  esac
}

# Mobile operator whitelist detection: Russian mobile carriers sometimes enforce
# whitelists where foreign non-blocked sites cannot connect, while Russian sites do.
WL_FOREIGN="github.com www.microsoft.com www.apple.com www.wikipedia.org www.cloudflare.com"
WL_ALLOWED="ya.ru vk.com www.gosuslugi.ru mail.ru"
wl_probe() {
  local d="$STATE_DIR/wlprobe.$$" h f=0 w=0
  local pt="" fetcher="" fetch_bin=""
  pt=$(probe_tool 2>/dev/null)
  case "$pt" in
    curl\ *)
      fetcher="curl"
      fetch_bin="${pt#curl }"
      ;;
    wget\ *)
      fetcher="busybox wget"
      fetch_bin="${pt#wget }"
      ;;
    *)
      if command -v wget >/dev/null 2>&1; then
        fetcher="wget"
      elif command -v busybox >/dev/null 2>&1 && busybox --list | grep -q "wget"; then
        fetcher="busybox wget"
        fetch_bin="busybox"
      elif command -v openssl >/dev/null 2>&1; then
        fetcher="openssl"
      else
        log_msg "wl_probe: No suitable tool (curl/wget/openssl) found, carrier whitelist detection disabled" >&2
        echo unknown
        return 0
      fi
      ;;
  esac

  rm -rf "$d"; mkdir -p "$d" || { echo unknown; return 0; }

  for h in $WL_FOREIGN; do _wl_fetch_url "$fetcher" "$fetch_bin" "$h" "$d/f.$h" & done
  for h in $WL_ALLOWED; do _wl_fetch_url "$fetcher" "$fetch_bin" "$h" "$d/w.$h" & done
  wait
  
  for h in "$d"/f.*; do awk '{ exit !($1 + 0 > 0) }' "$h" 2>/dev/null && f=$((f + 1)); done
  for h in "$d"/w.*; do awk '{ exit !($1 + 0 > 0) }' "$h" 2>/dev/null && w=$((w + 1)); done
  rm -rf "$d"
  
  if [ "$f" -ge 2 ]; then echo normal
  elif [ "$f" = 0 ] && [ "$w" -ge 2 ]; then echo whitelist
  elif [ "$f" = 0 ] && [ "$w" = 0 ]; then echo offline
  else echo partial; fi
}
